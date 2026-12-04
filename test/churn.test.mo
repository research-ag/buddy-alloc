// @testmode wasi
// Churn: fill the allocator, then run equal numbers of allocations and frees
// at random, and report the Region's size against the live bytes. Without
// trimming, each class reuses its own freed blocks, so the Region should
// level off rather than keep growing (spec, section 8).
//
// Sizes are those of appendix B of the design: 16, 91, 57, 123 and 187
// bytes, allocated 2100 : 90 : 5 : 2 : 1 times as often. Every live block is
// equally likely to be freed.
//
// The same workload runs with units of 8, 16 and 32 bytes. Units of 8 and
// 16 bytes give every size the same block, so the same Region; with 32-byte
// units, every 16-byte block takes 32 bytes.
import Debug "mo:core/Debug";
import List "mo:core/List";
import Nat "mo:core/Nat";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";
import Rng "support/Rng";

// Returns the Region's size at the end, in bytes.
func churn(unit : Nat) : Nat {
  let rng = Rng.Rng(0x6368_7572_6e5f_7465);
  func randomSize() : Nat {
    let r = rng.natRange(0, 2198);
    if (r < 2100) 16 else if (r < 2190) 91 else if (r < 2195) 57 else if (r < 2197) 123 else 187;
  };

  let heap = BuddyAlloc.new(unit);
  let blocks = List.empty<(BuddyAlloc.Ptr, Nat)>();
  var liveBytes = 0;

  func alloc() {
    let size = randomSize();
    blocks.add((heap.alloc(size), size));
    liveBytes += size;
  };

  func free() {
    let j = rng.natRange(0, blocks.size());
    let (p, size) = blocks.at(j);
    blocks.put(j, blocks.at(blocks.size() - 1 : Nat));
    ignore blocks.removeLast();
    heap.free(p, size);
    liveBytes -= size;
  };

  func regionBytes() : Nat = heap.stats().regionPages * BuddyAlloc.pageBytes;

  func report(ops : Nat) {
    let region = regionBytes();
    Debug.print(
      "unit " # unit.toText() # ", " # ops.toText() # " ops: " # liveBytes.toText() # " bytes live, Region " #
      region.toText() # " bytes, utilization " # (100 * liveBytes / region).toText() # "%"
    );
  };

  let fill = 100_000;
  let ops = 1_000_000;

  for (_ in Nat.range(0, fill)) alloc();
  report(0);

  var halfway = 0;
  for (i in Nat.range(1, ops + 1)) {
    if (rng.natRange(0, 2) == 0) alloc() else free();
    if (i % 250_000 == 0) report(i);
    if (i == ops / 2) halfway := regionBytes();
  };

  // The second half of the churn grows the Region by at most 2%.
  assert regionBytes() * 100 <= halfway * 102;
  Tracked.checkState(heap, blocks.values());
  regionBytes();
};

let r8 = churn(8);
let r16 = churn(16);
let r32 = churn(32);
// The same random sequence: units of 8 and 16 bytes give the same blocks.
assert r8 == r16;
// 32-byte units take 16 more bytes for each 16-byte block.
assert r32 > r16 * 3 / 2;
