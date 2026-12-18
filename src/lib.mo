/// A buddy allocator for variable-size byte blocks in a single `Region`
/// (IC stable memory).
///
/// - **One Region for all sizes.** A Region costs physical memory in 8 MiB
///   steps and can never shrink or be freed, so all sizes share one Region,
///   with blocks of different sizes interleaved.
/// - **A unit chosen at creation**: a power of two from 8 bytes to 64 KiB.
///   Sizes are rounded up to a multiple of it, and a pointer counts units.
/// - **Power-of-two classes** from one unit (class 0) to a 64 KiB page. A
///   larger free block is split in halves to serve a smaller request. Every
///   block is aligned to its own size.
/// - **Sized interface.** The caller passes the size to every call and keeps
///   it. Blocks have no header and store no length: an allocated block holds
///   only the caller's bytes.
/// - **Requests over 64 KiB** get a run of whole pages at the end of the
///   Region.
/// - **No merging** of freed blocks in this version.
///
/// ```motoko
/// import BuddyAlloc "mo:buddy-alloc";
/// import Region "mo:core/Region";
///
/// let heap = BuddyAlloc.new(16);
/// let p = heap.alloc(5);
/// heap.region.storeBlob(heap.offset(p), "hello");
/// assert heap.region.loadBlob(heap.offset(p), 5) == "hello";
/// heap.free(p, 5);
/// ```
///
/// The design is specified in
/// [docs/spec.md](https://github.com/research-ag/buddy-alloc/blob/main/docs/spec.md),
/// for a unit fixed at 16 bytes.
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Region "mo:core/Region";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";

module {

  // Types

  /// A block: its byte offset in the Region divided by the unit.
  public type Ptr = Nat32;

  /// The allocator. A stable type: keep it in the actor with the rest of its
  /// state. Its fields are read by `stats` and by the `Tracked` debug
  /// variant; don't change them from outside.
  public type State = {
    /// Holds every block, free or allocated.
    region : Region.Region;
    /// The unit is `2^shift` bytes, for a shift from 3 to 16.
    shift : Nat64;
    /// The head of each class's free list, `nil` when it is empty. Class n
    /// holds blocks of `2^n` units; the last class is a 64 KiB page.
    heads : [var Ptr];
    /// Per class, the number of blocks on its free list.
    freeBlocks : [var Nat];
    /// Per class, the number of allocated blocks (runs not included).
    liveBlocks : [var Nat];
    /// The number of pages in allocated runs.
    var liveRunPages : Nat;
  };

  /// Counters, for metrics.
  public type Stats = {
    /// The unit, in bytes.
    unitBytes : Nat;
    /// The Region's size in 64 KiB pages.
    regionPages : Nat;
    /// Per class, the number of blocks on the free list.
    freeBlocks : [Nat];
    /// Per class, the number of blocks currently allocated.
    liveBlocks : [Nat];
    /// The number of pages in currently allocated runs.
    liveRunPages : Nat;
  };

  // Constants

  /// A Wasm page, in bytes: the size of the largest class, and the step by
  /// which the Region grows.
  public let pageBytes : Nat = 65_536;

  /// The smallest unit, in bytes: room for two 4-byte pointers, as doubly
  /// linked free lists will need when merging is added.
  public let minUnitBytes : Nat = 8;

  /// The largest unit, in bytes: a page.
  public let maxUnitBytes : Nat = 65_536;

  /// "No block": the end of a free list.
  public let nil : Ptr = 0xFFFF_FFFF;

  let growFailed : Nat64 = 0xFFFF_FFFF_FFFF_FFFF;

  // Interface

  /// A new, empty allocator, with a new Region of size 0.
  ///
  /// `unitBytes` is the smallest block, a power of two from 8 to 65536.
  /// Sizes are rounded up to a multiple of it. A pointer counts units, so
  /// the Region can hold up to 2^32 units: 32 GiB with 8-byte units, 64 GiB
  /// with 16-byte units, and so on (`maxPages`).
  ///
  /// Traps if `unitBytes` isn't such a power of two.
  public func new(unitBytes : Nat) : State {
    var shift = 3;
    while (shift < 16 and 2 ** shift < unitBytes) shift += 1;
    if (2 ** shift != unitBytes) {
      Runtime.trap("BuddyAlloc.new: the unit must be a power of two from 8 to 65536 bytes");
    };
    let classes = 17 - shift : Nat;
    {
      region = Region.new();
      shift = shift.toNat64();
      heads = VarArray.repeat<Ptr>(nil, classes);
      freeBlocks = VarArray.repeat<Nat>(0, classes);
      liveBlocks = VarArray.repeat<Nat>(0, classes);
      var liveRunPages = 0;
    };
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
    let shift = self.shift;
    if (size > pageBytes) {
      let k = pagesOf(size);
      self.liveRunPages -= k;
      let top = pageClass(shift);
      let units = pageUnits(shift);
      var page = p;
      var i = 0;
      while (i < k) {
        push(self, shift, page, top);
        page += units;
        i += 1;
      };
      return;
    };
    let n = classOfSmall(shift, size);
    self.liveBlocks[n] -= 1;
    push(self, shift, p, n);
  };

  /// The block's byte offset in the Region: `p` times the unit.
  public func offset(self : State, p : Ptr) : Nat64 = p.toNat64() << self.shift;

  /// The Region that holds the blocks, for `Region.load*` and `Region.store*`
  /// at `offset(p)`. The same as the field `region`.
  public func region(self : State) : Region.Region = self.region;

  /// The allocator's counters.
  public func stats(self : State) : Stats = {
    unitBytes = unitBytes(self);
    regionPages = self.region.size().toNat();
    freeBlocks = self.freeBlocks.toArray();
    liveBlocks = self.liveBlocks.toArray();
    liveRunPages = self.liveRunPages;
  };

  // Sizes

  /// The unit, in bytes.
  public func unitBytes(self : State) : Nat = ((1 : Nat64) << self.shift).toNat();

  /// The number of classes: from one unit (class 0) to a page.
  public func classes(self : State) : Nat = self.heads.size();

  /// The largest Region, in pages: 2^32 units, less one page. Every block
  /// then has a `Ptr`, and none equals `nil`.
  public func maxPages(self : State) : Nat = maxPagesOf(self.shift);

  /// The class of a size from 1 to 64 KiB: the smallest n with
  /// `unit · 2^n ≥ size`. Traps on 0 and on sizes over 64 KiB, which are
  /// runs.
  public func classOf(self : State, size : Nat) : Nat {
    if (size == 0 or size > pageBytes) {
      Runtime.trap("BuddyAlloc.classOf: size must be from 1 to 65536");
    };
    classOfSmall(self.shift, size);
  };

  /// The bytes of the Region that an allocation of `size` occupies: its whole
  /// class block, or its whole pages for a run. Traps on 0.
  public func blockBytes(self : State, size : Nat) : Nat {
    if (size == 0) Runtime.trap("BuddyAlloc.blockBytes: size 0");
    if (size > pageBytes) pagesOf(size) * pageBytes else unitBytes(self) * 2 ** classOfSmall(self.shift, size);
  };

  // With the unit 2^shift bytes and 1 ≤ size ≤ 64 KiB: u = ceil(size / unit)
  // units, and the class is the number of bits of u − 1.
  func classOfSmall(shift : Nat64, size : Nat) : Nat {
    let u1 = (size - 1 : Nat).toNat64() >> shift;
    (64 - Nat64.bitcountLeadingZero(u1)).toNat();
  };

  // The class of a page, the last one.
  func pageClass(shift : Nat64) : Nat = (16 - shift).toNat();

  // The units in a page.
  func pageUnits(shift : Nat64) : Nat32 = (1 : Nat32) << (16 - shift).toNat32();

  func maxPagesOf(shift : Nat64) : Nat = (((1 : Nat64) << (16 + shift)) - 1).toNat();

  // The number of pages of a run.
  func pagesOf(size : Nat) : Nat = (size + pageBytes - 1 : Nat) / pageBytes;

  // Algorithms

  // `alloc`, with `nil` when the Region can't grow. The unit is read once
  // and passed down.
  func allocOrNil(self : State, size : Nat) : Ptr {
    if (size == 0) Runtime.trap("BuddyAlloc.alloc: size 0");
    let shift = self.shift;
    if (size > pageBytes) {
      let k = pagesOf(size);
      let p = grow(self, shift, k);
      if (p != nil) self.liveRunPages += k;
      return p;
    };
    let n = classOfSmall(shift, size);
    let top = pageClass(shift);
    // The smallest class ≥ n with a free block.
    var m = n;
    while (m <= top and self.heads[m] == nil) m += 1;
    let block = if (m <= top) {
      pop(self, shift, m);
    } else {
      let p = grow(self, shift, 1);
      if (p == nil) return nil;
      m := top;
      p;
    };
    // Split down to class n. The caller gets the lower half at every split,
    // the upper half goes on the free list of its class.
    while (m > n) {
      m -= 1;
      push(self, shift, block + ((1 : Nat32) << m.toNat32()), m);
    };
    self.liveBlocks[n] += 1;
    block;
  };

  // Grows the Region by k pages and returns the first of them, or `nil`.
  func grow(self : State, shift : Nat64, k : Nat) : Ptr {
    if (self.region.size().toNat() + k > maxPagesOf(shift)) return nil;
    let old = self.region.grow(k.toNat64());
    if (old == growFailed) return nil;
    (old << (16 - shift)).toNat32();
  };

  // A free block's first 4 bytes hold the next block of its free list.
  func push(self : State, shift : Nat64, p : Ptr, n : Nat) {
    self.region.storeNat32(p.toNat64() << shift, self.heads[n]);
    self.heads[n] := p;
    self.freeBlocks[n] += 1;
  };

  func pop(self : State, shift : Nat64, n : Nat) : Ptr {
    let p = self.heads[n];
    self.heads[n] := self.region.loadNat32(p.toNat64() << shift);
    self.freeBlocks[n] -= 1;
    p;
  };

};
