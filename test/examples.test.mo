// @testmode wasi
// The worked examples of the spec (section 6), in sequence from an empty
// allocator, with every free list compared after each step.
import Array "mo:core/Array";
import Map "mo:core/Map";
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

// 5. free(65536 / 16, 100 KiB): the run goes whole on the list of freed
// runs of 2 pages. The class lists don't change.
heap.free(c, 100 * 1024);
assert s.stats().liveRunPages == 0;
assert s.stats().freeRunPages == 2;
assert Map.toArray<Nat, Nat32>(s.runs) == [(2, 4096)];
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

// The stats agree with the lists.
let stats = s.stats();
assert stats.regionPages == 3;
assert stats.freeBlocks == [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0];
assert stats.liveBlocks == [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
assert stats.liveRunPages == 0;
assert stats.freeRunPages == 2;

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

// A 64 KiB request is class 12, not a run. The class lists are empty from
// 12 down to its class, so it takes the first page of the freed run instead
// of growing the Region; the run's other page stays a freed run of 1 page.
let d = heap.alloc(65_536);
assert BuddyAlloc.offset(d) == 65_536;
assert s.stats().regionPages == 3;
assert s.stats().liveBlocks[12] == 1;
assert Map.toArray<Nat, Nat32>(s.runs) == [(1, 8192)];
heap.check();

// Runs. A run takes whole pages, an exact multiple of 64 KiB no more. A
// freed run serves later runs and, once the class lists are empty, smaller
// requests.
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
  assert s.stats().freeRunPages == 4;
  assert s.stats().freeBlocks[12] == 0;

  // A run of 2 pages takes the lower 2 pages of the freed run of 4; the
  // upper 2 stay a freed run.
  let again = heap.alloc(70_000);
  assert BuddyAlloc.offset(again) == 0;
  assert s.stats().regionPages == 6;
  assert Map.toArray<Nat, Nat32>(s.runs) == [(2, 2 * 4096)];
  heap.check();

  // A run of 3 pages finds no freed run that large and grows the Region.
  let three = heap.alloc(150_000);
  assert BuddyAlloc.offset(three) == 6 * 65_536;
  assert s.stats().regionPages == 9;

  // Requests of 64 KiB or less take the freed run's pages one by one when
  // their lists are empty: two 40_000-byte blocks (class 12), without
  // growing the Region.
  let p1 = heap.alloc(40_000);
  let p2 = heap.alloc(40_000);
  assert (BuddyAlloc.offset(p1), BuddyAlloc.offset(p2)) == (2 * 65_536, 3 * 65_536);
  assert s.stats().regionPages == 9;
  assert s.stats().freeRunPages == 0;
  heap.check();

  // Now every list is empty, so a 16-byte request grows the Region.
  ignore heap.alloc(16);
  assert s.stats().regionPages == 10;

  // Freed runs of different sizes stay apart: freeing the runs of 2 and 3
  // pages gives one list of each, not one run of 5.
  heap.free(again, 70_000);
  heap.free(three, 150_000);
  assert Map.toArray<Nat, Nat32>(s.runs) == [(2, 0), (3, 6 * 4096)];
  heap.free(two, 131_072);
  assert Map.toArray<Nat, Nat32>(s.runs) == [(2, 4 * 4096), (3, 6 * 4096)];
  assert Tracked.freeRuns(s, 2) == [4 * 4096, 0];
  heap.check();
};

// Allocating and freeing a run again and again reuses the same pages: the
// Region stays at 2 pages. Small blocks allocated in between take pages of
// the freed run, and the Region grows only by what they keep.
do {
  let s = BuddyAlloc.new();
  for (_ in Nat.range(0, 1000)) {
    let p = s.alloc(100 * 1024);
    s.free(p, 100 * 1024);
  };
  assert s.stats().regionPages == 2;

  let t = BuddyAlloc.new();
  for (_ in Nat.range(0, 1000)) {
    let p = t.alloc(100 * 1024);
    t.free(p, 100 * 1024);
    for (_ in Nat.range(0, 64)) ignore t.alloc(1024); // one page's worth
  };
  assert t.stats().regionPages == 1002;
};
