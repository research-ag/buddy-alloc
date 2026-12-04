// @testmode wasi
// The worked examples of the spec (section 6), in sequence from an empty
// allocator, with every free list compared after each step.
import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";

let heap = Tracked.new(16);
let s = heap.state;

// The free lists of all classes, from their heads, as byte offsets.
func lists() : [[Nat]] = Array.tabulate<[Nat]>(
  s.classes(),
  func n = Tracked.freeList(s, n).map<Nat32, Nat>(func p = s.offset(p).toNat()),
);

func expect(nonEmpty : [(Nat, [Nat])]) {
  let want = Array.tabulate<[Nat]>(
    s.classes(),
    func n = switch (nonEmpty.find(func(m, _) = m == n)) {
      case (?(_, list)) list;
      case null [];
    },
  );
  assert lists() == want;
  heap.check();
};

// 1. alloc(91): class 3. The Region grows to one page, which is split down
// to 128 bytes; the upper halves go on their lists.
let a = heap.alloc(91);
assert s.offset(a) == 0;
assert s.stats().regionPages == 1;
expect([
  (3, [128]),
  (4, [256]),
  (5, [512]),
  (6, [1024]),
  (7, [2048]),
  (8, [4096]),
  (9, [8192]),
  (10, [16_384]),
  (11, [32_768]),
]);
assert s.stats().liveBlocks[3] == 1;

// 2. free(0, 91): the 128-byte block at 0 goes on the class-3 list.
heap.free(a, 91);
expect([
  (3, [0, 128]),
  (4, [256]),
  (5, [512]),
  (6, [1024]),
  (7, [2048]),
  (8, [4096]),
  (9, [8192]),
  (10, [16_384]),
  (11, [32_768]),
]);
assert s.stats().liveBlocks[3] == 0;

// 3. alloc(16): classes 0–2 are empty, so the 128-byte block at 0 is popped
// and split: 64 B at 64, 32 B at 32 and 16 B at 16.
let b = heap.alloc(16);
assert s.offset(b) == 0;
expect([
  (0, [16]),
  (1, [32]),
  (2, [64]),
  (3, [128]),
  (4, [256]),
  (5, [512]),
  (6, [1024]),
  (7, [2048]),
  (8, [4096]),
  (9, [8192]),
  (10, [16_384]),
  (11, [32_768]),
]);
assert s.stats().liveBlocks[0] == 1;

// 4. alloc(100 KiB): a run of 2 fresh pages; the Region grows to 3 pages.
let c = heap.alloc(100 * 1024);
assert s.offset(c) == 65_536;
assert s.stats().regionPages == 3;
assert s.stats().liveRunPages == 2;
heap.check();

// 5. free(65536 / 16, 100 KiB): the run's pages go on the class-12 list,
// one by one.
heap.free(c, 100 * 1024);
assert s.stats().liveRunPages == 0;
expect([
  (0, [16]),
  (1, [32]),
  (2, [64]),
  (3, [128]),
  (4, [256]),
  (5, [512]),
  (6, [1024]),
  (7, [2048]),
  (8, [4096]),
  (9, [8192]),
  (10, [16_384]),
  (11, [32_768]),
  (12, [131_072, 65_536]),
]);

// The stats agree with the lists.
let stats = s.stats();
assert stats.regionPages == 3;
assert stats.freeBlocks == [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2];
assert stats.liveBlocks == [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
assert stats.liveRunPages == 0;

// Classes of sizes: 1–16 is class 0, 17–32 class 1, and so on.
assert s.classOf(1) == 0;
assert s.classOf(16) == 0;
assert s.classOf(17) == 1;
assert s.classOf(32) == 1;
assert s.classOf(33) == 2;
assert s.classOf(48) == 2;
assert s.classOf(64) == 2;
assert s.classOf(65) == 3;
assert s.classOf(91) == 3;
assert s.classOf(9986) == 10;
assert s.classOf(32_769) == 12;
assert s.classOf(65_536) == 12;
assert s.blockBytes(91) == 128;
assert s.blockBytes(65_536) == 65_536;
assert s.blockBytes(65_537) == 131_072;
assert s.blockBytes(100 * 1024) == 131_072;
for (size in Nat.range(1, 65_537)) {
  let n = s.classOf(size);
  assert 16 * 2 ** n >= size;
  assert n == 0 or 16 * 2 ** (n - 1 : Nat) < size;
};

// A 64 KiB request is class 12, not a run: it takes a page from the free
// list.
let d = heap.alloc(65_536);
assert s.offset(d) == 131_072;
assert s.stats().regionPages == 3;
assert s.stats().liveBlocks[12] == 1;
heap.check();

// Runs. A run takes whole fresh pages, an exact multiple of 64 KiB no
// more; its freed pages serve smaller requests, and a run never reuses them.
do {
  let heap = Tracked.new(16);
  let s = heap.state;
  let r = heap.alloc(200_000); // 4 pages: 200_000 / 65_536 rounded up
  assert s.offset(r) == 0;
  assert s.stats().regionPages == 4;
  assert s.stats().liveRunPages == 4;
  let two = heap.alloc(131_072); // exactly 2 pages
  assert s.offset(two) == 4 * 65_536;
  assert s.stats().regionPages == 6;
  assert s.stats().liveRunPages == 6;
  heap.free(r, 200_000);
  heap.check();
  assert s.stats().freeBlocks[12] == 4;

  // A new run takes fresh pages, though 4 free pages are on the list.
  let again = heap.alloc(70_000);
  assert s.offset(again) == 6 * 65_536;
  assert s.stats().regionPages == 8;

  // Requests of 64 KiB or less take the freed pages: four 40_000-byte
  // blocks (class 12), without growing the Region.
  let pages = [heap.alloc(40_000), heap.alloc(40_000), heap.alloc(40_000), heap.alloc(40_000)];
  assert s.stats().regionPages == 8;
  assert s.stats().freeBlocks[12] == 0;
  for (p in pages.values()) assert s.offset(p) < 4 * 65_536;
  heap.check();

  // Now every list is empty, so a 16-byte request grows the Region.
  ignore heap.alloc(16);
  assert s.stats().regionPages == 9;
  heap.free(two, 131_072);
  heap.free(again, 70_000);
  heap.check();
};

// Other units. The classes go from one unit to a page, so how many there
// are depends on the unit; the algorithm is the same.
func offsets(s : BuddyAlloc.State, n : Nat) : [Nat] = Tracked.freeList(s, n).map<Nat32, Nat>(func p = s.offset(p).toNat());

// 8-byte units: 14 classes, 8 B to 64 KiB.
do {
  let heap = Tracked.new(8);
  let s = heap.state;
  assert s.unitBytes() == 8;
  assert s.classes() == 14;
  assert s.classOf(1) == 0;
  assert s.classOf(8) == 0;
  assert s.classOf(9) == 1;
  assert s.classOf(16) == 1;
  assert s.classOf(91) == 4;
  assert s.classOf(65_536) == 13;
  assert s.blockBytes(5) == 8;
  assert s.blockBytes(91) == 128;

  // alloc(91): class 4. A page is split down to 128 bytes; the upper halves,
  // 128 B to 32 KiB, go on classes 4 to 12.
  let a = heap.alloc(91);
  assert a == 0;
  for (n in Nat.range(0, 14)) {
    assert offsets(s, n) == (if (n >= 4 and n <= 12) [8 * 2 ** n] else []);
  };

  // alloc(16): class 1. The 128-byte block at 128 is split: 64 B at 192,
  // 32 B at 160 and 16 B at 144 go on their lists.
  let b = heap.alloc(16);
  assert s.offset(b) == 128;
  assert offsets(s, 3) == [192];
  assert offsets(s, 2) == [160];
  assert offsets(s, 1) == [144];

  // alloc(8): class 0, from the 16-byte block at 144.
  let c = heap.alloc(8);
  assert s.offset(c) == 144;
  assert offsets(s, 0) == [152];
  assert s.offset(heap.alloc(1)) == 152;
  heap.check();
};

// 32-byte units: 12 classes. A 16-byte request takes a 32-byte block.
do {
  let heap = Tracked.new(32);
  let s = heap.state;
  assert s.classes() == 12;
  assert s.classOf(32) == 0;
  assert s.classOf(33) == 1;
  assert s.blockBytes(16) == 32;
  let a = heap.alloc(16);
  let b = heap.alloc(16);
  assert s.offset(a) == 0;
  assert s.offset(b) == 32;
  assert a == 0 and b == 1;
  heap.check();
};

// 64 KiB units: one class, a page. A pointer is a page number.
do {
  let heap = Tracked.new(65_536);
  let s = heap.state;
  assert s.classes() == 1;
  let a = heap.alloc(1);
  let b = heap.alloc(65_536);
  let c = heap.alloc(65_537); // a run of 2 pages
  assert [a, b, c] == [0, 1, 2];
  assert s.offset(c) == 131_072;
  assert s.stats().regionPages == 4;
  heap.free(a, 1);
  heap.free(c, 65_537);
  heap.check();
  assert offsets(s, 0) == [196_608, 131_072, 0];
  assert heap.alloc(100) == 3;
  heap.check();
};
