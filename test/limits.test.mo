// @testmode wasi
// When the Region can't grow, `allocChecked` returns null and leaves the
// allocator unchanged. Two causes:
// - a request that would take the Region past `maxPages`, refused by the
//   allocator before `Region.grow` is called;
// - a request within `maxPages` for which `Region.grow` itself fails.
// `alloc` traps instead: see test/replica/traps.test.mo. Growth up to
// exactly `maxPages` is in test/cap.test.mo.
import Nat "mo:core/Nat";
import Region "mo:core/Region";
import Runtime "mo:core/Runtime";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";

let heap = Tracked.new();
let s = heap.state;
let p = heap.alloc(91);
let before = s.stats();
assert before.regionPages == 1;

// Past maxPages: refused before Region.grow is called.
assert heap.allocChecked((BuddyAlloc.maxPages + 1) * BuddyAlloc.pageBytes) == null;
assert heap.allocChecked(2 ** 100) == null;
// maxPages more pages: one page more than the cap, since the Region already
// has one.
assert heap.allocChecked(BuddyAlloc.maxPages * BuddyAlloc.pageBytes) == null;
assert s.stats() == before;
heap.check();

// Within maxPages, but Region.grow fails. Another Region first takes
// maxPages pages of stable memory. Then the run below, which would bring
// this Region to exactly maxPages, passes the allocator's check but not
// Region.grow: the two Regions together would need about 128 GiB, more than
// moc allows (`--max-stable-pages`, 100 GiB by default). On a host that
// can't map the other Region's 64 GiB at all, its grow fails, and so does
// this one. (wasi maps stable memory lazily, so a grow that succeeds takes
// no real memory.)
ignore Region.new().grow(BuddyAlloc.maxPages.toNat64());
let k : Nat = BuddyAlloc.maxPages - 1;
assert before.regionPages + k == BuddyAlloc.maxPages;
assert heap.allocChecked(k * BuddyAlloc.pageBytes) == null;
assert s.stats() == before;
heap.check();

// The allocator still works.
let ?q = heap.allocChecked(91) else Runtime.trap("allocChecked(91) failed");
assert BuddyAlloc.offset(q) == 128;
heap.free(p, 91);
heap.free(q, 91);
heap.check();
