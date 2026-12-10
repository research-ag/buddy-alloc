// @testmode wasi
// Churn: fill the allocator, then run equal numbers of allocations and frees
// at random, and report the Region's size against the live bytes. Without
// trimming, each class reuses its own freed blocks, so the Region should
// level off rather than keep growing (spec, section 8).
//
// Sizes are those of appendix B of the design: 16, 91, 57, 123 and 187
// bytes, allocated 2100 : 90 : 5 : 2 : 1 times as often. Every live block is
// equally likely to be freed.
import Debug "mo:core/Debug";
import List "mo:core/List";
import Nat "mo:core/Nat";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";
import Rng "support/Rng";

let rng = Rng.Rng(0x6368_7572_6e5f_7465);

func randomSize() : Nat {
  let r = rng.natRange(0, 2198);
  if (r < 2100) 16 else if (r < 2190) 91 else if (r < 2195) 57 else if (r < 2197) 123 else 187;
};

let heap = BuddyAlloc.new();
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
    ops.toText() # " ops: " # liveBytes.toText() # " bytes live, Region " # region.toText() #
    " bytes, utilization " # (100 * liveBytes / region).toText() # "%"
  );
};

let fill = 100_000;
let churn = 1_000_000;

for (_ in Nat.range(0, fill)) alloc();
report(0);

var halfway = 0;
for (i in Nat.range(1, churn + 1)) {
  if (rng.natRange(0, 2) == 0) alloc() else free();
  if (i % 100_000 == 0) report(i);
  if (i == churn / 2) halfway := regionBytes();
};

// The second half of the churn grows the Region by at most 2%.
assert regionBytes() * 100 <= halfway * 102;
Tracked.checkState(heap, blocks.values());
