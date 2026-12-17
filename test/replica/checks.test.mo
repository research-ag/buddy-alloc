// The debug variant finds broken allocators: each case below corrupts a
// healthy allocator in one way, and `check` (or `alloc`) must trap on it.
// Without this, a checker that finds nothing would let every other test
// pass.
//
// A trap ends a call, so each case runs in a call of its own, and the test
// checks that the call failed.
import Error "mo:core/Error";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Region "mo:core/Region";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import BuddyAlloc "../../src";
import Tracked "../../src/Tracked";

actor {
  // A healthy allocator: one page split down to class 0 by alloc(16), with
  // a 91-byte block allocated next to it. Free lists of classes 0–11 are
  // not empty.
  func healthy() : Tracked.Tracked {
    let heap = Tracked.new();
    ignore heap.alloc(16);
    ignore heap.alloc(91);
    heap.check();
    heap;
  };

  public func healthyPasses() : async () {
    let heap = healthy();
    let run = heap.alloc(100_000);
    heap.free(run, 100_000);
    heap.check();
  };

  // A healthy allocator with two freed runs of 2 pages, at pages 1 and 3.
  func withRuns() : Tracked.Tracked {
    let heap = healthy();
    let a = heap.alloc(100_000);
    let b = heap.alloc(100_000);
    heap.free(a, 100_000);
    heap.free(b, 100_000);
    heap.check();
    heap;
  };

  // A freed-run page counter that is off by one.
  public func wrongFreeRunCount() : async () {
    let heap = withRuns();
    heap.state.freeRunPages += 1;
    heap.check();
  };

  // A freed run that doesn't start at a page.
  public func runMisaligned() : async () {
    let heap = withRuns();
    let ?head = heap.state.runs.get(2) else Runtime.trap("no freed runs");
    heap.state.runs.add(2, head + 1);
    heap.check();
  };

  // A list of freed runs that comes back to its head.
  public func runCycle() : async () {
    let heap = withRuns();
    let s = heap.state;
    let ?head = s.runs.get(2) else Runtime.trap("no freed runs");
    let second = s.region.loadNat32(BuddyAlloc.offset(head));
    s.region.storeNat32(BuddyAlloc.offset(second), head);
    heap.check();
  };

  // A free-list counter that is off by one.
  public func wrongFreeCount() : async () {
    let heap = healthy();
    heap.state.freeBlocks[4] += 1;
    heap.check();
  };

  // An allocated-block counter that is off by one.
  public func wrongLiveCount() : async () {
    let heap = healthy();
    heap.state.liveBlocks[0] += 1;
    heap.check();
  };

  // A run-page counter that is off by one.
  public func wrongRunCount() : async () {
    let heap = healthy();
    heap.state.liveRunPages += 1;
    heap.check();
  };

  // A list head that isn't aligned to its class.
  public func misaligned() : async () {
    let heap = healthy();
    let s = heap.state;
    // The class-4 block (256 B at 256) is replaced by one at 272: inside
    // the Region, the same length, but not aligned.
    s.heads[4] := s.heads[4] + 1;
    heap.check();
  };

  // A free block outside the Region.
  public func outside() : async () {
    let heap = healthy();
    let s = heap.state;
    s.region.storeNat32(BuddyAlloc.offset(s.heads[11]), 4096);
    s.freeBlocks[11] += 1;
    heap.check();
  };

  // A block dropped from its free list: part of the Region is in no block.
  public func gap() : async () {
    let heap = healthy();
    let s = heap.state;
    s.heads[5] := s.region.loadNat32(BuddyAlloc.offset(s.heads[5]));
    s.freeBlocks[5] -= 1;
    heap.check();
  };

  // A free block that is also allocated: the two overlap.
  public func overlap() : async () {
    let heap = healthy();
    let p = heap.alloc(32);
    // Freed behind the tracker's back, so the tracker still has it as
    // allocated. The counter is put back so that only the overlap is wrong.
    heap.state.free(p, 32);
    heap.state.liveBlocks[1] += 1;
    heap.check();
  };

  // A free list that loops back on itself.
  public func cycle() : async () {
    let heap = healthy();
    let s = heap.state;
    s.region.storeNat32(BuddyAlloc.offset(s.heads[6]), s.heads[6]);
    heap.check();
  };

  // A free list of three blocks whose last links back to its second, so
  // the cycle doesn't pass through the head.
  public func tailCycle() : async () {
    let heap = healthy();
    let blocks = [heap.alloc(1024), heap.alloc(1024), heap.alloc(1024)];
    for (p in blocks.values()) {
      heap.free(p, 1024);
    };
    let s = heap.state;
    let list = Tracked.freeList(s, 6);
    s.region.storeNat32(BuddyAlloc.offset(list[2]), list[1]);
    heap.check();
  };

  // An allocation that returns a block the tracker has as allocated.
  public func allocOverlap() : async () {
    let heap = healthy();
    let p = heap.alloc(16);
    heap.state.free(p, 16);
    ignore heap.alloc(16);
  };

  public func runTests() : async () {
    await healthyPasses();
    // Each case, with a part of the message it must trap with.
    for (
      (name, bad, expected) in [
        ("wrongFreeCount", wrongFreeCount, "free blocks, counted"),
        ("wrongLiveCount", wrongLiveCount, "allocated blocks, counted"),
        ("wrongRunCount", wrongRunCount, "runs have"),
        ("wrongFreeRunCount", wrongFreeRunCount, "freed runs have"),
        ("runMisaligned", runMisaligned, "is not aligned to a page"),
        ("runCycle", runCycle, "has a cycle"),
        ("misaligned", misaligned, "is not aligned"),
        ("outside", outside, "is outside the Region"),
        ("gap", gap, "are in no block"),
        ("overlap", overlap, "overlaps the one before it"),
        ("cycle", cycle, "has a cycle"),
        ("tailCycle", tailCycle, "has a cycle"),
        ("allocOverlap", allocOverlap, "which overlaps block"),
      ].values()
    ) {
      let message = try { await bad(); "" } catch (e) { e.message() };
      if (not message.contains(#text expected)) {
        Runtime.trap(name # ": expected a trap with \"" # expected # "\", got \"" # message # "\"");
      };
    };
  };
};
