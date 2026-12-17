// HolderV0 after an upgrade to the current buddy-alloc: its allocator is
// migrated with `BuddyAlloc.upgrade`. For test/replica/migrate.test.mo.
import Array "mo:core/Array";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Region "mo:core/Region";

import BuddyAlloc "../../src";
import Tracked "../../src/Tracked";

(
  with migration = func(old : { heap : BuddyAlloc.StateV0 }) : { heap : BuddyAlloc.State } = {
    heap = BuddyAlloc.upgrade(old.heap);
  }
)
actor class HolderV1() {
  let heap = BuddyAlloc.new();
  // Every allocated block, with its size and its number.
  let blocks = List.empty<(BuddyAlloc.Ptr, Nat, Nat)>();
  var next = 0;

  // The bytes of block number i: i, i + 1, … (mod 256).
  func bytes(i : Nat, size : Nat) : Blob = Array.tabulate<Nat8>(size, func j = ((i + j) % 256).toNat8()).toBlob();

  func size(i : Nat) : Nat = switch (i % 5) {
    case 0 16;
    case 1 91;
    case 2 300;
    case 3 9986;
    case _ 70_000;
  };

  /// Allocates and writes n blocks.
  public func add(n : Nat) : async () {
    for (_ in Nat.range(0, n)) {
      let s = size(next);
      let p = heap.alloc(s);
      heap.region.storeBlob(BuddyAlloc.offset(p), bytes(next, s));
      blocks.add((p, s, next));
      next += 1;
    };
  };

  /// Frees every k-th block.
  public func removeEvery(k : Nat) : async () {
    let kept = List.empty<(BuddyAlloc.Ptr, Nat, Nat)>();
    for ((p, s, i) in blocks.values()) {
      if (i % k == 0) heap.free(p, s) else kept.add((p, s, i));
    };
    blocks.clear();
    for (b in kept.values()) blocks.add(b);
  };

  /// Checks every block's bytes and the allocator's invariants.
  public query func verify() : async () {
    for ((p, s, i) in blocks.values()) {
      assert heap.region.loadBlob(BuddyAlloc.offset(p), s) == bytes(i, s);
    };
    Tracked.checkState(heap, blocks.values().map<(BuddyAlloc.Ptr, Nat, Nat), (BuddyAlloc.Ptr, Nat)>(func(p, s, _) = (p, s)));
  };

  public query func stats() : async BuddyAlloc.Stats { heap.stats() };

  public query func count() : async Nat { blocks.size() };
};
