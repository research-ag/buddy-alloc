// @testmode wasi
// The Region grows to exactly `maxPages` (2^20 − 1 pages, just under
// 64 GiB). The last page's `Ptr` is below `nil`, the Region's last bytes
// can be used, and one more page is refused.
//
// wasi maps stable memory lazily, so this takes no real memory where the
// host allows a 64 GiB mapping. Where it doesn't, the test checks that the
// refusal came from the host and stops.
import Debug "mo:core/Debug";
import Nat "mo:core/Nat";
import Region "mo:core/Region";
import Runtime "mo:core/Runtime";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";

let heap = Tracked.new();
let s = heap.state;
let max = BuddyAlloc.maxPages;

// A run of maxPages − 1 pages, then one 64 KiB block: the Region is full.
switch (heap.allocChecked((max - 1 : Nat) * BuddyAlloc.pageBytes)) {
  case null {
    // The allocator refuses this request only if Region.grow fails. Then a
    // Region of its own can't grow that far either.
    let failed : Nat64 = 0xFFFF_FFFF_FFFF_FFFF;
    if (Region.new().grow((max - 1 : Nat).toNat64()) != failed) {
      Runtime.trap("cap: the allocator refused a run that Region.grow allows");
    };
    assert s.stats().regionPages == 0;
    Debug.print("cap: skipped, the host can't map a 64 GiB Region");
  };
  case (?run) {
    assert run == 0;
    let last = heap.alloc(BuddyAlloc.pageBytes);
    assert s.stats().regionPages == max;
    // The last page starts at (2^20 − 2) · 64 KiB. Its Ptr is 0xFFFF_E000,
    // and even its last 16-byte unit, 0xFFFF_EFFF, is below nil.
    assert last == 0xFFFF_E000;
    assert BuddyAlloc.offset(last) == ((max - 1 : Nat) * BuddyAlloc.pageBytes).toNat64();
    // The Region's last 4 bytes.
    let end = BuddyAlloc.offset(last) + 65_532;
    s.region.storeNat32(end, 0xDEAD_BEEF);
    assert s.region.loadNat32(end) == 0xDEAD_BEEF;
    heap.check();

    // Nothing is free and the Region is full: one more page is refused,
    // for a class block and for a run, and the allocator is unchanged.
    let full = s.stats();
    assert heap.allocChecked(16) == null;
    assert heap.allocChecked(BuddyAlloc.pageBytes + 1) == null;
    assert s.stats() == full;

    // The last page, freed and split down to 16 bytes, serves requests
    // again, and the Region stays at maxPages.
    heap.free(last, BuddyAlloc.pageBytes);
    let small = heap.alloc(16);
    assert small == last;
    assert s.heads[0] == last + 1;
    assert s.heads[11] == last + 2048;
    assert s.stats().regionPages == max;
    heap.check();
  };
};
