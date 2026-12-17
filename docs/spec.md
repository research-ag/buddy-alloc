# BuddyAlloc: implementation spec

`BuddyAlloc` (mops package `buddy-alloc`) allocates and frees variable-size
byte blocks inside a single Motoko `Region` (IC stable memory). This document
specifies the first version, which never merges freed blocks.

## 1. Overview

- **One Region for all sizes.** Motoko gives a Region physical memory in
  8 MiB steps, and Regions can never shrink or be freed. So all sizes share
  one Region, with blocks of different sizes interleaved.
- **Power-of-two size classes:** from 16 bytes to 64 KiB. A larger block is
  split in halves to serve a smaller request, as in a buddy allocator.
- **A sized interface.** The caller passes the size to every call and keeps
  it. Blocks therefore have no header and store no length; an allocated block
  holds only the caller's bytes.
- **Requests over 64 KiB** get a run of whole 64 KiB pages. Freed runs stay
  whole and are reused (since after 0.0.1).
- **No merging:** freed blocks are never merged with their neighbors.

## 2. Constants

| Name            | Value          | Meaning                                                                              |
| --------------- | -------------- | ------------------------------------------------------------------------------------ |
| unit            | 16 bytes       | All sizes are rounded up to a multiple of it                                         |
| class n         | n = 0 … 12     | Block size `16 · 2^n`: 16 B, 32 B, … 64 KiB                                          |
| page            | 64 KiB         | One Wasm page, the same size as class 12; the Region grows in pages                  |
| `Ptr`           | `Nat32`        | Byte offset in the Region ÷ 16                                                       |
| `NIL`           | `0xFFFF_FFFF`  | "No block", marks the end of a free list                                             |
| max Region size | 2^20 − 1 pages | Just under 64 GiB. Every offset then fits a `Ptr`, and no block's `Ptr` equals `NIL` |

- **Alignment:** a block of class n always starts at a byte offset that is a
  multiple of its own size (`16 · 2^n`). A page starts at a multiple of 64 KiB.
- **Class of a size:** let `u` be the size rounded up to a multiple of 16.
  The class is the smallest n with `16 · 2^n ≥ u`. So sizes 1–16 are class 0,
  17–32 class 1, 33–64 class 2, and so on.

## 3. Interface

```motoko
module BuddyAlloc {
  public type Ptr = Nat32;
  public type State;   // section 4
  public type Stats = {
    regionPages : Nat;     // the Region's size in pages
    freeBlocks : [Nat];    // per class 0..12, blocks on the free list
    liveBlocks : [Nat];    // per class 0..12, blocks currently allocated
    liveRunPages : Nat;    // pages in currently allocated runs
    freeRunPages : Nat;    // pages in freed runs
  };

  public func new() : State;
  public func upgrade(old : StateV0) : State;                // from the State of 0.0.1
  public func alloc(self : State, size : Nat) : Ptr;
  public func allocChecked(self : State, size : Nat) : ?Ptr;  // null instead of a trap when the Region can't grow
  public func free(self : State, p : Ptr, size : Nat);
  public func offset(p : Ptr) : Nat64;                       // byte offset in the Region: p * 16
  public func region(self : State) : Region;                 // for Region.load*/store* at offset(p)
  public func stats(self : State) : Stats;
}
```

The first parameter is named `self` so that calls can use dot notation
(`state.alloc(size)`).

**Preconditions and behavior:**

- **`alloc` / `allocChecked`:**
  - `size ≥ 1`; `alloc(0)` traps.
  - They trap or return `null` when the Region can't grow: `Region.grow`
    failed, or the Region would pass its maximum size.
- **`free`:**
  - `size` must be exactly the size passed to `alloc` for that pointer.
  - Freeing with a wrong size, freeing twice, or freeing a pointer that was
    never allocated is undefined behavior: there is no header to check
    against. The debug check in section 7 catches it in tests.
- **Block contents:**
  - The caller reads and writes within the first `size` bytes of its block,
    at `offset(p)`.
  - A newly allocated block's contents are unspecified: it may hold old data
    or free-list pointers, even when it was cut from a freshly grown page.
    The caller must write before it reads.

## 4. State

```motoko
public type State = {
  region : Region;
  heads : [var Nat32];       // 13 free-list heads, one per class; NIL when empty
  freeBlocks : [var Nat];    // 13 counters, for stats()
  liveBlocks : [var Nat];    // 13 counters
  var liveRunPages : Nat;
  runs : Map<Nat, Nat32>;    // freed runs: length in pages -> head of their list
  var freeRunPages : Nat;
};
```

`StateV0`, the State of 0.0.1, is the same without `runs` and
`freeRunPages`.

- **Persistence:** the State is a stable type, kept in the actor with the
  rest of its state. Changing its fields later needs a migration.
- **Free lists:**
  - Singly linked and last-in first-out, one per class.
  - A free block's first 4 bytes hold the `Ptr` of the next free block of
    the same class (little-endian `Nat32`), or `NIL`.
  - Allocated blocks hold no list data.
- **No end offset:** the whole Region is always in use, as free blocks or
  allocated ones. It grows only when an allocation needs fresh pages, and
  then by exactly those pages. `Region.grow(region, k)` returns the previous
  size in pages, which is where the new pages start. It returns
  `0xFFFF_FFFF_FFFF_FFFF` on failure.

## 5. Algorithms

```
alloc(size):
  u = roundUp(size, 16)
  if u > 64 KiB: return allocRun(u)
  n = classOf(u)
  m = smallest class >= n whose free list is not empty
  if there is none:
    block = takeRun(1) or else grow(1)  // a page of a freed run, or a fresh one
    m = 12
  else:
    block = pop(m)
  while m > n:                          // split down to class n
    m -= 1
    push(block + 16 * 2^m, m)           // upper half onto the free list of class m
  return block / 16                     // the caller gets the lower half

free(p, size):
  u = roundUp(size, 16)
  if u > 64 KiB: return freeRun(p, u)
  push(p * 16, classOf(u))              // the whole class block, as it was allocated

allocRun(u):                            // u > 64 KiB
  k = ceil(u / 64 KiB)
  return (takeRun(k) or else grow(k)) / 16

freeRun(p, u):
  pushRun(p * 16, ceil(u / 64 KiB))

pushRun(run, k):                        // run: a byte offset; k pages
  store runs[k] (or NIL) in the first 4 bytes of run; runs[k] = run / 16
  freeRunPages += k

takeRun(k):                             // the lower k pages of a freed run, or none
  if freeRunPages < k: return none
  r = the smallest key of runs with r >= k; if there is none: return none
  run = runs[r] * 16
  runs[r] = the Ptr in the first 4 bytes of run; remove r if that is NIL
  freeRunPages -= r
  if r > k: pushRun(run + k * 64 KiB, r - k)
  return run

grow(k):                                // returns the byte offset of the first new page
  if regionPages + k > 2^20 - 1: fail
  old = Region.grow(region, k)
  if old == 0xFFFF_FFFF_FFFF_FFFF: fail
  return old * 64 KiB

push(block, n): store heads[n] in the first 4 bytes of block; heads[n] = block / 16
pop(n):         block = heads[n] * 16; heads[n] = the Ptr in the first 4 bytes of block; return block
```

"fail" means trap in `alloc` and return `null` in `allocChecked`. Update the
`stats()` counters in `alloc`, `free`, `push` and `pop`.

Notes:

- **Freed runs stay whole** (changed after 0.0.1, where a freed run's pages
  went onto the class-12 list one by one and a run always took fresh pages,
  so allocating and freeing runs grew the Region every time). A freed run
  goes on the list of its length in `runs`, linked through its first 4
  bytes. A key is removed when its list empties.
- **Pages from the class-12 list never form a run.** Nothing tracks which
  free pages are next to each other, and freed runs aren't merged with
  freed runs next to them. So a workload that keeps allocating and freeing runs grows
  the Region by every run's pages, unless smaller requests use up the freed
  pages.
- **No trimming.** A request uses its whole class block; for example, a
  91-byte request takes a 128-byte block. Don't return the unused end of a
  block to smaller free lists. A block freed that way comes back in pieces
  that a later request of the same size can't use, and under steady
  allocate/free traffic the Region keeps growing.
- **Keep the alignment.** Merging may be added in a later version. It relies
  on every block being aligned to its own size, with a block's buddy at
  offset XOR size, which the algorithm above guarantees.

**Cost:**

- **alloc:** at most 13 free-list checks, at most 12 splits (one 4-byte store
  each) and at most one `Region.grow`.
- **free:** one 4-byte store, for a run as well, plus a map update for a
  run.
- **Space:** no per-block overhead. Rounding up to the class size wastes less
  than half a block, and a run wastes less than one page.

## 6. Worked examples

They run in sequence, starting from an empty allocator; offsets are in bytes.

1. `alloc(91)`:
   - Class 3 (128 B).
   - No free blocks, so the Region grows to 1 page.
   - The page is split down, pushing 32 KiB at 32768, 16 KiB at 16384, 8 KiB
     at 8192, 4 KiB at 4096, 2 KiB at 2048, 1 KiB at 1024, 512 B at 512,
     256 B at 256 and 128 B at 128.
   - Returns offset 0.
2. `free(0, 91)`: pushes the 128-byte block at 0 onto the class-3 list.
3. `alloc(16)`:
   - Classes 0–2 are empty, so it pops the 128-byte block at 0.
   - Splitting pushes 64 B at 64, 32 B at 32 and 16 B at 16.
   - Returns offset 0.
4. `alloc(100 KiB)`:
   - A run of 2 pages: the Region grows to 3 pages.
   - Returns offset 65536.
5. `free(65536 / 16, 100 KiB)`: puts the run at 65536 on the list of freed
   runs of 2 pages. The class lists don't change.
6. `alloc(64 KiB)`: class 12, and the class-12 list is empty, so it takes
   the page at 65536 from the freed run, and the page at 131072 becomes a
   freed run of 1 page. Returns offset 65536.

## 7. Invariants and debug check

After every operation:

1. Every free block of class n starts at a multiple of `16 · 2^n` and lies
   inside the Region. Every freed run starts at a page and lies inside the
   Region, and no list of freed runs is empty.
2. Free blocks, freed runs and allocated blocks never overlap, and together
   they cover the whole Region exactly.
   - An allocated block's extent is its whole class block, or k whole pages
     for a run.
3. The Region has at most 2^20 − 1 pages.
4. The `stats()` counters match the free lists, the freed runs and the
   allocated blocks.

Provide a debug variant, used only in tests, that tracks allocated blocks
(pointer → size) and checks these invariants. It also catches a free with a
wrong size, a double free and a free of an unknown pointer.

## 8. Tests and benchmarks

- **Worked examples:** section 6 as unit tests.
- **Randomized test:**
  - Long random sequences of `alloc` and `free`.
  - Mostly small sizes (16 to a few hundred bytes), with some sizes between
    1 KiB and 64 KiB and some over 64 KiB.
  - Check the invariants periodically.
  - Write distinct bytes into every allocation, and check them before
    freeing it.
- **Churn:**
  - Fill the allocator, then run equal numbers of allocations and frees.
  - The Region's size should level off rather than keep growing.
  - Report it against the live bytes.
- **Upgrade:** the state and the block contents survive a canister upgrade.
- **Benchmark:** instructions per `alloc` and `free`, both with the needed
  class already on its free list and when a split or a grow is needed.

## 9. Not in this version

- **Merging freed buddies.** It is planned for later, using a bitmap of one
  bit per buddy pair and doubly linked free lists, and needs no change to the
  block layout.
- **Shrinking the Region.** Regions can't shrink.
- **Thread safety.** None is needed: canister messages run one at a time.
