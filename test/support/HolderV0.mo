// A canister on buddy-alloc 0.0.1, for test/replica/migrate.test.mo. It is
// upgraded to HolderV1, which migrates its allocator to the current version.
import Array "mo:core/Array";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Region "mo:core/Region";

import BuddyAlloc "BuddyAllocV0";

actor class HolderV0() {
  let heap = BuddyAlloc.new();
  // Every allocated block, with its size and its number.
  let blocks = List.empty<(BuddyAlloc.Ptr, Nat, Nat)>();
  var next = 0;

  func bytes(i : Nat, size : Nat) : Blob = Array.tabulate<Nat8>(size, func j = ((i + j) % 256).toNat8()).toBlob();

  func size(i : Nat) : Nat = switch (i % 5) {
    case 0 16;
    case 1 91;
    case 2 300;
    case 3 9986;
    case _ 70_000;
  };

  public func add(n : Nat) : async () {
    for (_ in Nat.range(0, n)) {
      let s = size(next);
      let p = heap.alloc(s);
      heap.region.storeBlob(BuddyAlloc.offset(p), bytes(next, s));
      blocks.add((p, s, next));
      next += 1;
    };
  };

  public func removeEvery(k : Nat) : async () {
    let kept = List.empty<(BuddyAlloc.Ptr, Nat, Nat)>();
    for ((p, s, i) in blocks.values()) {
      if (i % k == 0) heap.free(p, s) else kept.add((p, s, i));
    };
    blocks.clear();
    for (b in kept.values()) blocks.add(b);
  };

  public query func regionPages() : async Nat { heap.stats().regionPages };
};
