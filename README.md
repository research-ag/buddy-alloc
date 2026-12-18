# buddy-alloc

A buddy allocator for variable-size byte blocks in a single Motoko `Region`
(IC stable memory).

- **One Region for all sizes.** A Region costs physical memory in 8 MiB steps
  and can never shrink or be freed. A Region per size would waste up to 8 MiB
  each, so all sizes share one Region, with blocks of different sizes
  interleaved.
- **A unit chosen at creation:** a power of two from 8 bytes to 64 KiB. Sizes
  are rounded up to a multiple of it, and a pointer counts units.
- **Power-of-two classes** from one unit (class 0) to a 64 KiB page. A larger
  free block is split in halves to serve a smaller request. Every block is
  aligned to its own size, and a block's buddy is at its offset XOR its size.
- **A sized interface.** The caller passes the size to every call and keeps
  it, as with Rust's allocator interface. Blocks therefore have no header and
  store no length: an allocated block holds only the caller's bytes.
- **Requests over 64 KiB** get a run of whole 64 KiB pages.
- **Constant time** for blocks of 64 KiB or less: `alloc` checks at most 14
  free lists and splits at most 13 times, and `free` is one 4-byte store.
  Freeing a run of k pages takes k stores, one per page.
- **No merging** of freed blocks in this version. The layout already allows
  adding it later.

The design is specified in
[docs/spec.md](https://github.com/research-ag/buddy-alloc/blob/main/docs/spec.md),
with the unit fixed at 16 bytes, as in version 0.0.1. This version takes the
unit as a parameter. With a unit of 16 bytes it allocates the same blocks as
the spec: its worked examples are tested at that unit.

```
mops add buddy-alloc
```

## Usage

```motoko
import BuddyAlloc "mo:buddy-alloc";
import Region "mo:core/Region";

// In a persistent actor, keep the State in a top-level `let`.
let heap = BuddyAlloc.new(16);

// Store bytes: allocate their size and write them at the block's offset.
let data : Blob = "\01\02\03 some bytes";
let p = heap.alloc(data.size());
heap.region.storeBlob(heap.offset(p), data);

// The caller keeps the size, to read the bytes back...
assert heap.region.loadBlob(heap.offset(p), data.size()) == data;

// ...and to free the block.
heap.free(p, data.size());

// allocChecked returns null instead of trapping when the Region can't grow.
switch (heap.allocChecked(91)) {
  case (?q) heap.free(q, 91);
  case null {};
};
```

A `Ptr` is a `Nat32`: the block's byte offset divided by the unit.

## Choosing the unit

| Unit   | Classes | Largest Region | A 16-byte request takes |
| :----- | ------: | -------------: | ----------------------: |
| 8 B    |      14 |         32 GiB |                    16 B |
| 16 B   |      13 |         64 GiB |                    16 B |
| 32 B   |      12 |        128 GiB |                    32 B |
| 64 B   |      11 |        256 GiB |                    64 B |
| 64 KiB |       1 |        256 TiB |                  64 KiB |

- **Space:** a request takes the smallest block of the form `unit · 2^n` that
  holds it. A unit larger than the common sizes wastes space: in the churn
  test with the UTXO-set size mix, units of 8 and 16 bytes give the same
  Region at 89% utilization, 32-byte units only 52%.
- **Reach:** a pointer counts units, so the Region can hold 2^32 units, less
  one page (`maxPages`).
- **Speed:** an operation costs the same for every unit (see Costs).
- **At least 8 bytes:** room for two 4-byte pointers, as the doubly linked
  free lists of merging will need.

## Interface

```motoko
module BuddyAlloc {
  type Ptr = Nat32;
  type State;   // a stable type: keep it with the actor's state
  type Stats = {
    unitBytes : Nat;       // the unit
    regionPages : Nat;     // the Region's size in pages
    freeBlocks : [Nat];    // per class, blocks on the free list
    liveBlocks : [Nat];    // per class, blocks currently allocated
    liveRunPages : Nat;    // pages in currently allocated runs
  };

  func new(unitBytes : Nat) : State;                     // a power of two, 8 to 65536
  func alloc(self : State, size : Nat) : Ptr;            // traps if the Region can't grow
  func allocChecked(self : State, size : Nat) : ?Ptr;    // null instead
  func free(self : State, p : Ptr, size : Nat);          // size: exactly as allocated
  func offset(self : State, p : Ptr) : Nat64;            // byte offset in the Region
  func region(self : State) : Region;                    // also the field `region`
  func stats(self : State) : Stats;

  func unitBytes(self : State) : Nat;
  func classes(self : State) : Nat;                      // from one unit to a page
  func maxPages(self : State) : Nat;                     // 2^32 units, less one page
  func classOf(self : State, size : Nat) : Nat;          // 1 ≤ size ≤ 64 KiB
  func blockBytes(self : State, size : Nat) : Nat;       // the bytes a size occupies
}
```

- `new` traps if the unit isn't a power of two from 8 to 65536.
- `size` must be at least 1: `alloc(0)` traps.
- The caller reads and writes within the first `size` bytes of its block, at
  `offset(p)`. A new block's contents are unspecified: it may hold old data or
  free-list pointers, so write before you read.
- Freeing with a wrong size, freeing twice, or freeing a pointer that was
  never allocated is undefined behavior: there is no header to check against.
  Use the debug variant `Tracked` in tests to catch it.
- `alloc` and `allocChecked` fail when `Region.grow` fails, or when the Region
  would pass `maxPages`. The allocator is unchanged then.

## How it works

- **Free lists:** one per class, singly linked and last-in first-out. A free
  block's first 4 bytes hold the next block of its list. The list heads, the
  counters and the unit are in the `State` record, not in the Region.
- **Allocation:** the request's class n is the smallest with
  `unit · 2^n ≥ size`. It takes the first free block of class n or larger, or
  a fresh page when there is none, and splits it down to class n. The caller
  gets the lower half at every split; the upper halves go on their free
  lists.
- **Freeing** pushes the whole class block onto its free list.
- **Runs:** a request over 64 KiB always takes fresh pages at the end of the
  Region. A freed run's pages go onto the page class's list one by one, where
  they serve requests of 64 KiB or less.
- **No trimming:** a request uses its whole class block, for example 128 bytes
  for a 91-byte request. Giving the unused end back to smaller lists leaks
  under steady allocate/free traffic: the freed block comes back as pieces
  that the next request of the same size can't use.
- **No end offset:** the whole Region is always in use, as free blocks or
  allocated ones. It grows only when an allocation needs fresh pages, and then
  by exactly those pages.

## Debug variant

`Tracked` wraps the allocator and keeps every allocated block with its size.
It traps on a free with a wrong size, a double free and a free of a pointer
that was never allocated, and on an allocation that overlaps an allocated
block. `check` verifies all invariants: alignment, free and allocated blocks
covering the Region exactly without overlaps, and the counters of `stats`.

```motoko
import Tracked "mo:buddy-alloc/Tracked";

let heap = Tracked.new(16);
let p = heap.alloc(91);
heap.check();
heap.free(p, 91);
```

`Tracked.checkState(state, live)` checks a plain `BuddyAlloc.State` against
a list of its allocated blocks, for example after an upgrade.

## Costs

Measured with `mops bench` (moc 2.2.8, wasm-opt -O3, pocket-ic 15.0.0) with
16-byte units: instructions per operation, averaged over 1000 operations of
one size. The benchmarks are in
[`bench/`](https://github.com/research-ag/buddy-alloc/tree/main/bench).

| Operation                     |  16 B |  91 B | 1 KiB | 64 KiB | 100 KiB |
| :---------------------------- | ----: | ----: | ----: | -----: | ------: |
| alloc, block on its free list | 1_213 | 1_213 | 1_213 |  1_213 |   1_527 |
| alloc, splitting free pages   | 1_965 | 1_968 | 2_014 |  1_213 |   1_527 |
| alloc, growing the Region     | 1_967 | 1_970 | 2_024 |  1_803 |   1_495 |
| free                          |   888 |   895 |   950 |  1_891 |   3_705 |

- 100 KiB is a run of 2 pages: runs always take fresh pages, so every alloc
  row grows the Region for it. 64 KiB is the page class: it takes a whole
  page and never splits.
- On the IC, each 64 KiB Wasm page of stable memory that a message accesses
  costs extra, once per message. A free writes the block's first 4 bytes, so
  freeing a 64 KiB block always touches a page of its own, and freeing a run
  touches each of its pages: freeing a 64 KiB block costs about 1_000
  instructions more than freeing a 16-byte one.
- The cost doesn't depend on how full the allocator is: with the UTXO-set
  size mix, 1000 allocations cost 1.11 M, 1.10 M and 1.10 M instructions on
  allocators holding 1000, 10_000 and 100_000 blocks
  ([`bench/workload.bench.mo`](https://github.com/research-ag/buddy-alloc/blob/main/bench/workload.bench.mo)).
- Nor on the unit: an 8-byte allocation from the free list costs 1_213
  instructions with units of 8, 16, 32 and 64 bytes
  ([`bench/units.bench.mo`](https://github.com/research-ag/buddy-alloc/blob/main/bench/units.bench.mo)).

**Against the fixed unit.** Version 0.0.1, with the unit fixed at 16 bytes,
on the same benchmarks:

| Operation (16 B)                | 0.0.1 | Unit in `State` |   Difference |
| :------------------------------ | ----: | --------------: | -----------: |
| alloc, block on its free list   | 1_130 |           1_213 |  +83 (+7.3%) |
| alloc, splitting free pages     | 1_854 |           1_965 | +111 (+6.0%) |
| alloc, growing the Region       | 1_856 |           1_967 | +111 (+6.0%) |
| free                            |   848 |             888 |  +40 (+4.7%) |
| UTXO mix, 100_000 blocks: alloc | 1_016 |           1_099 |  +83 (+8.2%) |
| UTXO mix, 100_000 blocks: free  | 1_000 |           1_040 |  +40 (+4.0%) |

The unit is read from the `State` once per call; the rest of the difference
is passing it down and computing the shifts and the page class from it. No
operation allocates on the heap, in either version.

Space: no per-block overhead. Rounding up to the class size wastes less than
half a block, and a run wastes less than one page.

## Tests

```
mops test
```

The tests are in
[`test/`](https://github.com/research-ag/buddy-alloc/tree/main/test):

- `examples.test.mo`: the worked examples of the spec at 16-byte units, with
  every free list compared after each step; class boundaries; runs and the
  reuse of their pages; worked examples with units of 8 and 32 bytes and 64
  KiB.
- `random.test.mo`: long random sequences through `Tracked`, in six scenarios
  (mixed sizes at units of 16 bytes and 4 KiB, small sizes at 8 bytes, sizes
  at the class boundaries at 8, 16 and 32 bytes), with invariants checked
  every 500 operations and every block's bytes checked before it is freed.
- `churn.test.mo`: the Region's size against the live bytes under churn,
  with units of 8, 16 and 32 bytes.
- `limits.test.mo`: `allocChecked` when the Region can't grow: past
  `maxPages`, and when `Region.grow` fails; and `maxPages` for each unit.
- `cap.test.mo`: with 16-byte units, the Region grows to exactly `maxPages`,
  and its last page works like any other.
- `replica/traps.test.mo`: what traps, and with which message, including
  units that aren't allowed.
- `replica/checks.test.mo`: `Tracked` finds broken allocators: wrong
  counters, misaligned blocks, blocks outside the Region, gaps, overlaps and
  cycles.
- `replica/upgrade.test.mo`: the state, its unit and the blocks' contents
  survive a canister upgrade.
- `readme.test.mo`: the code of this README.

## Formatting

```bash
mops format
npx -y prettier --write '**/*.{json,md}'
```

## License

Apache-2.0. See
[LICENSE](https://github.com/research-ag/buddy-alloc/blob/main/LICENSE) and
[NOTICE](https://github.com/research-ag/buddy-alloc/blob/main/NOTICE).
