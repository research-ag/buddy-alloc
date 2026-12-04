// @testmode wasi
// When the Region can't grow, `allocChecked` returns null and leaves the
// allocator unchanged. Two cases: a run that would pass `maxPages`, and a
// `Region.grow` that fails. The second relies on wasi mode, whose emulated
// stable memory can't grow by 64 GiB; on a replica the same grow succeeds.
// `alloc` traps instead: see test/replica/traps.test.mo.
import Runtime "mo:core/Runtime";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";

let heap = Tracked.new();
let s = heap.state;
let p = heap.alloc(91);
let before = s.stats();

// Over maxPages: refused before Region.grow is called.
assert heap.allocChecked((BuddyAlloc.maxPages + 1) * BuddyAlloc.pageBytes) == null;
assert heap.allocChecked(2 ** 100) == null;
assert s.stats() == before;

// Exactly maxPages more pages: within the allocator's limit, but
// Region.grow fails.
assert heap.allocChecked(BuddyAlloc.maxPages * BuddyAlloc.pageBytes) == null;
assert s.stats() == before;
heap.check();

// The allocator still works.
let ?q = heap.allocChecked(91) else Runtime.trap("allocChecked(91) failed");
assert BuddyAlloc.offset(q) == 128;
heap.free(p, 91);
heap.free(q, 91);
heap.check();
