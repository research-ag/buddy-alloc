// What traps: a unit that isn't a power of two from 8 to 65536, a size of 0, an `alloc` that would grow the Region past
// `maxPages`, and, in the debug variant, a free with a wrong size, a double free and a free of
// a pointer that was never allocated.
//
// A trap ends a call, so each case runs in a call of its own, and the test
// checks that the call failed.
import Error "mo:core/Error";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import BuddyAlloc "../../src";
import Tracked "../../src/Tracked";

actor {
  public func allocZero() : async () {
    ignore BuddyAlloc.new(16).alloc(0);
  };

  public func allocCheckedZero() : async () {
    ignore BuddyAlloc.new(16).allocChecked(0);
  };

  public func freeZero() : async () {
    let s = BuddyAlloc.new(16);
    let p = s.alloc(16);
    s.free(p, 0);
  };

  public func allocOverMaxPages() : async () {
    let s = BuddyAlloc.new(16);
    ignore s.alloc((s.maxPages() + 1) * BuddyAlloc.pageBytes);
  };

  public func wrongSize() : async () {
    let heap = Tracked.new(16);
    let p = heap.alloc(91);
    heap.free(p, 90);
  };

  public func doubleFree() : async () {
    let heap = Tracked.new(16);
    let p = heap.alloc(91);
    heap.free(p, 91);
    heap.free(p, 91);
  };

  public func unknownPointer() : async () {
    let heap = Tracked.new(16);
    let p = heap.alloc(16);
    heap.free(p + 1, 16);
  };

  // The same calls, done right, don't trap.
  public func allRight() : async () {
    let heap = Tracked.new(16);
    let p = heap.alloc(91);
    heap.free(p, 91);
    let q = heap.alloc(100_000);
    heap.free(q, 100_000);
    heap.check();
  };

  public func classOfZero() : async () { ignore BuddyAlloc.new(16).classOf(0) };
  public func classOfRun() : async () { ignore BuddyAlloc.new(16).classOf(65_537) };
  public func blockBytesZero() : async () { ignore BuddyAlloc.new(16).blockBytes(0) };

  // Units: a power of two from 8 to 65536 bytes.
  public func unit0() : async () { ignore BuddyAlloc.new(0) };
  public func unit4() : async () { ignore BuddyAlloc.new(4) };
  public func unit24() : async () { ignore BuddyAlloc.new(24) };
  public func unit131072() : async () { ignore BuddyAlloc.new(131_072) };

  public func runTests() : async () {
    await allRight();
    // Each case, with a part of the message it must trap with.
    for (
      (name, bad, expected) in [
        ("allocZero", allocZero, "size 0"),
        ("allocCheckedZero", allocCheckedZero, "size 0"),
        ("freeZero", freeZero, "size 0"),
        ("allocOverMaxPages", allocOverMaxPages, "can't grow"),
        ("wrongSize", wrongSize, "freed with size 90, allocated with 91"),
        ("doubleFree", doubleFree, "is not allocated"),
        ("unknownPointer", unknownPointer, "is not allocated"),
        ("classOfZero", classOfZero, "size must be from 1 to 65536"),
        ("classOfRun", classOfRun, "size must be from 1 to 65536"),
        ("blockBytesZero", blockBytesZero, "size 0"),
        ("unit0", unit0, "the unit must be a power of two from 8 to 65536"),
        ("unit4", unit4, "the unit must be a power of two from 8 to 65536"),
        ("unit24", unit24, "the unit must be a power of two from 8 to 65536"),
        ("unit131072", unit131072, "the unit must be a power of two from 8 to 65536"),
      ].values()
    ) {
      let message = try { await bad(); "" } catch (e) { e.message() };
      if (not message.contains(#text expected)) {
        Runtime.trap(name # ": expected a trap with \"" # expected # "\", got \"" # message # "\"");
      };
    };
  };
};
