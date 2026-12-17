// @testmode wasi
// `coalesce`: merging free buddies.
import Array "mo:core/Array";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Region "mo:core/Region";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";
import Rng "support/Rng";

// The pointers of class n's free list, from its head.
func freeList(s : BuddyAlloc.State, n : Nat) : [BuddyAlloc.Ptr] {
  let out = List.empty<BuddyAlloc.Ptr>();
  var p = s.heads[n];
  while (p != 0xFFFF_FFFF) {
    out.add(p);
    p := s.region.loadNat32(BuddyAlloc.offset(p));
  };
  out.toArray();
};

// Two 16-byte blocks from one page: freed and coalesced, the page is whole
// again.
do {
  let heap = Tracked.new();
  let a = heap.alloc(16);
  let b = heap.alloc(16);
  assert (a, b) == (0, 1);
  heap.free(a, 16);
  heap.free(b, 16);
  assert heap.state.stats().freeBlocks == [2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0];
  heap.coalesce();
  heap.check();
  assert heap.state.stats().freeBlocks == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
  assert freeList(heap.state, 12) == [0];
};

// Merges stop at an allocated block: with block 1 allocated, block 0 stays
// in class 0, and nothing above it merges.
do {
  let heap = Tracked.new();
  let a = heap.alloc(16);
  let b = heap.alloc(16);
  heap.free(a, 16);
  heap.coalesce();
  heap.check();
  assert heap.state.stats().freeBlocks == [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0];
  heap.free(b, 16);
  heap.coalesce();
  heap.check();
  assert heap.state.stats().freeBlocks == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
};

// Blocks that aren't buddies don't merge, even when they are neighbors:
// 16 B blocks 1 and 2 are neighbors in different 32 B blocks. Afterwards,
// the free list is in address order.
do {
  let heap = Tracked.new();
  let ps = Array.tabulate<BuddyAlloc.Ptr>(8, func _ = heap.alloc(16));
  assert ps == [0, 1, 2, 3, 4, 5, 6, 7];
  for (i in [5, 1, 2, 6].values()) heap.free(ps[i], 16);
  heap.coalesce();
  heap.check();
  assert freeList(heap.state, 0) == [1, 2, 5, 6];
  assert heap.state.stats().freeBlocks[1] == 0;
};

// A shift in demand: 10_000 blocks of 128 B freed, then 10_000 of 256 B.
// Without coalesce the Region grows to 59 pages; with it, 40, as if the
// 256 B blocks had come first.
func shift(merge : Bool) : Nat {
  let s = BuddyAlloc.new();
  let ps = Array.tabulate<BuddyAlloc.Ptr>(10_000, func _ = s.alloc(128));
  assert s.stats().regionPages == 20;
  for (p in ps.values()) s.free(p, 128);
  if merge s.coalesce();
  for (_ in Nat.range(0, 10_000)) ignore s.alloc(256);
  s.stats().regionPages;
};
assert shift(false) == 59;
assert shift(true) == 40;

// Random sequences with coalesce in between: the invariants hold, and the
// allocated blocks keep their bytes.
type Block = { p : BuddyAlloc.Ptr; size : Nat; first : Nat8 };

func bytes(b : Block) : Blob = Array.tabulate<Nat8>(b.size, func i = b.first +% (i % 256).toNat8()).toBlob();

var merged = 0;
for (seed in ([1, 2, 3] : [Nat64]).values()) {
  let rng = Rng.Rng(seed);
  let heap = Tracked.new();
  let blocks = List.empty<Block>();
  for (round in Nat.range(0, 20)) {
    // Sizes from 1 byte up to a limit that doubles every round, from 16 B to
    // 4 KiB, and then starts over: freed small blocks serve the larger
    // requests of later rounds only after merging.
    let maxSize = 16 * 2 ** (round % 9);
    for (_ in Nat.range(0, 500)) {
      let size = rng.natRange(1, maxSize + 1);
      let b = { p = heap.alloc(size); size; first = rng.nat8() };
      heap.state.region.storeBlob(BuddyAlloc.offset(b.p), bytes(b));
      blocks.add(b);
    };
    // Free about 60%, at random.
    var i = 0;
    while (i < blocks.size()) {
      if (rng.natRange(0, 10) < 6) {
        let b = blocks.at(i);
        assert heap.state.region.loadBlob(BuddyAlloc.offset(b.p), b.size) == bytes(b);
        heap.free(b.p, b.size);
        let last = blocks.removeLast();
        switch last {
          case (?l) if (i < blocks.size()) blocks.put(i, l);
          case null {};
        };
      } else i += 1;
    };
    let before = heap.state.stats().freeBlocks;
    heap.coalesce();
    heap.check();
    if (before != heap.state.stats().freeBlocks) merged += 1;
    for (b in blocks.values()) {
      assert heap.state.region.loadBlob(BuddyAlloc.offset(b.p), b.size) == bytes(b);
    };
  };
};
// Most rounds merge something.
assert merged > 40;
