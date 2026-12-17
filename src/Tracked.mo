/// A debug variant of the allocator, for tests.
///
/// It wraps a `BuddyAlloc.State` and keeps every allocated block with its
/// size, so it can catch what the allocator itself can't:
/// - a free with a wrong size,
/// - a double free, or a free of a pointer that was never allocated,
/// - an allocation that overlaps an allocated block.
///
/// `check` verifies all invariants of the spec (section 7). It walks every
/// free list and sorts all blocks, so call it periodically, not after every
/// operation of a long test.
///
/// ```motoko
/// import Tracked "mo:buddy-alloc/Tracked";
///
/// let heap = Tracked.new();
/// let p = heap.alloc(91);
/// heap.check();
/// heap.free(p, 91);
/// ```
import Array "mo:core/Array";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Region "mo:core/Region";
import Runtime "mo:core/Runtime";
import Types "mo:core/Types";
import VarArray "mo:core/VarArray";

import BuddyAlloc "lib";

module {

  /// A block, as in `BuddyAlloc`: its byte offset in the Region divided by 16.
  public type Ptr = BuddyAlloc.Ptr;

  public type Tracked = {
    /// The allocator itself.
    state : BuddyAlloc.State;
    /// Every allocated block, with the size passed to `alloc`.
    live : Map.Map<Ptr, Nat>;
  };

  /// A new, empty allocator with tracking.
  public func new() : Tracked = {
    state = BuddyAlloc.new();
    live = Map.empty<Ptr, Nat>();
  };

  /// `BuddyAlloc.alloc`, and traps if the block overlaps an allocated one or
  /// isn't aligned to its size inside the Region.
  public func alloc(self : Tracked, size : Nat) : Ptr {
    let p = self.state.alloc(size);
    record(self, p, size);
    p;
  };

  /// `BuddyAlloc.allocChecked`, with the checks of `alloc`.
  public func allocChecked(self : Tracked, size : Nat) : ?Ptr {
    let ?p = self.state.allocChecked(size) else return null;
    record(self, p, size);
    ?p;
  };

  /// `BuddyAlloc.free`. Traps instead if `p` isn't allocated (a double free,
  /// or a pointer that was never allocated), or if `size` isn't the size it
  /// was allocated with.
  public func free(self : Tracked, p : Ptr, size : Nat) {
    switch (self.live.get(p)) {
      case null {
        Runtime.trap("Tracked.free: block " # p.toText() # " is not allocated");
      };
      case (?allocated) {
        if (size != allocated) {
          Runtime.trap(
            "Tracked.free: block " # p.toText() # " freed with size " #
            size.toText() # ", allocated with " # allocated.toText()
          );
        };
      };
    };
    self.live.remove(p);
    self.state.free(p, size);
  };

  /// Checks all invariants; traps with a description on the first that fails.
  public func check(self : Tracked) {
    checkState(self.state, self.live.entries());
  };

  /// Checks the invariants of an allocator against a complete list of its
  /// allocated blocks `(p, size)`:
  /// 1. Every free block of class n is aligned to `16 · 2^n` and lies inside
  ///    the Region; every allocated block is aligned to its class (a run to a
  ///    page).
  /// 2. Free blocks, freed runs and allocated blocks never overlap, and
  ///    together they cover the whole Region exactly. Every freed run starts
  ///    at a page, and no list of freed runs is empty.
  /// 3. The Region has at most `maxPages` pages.
  /// 4. The counters of `stats()` match the free lists, the freed runs and
  ///    the allocated blocks.
  public func checkState(state : BuddyAlloc.State, live : Types.Iter<(Ptr, Nat)>) {
    let pages = state.region.size().toNat();
    if (pages > BuddyAlloc.maxPages) fail("the Region has " # pages.toText() # " pages");
    let regionUnits = pages * 4096;

    // Every block as (start, length) in 16-byte units.
    var blocks : [var (Nat, Nat)] = VarArray.repeat<(Nat, Nat)>((0, 0), 64);
    var count = 0;
    func add(start : Nat, length : Nat) {
      if (count == blocks.size()) {
        let old = blocks;
        blocks := VarArray.tabulate<(Nat, Nat)>(2 * old.size(), func i = if (i < old.size()) old[i] else (0, 0));
      };
      blocks[count] := (start, length);
      count += 1;
    };

    // The free lists. A cycle is found by Brent's algorithm: `mark` is a
    // block already visited, and moves up to the current block after 1, 2,
    // 4, ... steps. A list with a cycle comes back to `mark` within about
    // three times as many steps as it has distinct blocks.
    for (n in Nat.range(0, BuddyAlloc.classes)) {
      let length = 2 ** n;
      var p = state.heads[n];
      var listed = 0;
      var mark = BuddyAlloc.nil;
      var sinceMark = 0;
      var markEvery = 1;
      while (p != BuddyAlloc.nil) {
        if (p == mark) fail("the free list of class " # n.toText() # " has a cycle");
        let start = p.toNat();
        if (start % length != 0) {
          fail("free block " # p.toText() # " of class " # n.toText() # " is not aligned");
        };
        if (start + length > regionUnits) {
          fail("free block " # p.toText() # " of class " # n.toText() # " is outside the Region");
        };
        add(start, length);
        listed += 1;
        sinceMark += 1;
        if (sinceMark == markEvery) {
          mark := p;
          markEvery *= 2;
          sinceMark := 0;
        };
        p := state.region.loadNat32(BuddyAlloc.offset(p));
      };
      if (listed != state.freeBlocks[n]) {
        fail(
          "class " # n.toText() # " has " # listed.toText() # " free blocks, counted " #
          state.freeBlocks[n].toText()
        );
      };
    };

    // The freed runs: every list non-empty, every run inside the Region.
    var runPages = 0;
    for ((k, head) in state.runs.entries()) {
      if (k == 0) fail("a list of freed runs has 0 pages");
      if (head == BuddyAlloc.nil) fail("the list of freed runs of " # k.toText() # " pages is empty");
      let length = k * 4096;
      var p = head;
      var mark = BuddyAlloc.nil;
      var sinceMark = 0;
      var markEvery = 1;
      while (p != BuddyAlloc.nil) {
        if (p == mark) fail("the list of freed runs of " # k.toText() # " pages has a cycle");
        let start = p.toNat();
        if (start % 4096 != 0) fail("freed run " # p.toText() # " is not aligned to a page");
        if (start + length > regionUnits) fail("freed run " # p.toText() # " is outside the Region");
        add(start, length);
        runPages += k;
        sinceMark += 1;
        if (sinceMark == markEvery) {
          mark := p;
          markEvery *= 2;
          sinceMark := 0;
        };
        p := state.region.loadNat32(BuddyAlloc.offset(p));
      };
    };
    if (runPages != state.freeRunPages) {
      fail("freed runs have " # runPages.toText() # " pages, counted " # state.freeRunPages.toText());
    };

    // The allocated blocks.
    let liveBlocks = VarArray.repeat<Nat>(0, BuddyAlloc.classes);
    var liveRunPages = 0;
    for ((p, size) in live) {
      let length = BuddyAlloc.blockBytes(size) / 16;
      let alignment = if (size > BuddyAlloc.pageBytes) {
        liveRunPages += length / 4096;
        4096;
      } else {
        liveBlocks[BuddyAlloc.classOf(size)] += 1;
        length;
      };
      let start = p.toNat();
      if (start % alignment != 0) {
        fail("allocated block " # p.toText() # " of size " # size.toText() # " is not aligned");
      };
      add(start, length);
    };
    for (n in Nat.range(0, BuddyAlloc.classes)) {
      if (liveBlocks[n] != state.liveBlocks[n]) {
        fail(
          "class " # n.toText() # " has " # liveBlocks[n].toText() # " allocated blocks, counted " #
          state.liveBlocks[n].toText()
        );
      };
    };
    if (liveRunPages != state.liveRunPages) {
      fail("runs have " # liveRunPages.toText() # " pages, counted " # state.liveRunPages.toText());
    };

    // Sorted by start, the blocks must tile [0, regionUnits) exactly.
    let sorted = VarArray.tabulate<(Nat, Nat)>(count, func i = blocks[i]);
    sorted.sortInPlace(func(a, b) = Nat.compare(a.0, b.0));
    var end = 0;
    for ((start, length) in sorted.values()) {
      if (start < end) fail("the block at " # start.toText() # " overlaps the one before it");
      if (start > end) fail("the units " # end.toText() # " to " # start.toText() # " are in no block");
      end := start + length;
    };
    if (end != regionUnits) fail("the units from " # end.toText() # " to the end of the Region are in no block");
  };

  /// The blocks on the free list of class n, from its head. It follows the
  /// links without a check, so on a list with a cycle it doesn't return:
  /// call `check` or `checkState` first on an allocator that may be broken.
  public func freeList(state : BuddyAlloc.State, n : Nat) : [Ptr] {
    var list : [Ptr] = [];
    var p = state.heads[n];
    while (p != BuddyAlloc.nil) {
      list := list.concat([p]);
      p := state.region.loadNat32(BuddyAlloc.offset(p));
    };
    list;
  };

  /// The freed runs of k pages, from the head of their list. Like
  /// `freeList`, it doesn't check for a cycle.
  public func freeRuns(state : BuddyAlloc.State, k : Nat) : [Ptr] {
    var list : [Ptr] = [];
    var p = switch (state.runs.get(k)) { case (?q) q; case null BuddyAlloc.nil };
    while (p != BuddyAlloc.nil) {
      list := list.concat([p]);
      p := state.region.loadNat32(BuddyAlloc.offset(p));
    };
    list;
  };

  // Records a new block, and checks it against the Region and the
  // allocated blocks next to it.
  func record(self : Tracked, p : Ptr, size : Nat) {
    let start = p.toNat();
    let length = BuddyAlloc.blockBytes(size) / 16;
    let alignment = if (size > BuddyAlloc.pageBytes) 4096 else length;
    if (start % alignment != 0) fail("alloc(" # size.toText() # ") returned " # p.toText() # ", not aligned");
    if (start + length > self.state.region.size().toNat() * 4096) {
      fail("alloc(" # size.toText() # ") returned " # p.toText() # ", outside the Region");
    };
    // The nearest allocated block at or below p must end at or before it,
    // and the nearest above p must start at or after its end.
    switch (self.live.reverseEntriesFrom(p).next()) {
      case (?(q, qSize)) {
        if (q.toNat() + BuddyAlloc.blockBytes(qSize) / 16 > start) {
          fail("alloc(" # size.toText() # ") returned " # p.toText() # ", which overlaps block " # q.toText());
        };
      };
      case null {};
    };
    switch (self.live.entriesFrom(p).next()) {
      case (?(q, _)) {
        if (q.toNat() < start + length) {
          fail("alloc(" # size.toText() # ") returned " # p.toText() # ", which overlaps block " # q.toText());
        };
      };
      case null {};
    };
    self.live.add(p, size);
  };

  func fail(message : Text) : None = Runtime.trap("Tracked: " # message);

};
