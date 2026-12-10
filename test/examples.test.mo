// @testmode wasi
// The worked examples of the spec (section 6), in sequence from an empty
// allocator, with every free list compared after each step.
import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";

let heap = Tracked.new();
let s = heap.state;

// The free lists of all classes, from their heads, as byte offsets.
func lists() : [[Nat]] = Array.tabulate<[Nat]>(
  BuddyAlloc.classes,
  func n = Tracked.freeList(s, n).map<Nat32, Nat>(func p = BuddyAlloc.offset(p).toNat()),
);

func expect(nonEmpty : [(Nat, [Nat])]) {
  let want = Array.tabulate<[Nat]>(
    BuddyAlloc.classes,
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
assert BuddyAlloc.offset(a) == 0;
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
assert BuddyAlloc.offset(b) == 0;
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
assert BuddyAlloc.offset(c) == 65_536;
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
assert BuddyAlloc.classOf(1) == 0;
assert BuddyAlloc.classOf(16) == 0;
assert BuddyAlloc.classOf(17) == 1;
assert BuddyAlloc.classOf(32) == 1;
assert BuddyAlloc.classOf(33) == 2;
assert BuddyAlloc.classOf(48) == 2;
assert BuddyAlloc.classOf(64) == 2;
assert BuddyAlloc.classOf(65) == 3;
assert BuddyAlloc.classOf(91) == 3;
assert BuddyAlloc.classOf(9986) == 10;
assert BuddyAlloc.classOf(32_769) == 12;
assert BuddyAlloc.classOf(65_536) == 12;
assert BuddyAlloc.blockBytes(91) == 128;
assert BuddyAlloc.blockBytes(65_536) == 65_536;
assert BuddyAlloc.blockBytes(65_537) == 131_072;
assert BuddyAlloc.blockBytes(100 * 1024) == 131_072;
for (size in Nat.range(1, 65_537)) {
  let n = BuddyAlloc.classOf(size);
  assert 16 * 2 ** n >= size;
  assert n == 0 or 16 * 2 ** (n - 1 : Nat) < size;
};

// A 64 KiB request is class 12, not a run: it takes a page from the free
// list.
let d = heap.alloc(65_536);
assert BuddyAlloc.offset(d) == 131_072;
assert s.stats().regionPages == 3;
assert s.stats().liveBlocks[12] == 1;
heap.check();

// Runs. A run takes whole fresh pages, an exact multiple of 64 KiB no
// more; its freed pages serve smaller requests, and a run never reuses them.
do {
  let heap = Tracked.new();
  let s = heap.state;
  let r = heap.alloc(200_000); // 4 pages: 200_000 / 65_536 rounded up
  assert BuddyAlloc.offset(r) == 0;
  assert s.stats().regionPages == 4;
  assert s.stats().liveRunPages == 4;
  let two = heap.alloc(131_072); // exactly 2 pages
  assert BuddyAlloc.offset(two) == 4 * 65_536;
  assert s.stats().regionPages == 6;
  assert s.stats().liveRunPages == 6;
  heap.free(r, 200_000);
  heap.check();
  assert s.stats().freeBlocks[12] == 4;

  // A new run takes fresh pages, though 4 free pages are on the list.
  let again = heap.alloc(70_000);
  assert BuddyAlloc.offset(again) == 6 * 65_536;
  assert s.stats().regionPages == 8;

  // Requests of 64 KiB or less take the freed pages: four 40_000-byte
  // blocks (class 12), without growing the Region.
  let pages = [heap.alloc(40_000), heap.alloc(40_000), heap.alloc(40_000), heap.alloc(40_000)];
  assert s.stats().regionPages == 8;
  assert s.stats().freeBlocks[12] == 0;
  for (p in pages.values()) assert BuddyAlloc.offset(p) < 4 * 65_536;
  heap.check();

  // Now every list is empty, so a 16-byte request grows the Region.
  ignore heap.alloc(16);
  assert s.stats().regionPages == 9;
  heap.free(two, 131_072);
  heap.free(again, 70_000);
  heap.check();
};
