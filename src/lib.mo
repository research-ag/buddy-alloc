/// A buddy allocator for variable-size byte blocks in a single `Region`
/// (IC stable memory).
///
/// - **One Region for all sizes.** A Region costs physical memory in 8 MiB
///   steps and can never shrink or be freed, so all sizes share one Region,
///   with blocks of different sizes interleaved.
/// - **Power-of-two classes** from 16 bytes (class 0) to 64 KiB (class 12).
///   A larger free block is split in halves to serve a smaller request.
///   Every block is aligned to its own size.
/// - **Sized interface.** The caller passes the size to every call and keeps
///   it. Blocks have no header and store no length: an allocated block holds
///   only the caller's bytes.
/// - **Requests over 64 KiB** get a run of whole pages: a freed run when one
///   is large enough, else fresh pages at the end of the Region.
/// - **No merging** of freed blocks in this version.
///
/// ```motoko
/// import BuddyAlloc "mo:buddy-alloc";
/// import Region "mo:core/Region";
///
/// let heap = BuddyAlloc.new();
/// let p = heap.alloc(5);
/// heap.region.storeBlob(BuddyAlloc.offset(p), "hello");
/// assert heap.region.loadBlob(BuddyAlloc.offset(p), 5) == "hello";
/// heap.free(p, 5);
/// ```
///
/// The full specification is in
/// [docs/spec.md](https://github.com/research-ag/buddy-alloc/blob/main/docs/spec.md).
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Region "mo:core/Region";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";

module {

  // Types

  /// A block: its byte offset in the Region divided by 16.
  public type Ptr = Nat32;

  /// The allocator. A stable type: keep it in the actor with the rest of its
  /// state. Its fields are read by `stats` and by the `Tracked` debug
  /// variant; don't change them from outside.
  public type State = {
    /// Holds every block, free or allocated.
    region : Region.Region;
    /// The head of each class's free list, `nil` when it is empty.
    heads : [var Ptr];
    /// Per class, the number of blocks on its free list.
    freeBlocks : [var Nat];
    /// Per class, the number of allocated blocks (runs not included).
    liveBlocks : [var Nat];
    /// The number of pages in allocated runs.
    var liveRunPages : Nat;
    /// Freed runs, by their number of pages: the head of a list of runs of
    /// that many pages. A free run's first 4 bytes hold the next run of its
    /// list. Lists are never empty: an emptied list's key is removed.
    runs : Map.Map<Nat, Ptr>;
    /// The number of pages in freed runs.
    var freeRunPages : Nat;
  };

  /// The `State` of version 0.0.1, for `upgrade`.
  public type StateV0 = {
    region : Region.Region;
    heads : [var Ptr];
    freeBlocks : [var Nat];
    liveBlocks : [var Nat];
    var liveRunPages : Nat;
  };

  /// Converts the state of version 0.0.1 to the current one, for an actor's
  /// migration function. The Region and every block stay where they are.
  public func upgrade(old : StateV0) : State = {
    region = old.region;
    heads = old.heads;
    freeBlocks = old.freeBlocks;
    liveBlocks = old.liveBlocks;
    var liveRunPages = old.liveRunPages;
    runs = Map.empty<Nat, Ptr>();
    var freeRunPages = 0;
  };

  /// Counters, for metrics.
  public type Stats = {
    /// The Region's size in 64 KiB pages.
    regionPages : Nat;
    /// Per class 0..12, the number of blocks on the free list.
    freeBlocks : [Nat];
    /// Per class 0..12, the number of blocks currently allocated.
    liveBlocks : [Nat];
    /// The number of pages in currently allocated runs.
    liveRunPages : Nat;
    /// The number of pages in freed runs.
    freeRunPages : Nat;
  };

  // Constants

  /// The smallest block, in bytes. Sizes are rounded up to a multiple of it.
  public let unitBytes : Nat = 16;

  /// A Wasm page, in bytes: the size of class 12, and the step by which the
  /// Region grows.
  public let pageBytes : Nat = 65_536;

  /// The number of classes: blocks of `16 · 2^n` bytes for n = 0 … 12.
  public let classes : Nat = 13;

  /// The largest Region, in pages: just under 64 GiB. Every block then has a
  /// `Ptr`, and none equals `nil`.
  public let maxPages : Nat = 1_048_575;

  /// "No block": the end of a free list.
  public let nil : Ptr = 0xFFFF_FFFF;

  let pageClass : Nat = 12;
  let pageUnits : Nat32 = 4096;
  let growFailed : Nat64 = 0xFFFF_FFFF_FFFF_FFFF;

  // Interface

  /// A new, empty allocator, with a new Region of size 0.
  public func new() : State = {
    region = Region.new();
    heads = VarArray.repeat<Ptr>(nil, classes);
    freeBlocks = VarArray.repeat<Nat>(0, classes);
    liveBlocks = VarArray.repeat<Nat>(0, classes);
    var liveRunPages = 0;
    runs = Map.empty<Nat, Ptr>();
    var freeRunPages = 0;
  };

  /// Allocates a block of at least `size` bytes and returns it. The caller
  /// may use its first `size` bytes, at `offset(p)` in the Region.
  ///
  /// The block's contents are unspecified: it may hold old data or free-list
  /// pointers. Write before you read.
  ///
  /// Traps if `size` is 0, or if the Region can't grow.
  public func alloc(self : State, size : Nat) : Ptr {
    let p = allocOrNil(self, size);
    if (p == nil) Runtime.trap("BuddyAlloc.alloc: the Region can't grow");
    p;
  };

  /// Like `alloc`, but returns `null` instead of trapping when the Region
  /// can't grow: `Region.grow` failed, or the Region would pass `maxPages`.
  /// The allocator is unchanged then. Traps if `size` is 0.
  public func allocChecked(self : State, size : Nat) : ?Ptr {
    let p = allocOrNil(self, size);
    if (p == nil) null else ?p;
  };

  /// Frees the block `p`. `size` must be exactly the size that was passed to
  /// `alloc` for it.
  ///
  /// Freeing with a wrong size, freeing twice, or freeing a pointer that was
  /// never allocated is undefined behavior: there is no header to check
  /// against. The `Tracked` variant catches these in tests.
  public func free(self : State, p : Ptr, size : Nat) {
    if (size == 0) Runtime.trap("BuddyAlloc.free: size 0");
    if (size > pageBytes) {
      let k = pagesOf(size);
      self.liveRunPages -= k;
      pushRun(self, p, k);
      return;
    };
    let n = classOfSmall(size);
    self.liveBlocks[n] -= 1;
    push(self, p, n);
  };

  /// The block's byte offset in the Region: `p * 16`.
  public func offset(p : Ptr) : Nat64 = p.toNat64() << 4;

  /// The Region that holds the blocks, for `Region.load*` and `Region.store*`
  /// at `offset(p)`. The same as the field `region`.
  public func region(self : State) : Region.Region = self.region;

  /// The allocator's counters.
  public func stats(self : State) : Stats = {
    regionPages = self.region.size().toNat();
    freeBlocks = self.freeBlocks.toArray();
    liveBlocks = self.liveBlocks.toArray();
    liveRunPages = self.liveRunPages;
    freeRunPages = self.freeRunPages;
  };

  // Sizes

  /// The class of a size from 1 to 64 KiB: the smallest n with
  /// `16 · 2^n ≥ size`. Traps on 0 and on sizes over 64 KiB, which are runs.
  public func classOf(size : Nat) : Nat {
    if (size == 0 or size > pageBytes) {
      Runtime.trap("BuddyAlloc.classOf: size must be from 1 to 65536");
    };
    classOfSmall(size);
  };

  /// The bytes of the Region that an allocation of `size` occupies: its whole
  /// class block, or its whole pages for a run. Traps on 0.
  public func blockBytes(size : Nat) : Nat {
    if (size == 0) Runtime.trap("BuddyAlloc.blockBytes: size 0");
    if (size > pageBytes) pagesOf(size) * pageBytes else unitBytes * 2 ** classOfSmall(size);
  };

  // 1 ≤ size ≤ 64 KiB. With u = ceil(size / 16) units, the class is the
  // number of bits of u − 1.
  func classOfSmall(size : Nat) : Nat {
    let u1 = ((size - 1 : Nat) / unitBytes).toNat64();
    (64 - Nat64.bitcountLeadingZero(u1)).toNat();
  };

  // The number of pages of a run.
  func pagesOf(size : Nat) : Nat = (size + pageBytes - 1 : Nat) / pageBytes;

  // Algorithms

  // `alloc`, with `nil` when the Region can't grow.
  func allocOrNil(self : State, size : Nat) : Ptr {
    if (size == 0) Runtime.trap("BuddyAlloc.alloc: size 0");
    if (size > pageBytes) {
      let k = pagesOf(size);
      let p = switch (takeRun(self, k)) {
        case (?p) p;
        case null grow(self, k);
      };
      if (p != nil) self.liveRunPages += k;
      return p;
    };
    let n = classOfSmall(size);
    // The smallest class ≥ n with a free block.
    var m = n;
    while (m < classes and self.heads[m] == nil) m += 1;
    let block = if (m < classes) {
      pop(self, m);
    } else {
      let p = switch (takeRun(self, 1)) {
        case (?p) p;
        case null grow(self, 1);
      };
      if (p == nil) return nil;
      m := pageClass;
      p;
    };
    // Split down to class n. The caller gets the lower half at every split,
    // the upper half goes on the free list of its class.
    while (m > n) {
      m -= 1;
      push(self, block + ((1 : Nat32) << m.toNat32()), m);
    };
    self.liveBlocks[n] += 1;
    block;
  };

  // Grows the Region by k pages and returns the first of them, or `nil`.
  func grow(self : State, k : Nat) : Ptr {
    if (self.region.size().toNat() + k > maxPages) return nil;
    let old = self.region.grow(k.toNat64());
    if (old == growFailed) return nil;
    old.toNat32() * pageUnits;
  };

  // A free block's first 4 bytes hold the next block of its free list.
  func push(self : State, p : Ptr, n : Nat) {
    self.region.storeNat32(offset(p), self.heads[n]);
    self.heads[n] := p;
    self.freeBlocks[n] += 1;
  };

  // Freed runs. A run of k pages goes on the list of k: one 4-byte store,
  // on its first page.
  func pushRun(self : State, p : Ptr, k : Nat) {
    let next = switch (self.runs.get(k)) { case (?q) q; case null nil };
    self.region.storeNat32(offset(p), next);
    self.runs.add(k, p);
    self.freeRunPages += k;
  };

  // The lower k pages of the smallest freed run of at least k pages, or
  // null. The rest of that run goes back as a run of its own.
  func takeRun(self : State, k : Nat) : ?Ptr {
    if (self.freeRunPages < k) return null;
    let ?(r, p) = self.runs.entriesFrom(k).next() else return null;
    let next = self.region.loadNat32(offset(p));
    if (next == nil) self.runs.remove(r) else self.runs.add(r, next);
    self.freeRunPages -= r;
    if (r > k) pushRun(self, p + k.toNat32() * pageUnits, r - k);
    ?p;
  };

  func pop(self : State, n : Nat) : Ptr {
    let p = self.heads[n];
    self.heads[n] := self.region.loadNat32(offset(p));
    self.freeBlocks[n] -= 1;
    p;
  };

};
