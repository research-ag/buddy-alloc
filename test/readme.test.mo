// @testmode wasi
// The code of the README, compiled and run, so that the examples there stay true.
import Region "mo:core/Region";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";

// Usage
do {
  // In a persistent actor, keep the State in a top-level `let`.
  let heap = BuddyAlloc.new();

  // Store bytes: allocate their size and write them at the block's offset.
  let data : Blob = "\01\02\03 some bytes";
  let p = heap.alloc(data.size());
  heap.region.storeBlob(BuddyAlloc.offset(p), data);

  // The caller keeps the size, to read the bytes back...
  assert heap.region.loadBlob(BuddyAlloc.offset(p), data.size()) == data;

  // ...and to free the block.
  heap.free(p, data.size());

  // allocChecked returns null instead of trapping when the Region can't grow.
  switch (heap.allocChecked(91)) {
    case (?q) heap.free(q, 91);
    case null {};
  };
};

// Debug variant
do {
  let heap = Tracked.new();
  let p = heap.alloc(91);
  heap.check();
  heap.free(p, 91);
};
