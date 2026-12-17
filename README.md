# buddy-alloc

A buddy allocator for variable-size byte blocks in a single Motoko `Region`
(IC stable memory).

- **One Region for all sizes.** A Region costs physical memory in 8 MiB steps
  and can never shrink or be freed. A Region per size would waste up to 8 MiB
  each, so all sizes share one Region, with blocks of different sizes
  interleaved.
- **Power-of-two classes** from 16 bytes (class 0) to 64 KiB (class 12). A
  larger free block is split in halves to serve a smaller request. Every block
  is aligned to its own size, and a block's buddy is at its offset XOR its
  size.
- **A sized interface.** The caller passes the size to every call and keeps
  it, as with Rust's allocator interface. Blocks therefore have no header and
  store no length: an allocated block holds only the caller's bytes.
- **Requests over 64 KiB** get a run of whole 64 KiB pages.
- **Constant time** for blocks of 64 KiB or less: `alloc` checks at most 13
  free lists and splits at most 12 times, and `free` is one 4-byte store.
  Freeing a run of k pages takes k stores, one per page.
- **No merging on `free`.** `coalesce` merges free buddies on request, for
  workloads where freed small blocks should serve larger requests.

The full specification is in
[docs/spec.md](https://github.com/research-ag/buddy-alloc/blob/main/docs/spec.md).

```
mops add buddy-alloc
```

## Usage

```motoko
import BuddyAlloc "mo:buddy-alloc";
import Region "mo:core/Region";

// In a persistent actor, keep the State in a top-level `let`.
let heap = BuddyAlloc.new();

// Store bytes: allocate their size and write them at the block's offset.
let data : Blob = "\01\02\03 some bytes";
let p = heap.alloc(data.size());
heap.region.storeBlob(BuddyAlloc.offset(p), data);

// The caller keeps the size, to read the bytes back...
assert heap.region.loadBlob(BuddyAlloc.offset(p), data.size()) == data;

// ...and to free the block.
heap.free(p, data.size());

// allocChecked returns null instead of trapping when the Region can't grow.
switch (heap.allocChecked(91)) {
  case (?q) heap.free(q, 91);
  case null {};
};
```

A `Ptr` is a `Nat32`: the block's byte offset divided by 16. It reaches just
under 64 GiB.

## Interface

```motoko
module BuddyAlloc {
  type Ptr = Nat32;
  type State;   // a stable type: keep it with the actor's state
  type Stats = {
    regionPages : Nat;     // the Region's size in pages
    freeBlocks : [Nat];    // per class 0..12, blocks on the free list
    liveBlocks : [Nat];    // per class 0..12, blocks currently allocated
    liveRunPages : Nat;    // pages in currently allocated runs
  };

  func new() : State;
  func alloc(self : State, size : Nat) : Ptr;            // traps if the Region can't grow
  func allocChecked(self : State, size : Nat) : ?Ptr;    // null instead
  func free(self : State, p : Ptr, size : Nat);          // size: exactly as allocated
  func offset(p : Ptr) : Nat64;                          // byte offset in the Region
  func region(self : State) : Region;                    // also the field `region`
  func stats(self : State) : Stats;
  func coalesce(self : State);                           // merges free buddies

  func classOf(size : Nat) : Nat;                        // 1 ≤ size ≤ 64 KiB
  func blockBytes(size : Nat) : Nat;                     // the bytes a size occupies
}
```

- `size` must be at least 1: `alloc(0)` traps.
- The caller reads and writes within the first `size` bytes of its block, at
  `offset(p)`. A new block's contents are unspecified: it may hold old data or
  free-list pointers, so write before you read.
- Freeing with a wrong size, freeing twice, or freeing a pointer that was
  never allocated is undefined behavior: there is no header to check against.
  Use the debug variant `Tracked` in tests to catch it.
- `alloc` and `allocChecked` fail when `Region.grow` fails, or when the Region
  would pass `maxPages` (2^20 − 1 pages). The allocator is unchanged then.

## How it works

- **Free lists:** one per class, singly linked and last-in first-out. A free
  block's first 4 bytes hold the next block of its list. The list heads and
  the counters are in the `State` record, not in the Region.
- **Allocation:** the request's class n is the smallest with
  `16 · 2^n ≥ size`. It takes the first free block of class n or larger, or a
  fresh page when there is none, and splits it down to class n. The caller
  gets the lower half at every split; the upper halves go on their free
  lists.
- **Freeing** pushes the whole class block onto its free list.
- **Merging:** `coalesce` merges every pair of free buddies, class by class
  from 16 bytes up, so merges cascade up to whole pages. For each class it
  reads the free list into a heap array, sorts it, and rebuilds the list in
  address order, with merged pairs moved one class up. `free` never merges:
  merging there would write two or three more pages per `free` (the buddy's
  list neighbors), and it saves space only where freed small blocks would
  otherwise sit unused while larger requests grow the Region.
- **Runs:** a request over 64 KiB always takes fresh pages at the end of the
  Region. A freed run's pages go onto the class-12 list one by one, where they
  serve requests of 64 KiB or less.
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

let heap = Tracked.new();
let p = heap.alloc(91);
heap.check();
heap.free(p, 91);
```

`Tracked.checkState(state, live)` checks a plain `BuddyAlloc.State` against
a list of its allocated blocks, for example after an upgrade.

## Costs

Measured with `mops bench` (moc 2.2.8, wasm-opt -O3, pocket-ic 15.0.0):
instructions per operation, averaged over 1000 operations of one size. The
benchmarks are in
[`bench/`](https://github.com/research-ag/buddy-alloc/tree/main/bench).

| Operation                     |  16 B |  91 B | 1 KiB | 64 KiB | 100 KiB |
| :---------------------------- | ----: | ----: | ----: | -----: | ------: |
| alloc, block on its free list | 1_130 | 1_130 | 1_130 |  1_130 |   1_408 |
| alloc, splitting free pages   | 1_854 | 1_857 | 1_903 |  1_130 |   1_408 |
| alloc, growing the Region     | 1_856 | 1_859 | 1_912 |  1_625 |   1_376 |
| free                          |   848 |   855 |   910 |  1_851 |   3_511 |

- 100 KiB is a run of 2 pages: runs always take fresh pages, so every alloc
  row grows the Region for it. 64 KiB is class 12: it takes a whole page and
  never splits.
- On the IC, the first write to a 4 KiB page of stable memory in a message
  costs extra. A free writes the block's first 4 bytes, so freeing a block of
  4 KiB or more always touches a page of its own, and freeing a run touches
  each of its pages: freeing a 64 KiB block costs about 1_000 instructions
  more than freeing a 16-byte one.
- The cost doesn't depend on how full the allocator is: with the UTXO-set
  size mix, 1000 allocations cost 1.03 M, 1.02 M and 1.02 M instructions on
  allocators holding 1000, 10_000 and 100_000 blocks
  ([`bench/workload.bench.mo`](https://github.com/research-ag/buddy-alloc/blob/main/bench/workload.bench.mo)).

`coalesce` costs about 2_500 to 4_600 instructions per free block, measured
on 1000 to 100_000 free 16-byte blocks (pocket-ic 16.1.0):
0.29 to 0.46 billion instructions for 100_000 free blocks
([`bench/coalesce.bench.mo`](https://github.com/research-ag/buddy-alloc/blob/main/bench/coalesce.bench.mo)).
Its heap arrays take about 12 bytes per free block while it runs (measured).

Space: no per-block overhead. Rounding up to the class size wastes less than
half a block, and a run wastes less than one page. In the churn test (the
UTXO-set size mix of the spec's appendix B, 100_000 blocks, then a million
random allocations and frees), the Region doesn't grow and stays at about 89%
utilization.

## Tests

```
mops test
```

The tests are in
[`test/`](https://github.com/research-ag/buddy-alloc/tree/main/test):

- `examples.test.mo`: the worked examples of the spec, with every free list
  compared after each step; class boundaries; runs and the reuse of their
  pages.
- `random.test.mo`: long random sequences through `Tracked`, in three
  scenarios (mixed sizes, small sizes, sizes at the class boundaries), with
  invariants checked every 500 operations and every block's bytes checked
  before it is freed.
- `coalesce.test.mo`: merging free buddies, up to whole pages and stopping
  at allocated blocks; the 128 B to 256 B shift in demand; random rounds
  with `coalesce` and invariant checks in between.
- `churn.test.mo`: the Region's size against the live bytes under churn.
- `limits.test.mo`: `allocChecked` when the Region can't grow: past
  `maxPages`, and when `Region.grow` fails.
- `cap.test.mo`: the Region grows to exactly `maxPages`, and its last page
  works like any other.
- `replica/traps.test.mo`: what traps, and with which message.
- `replica/checks.test.mo`: `Tracked` finds broken allocators: wrong
  counters, misaligned blocks, blocks outside the Region, gaps, overlaps and
  cycles.
- `replica/upgrade.test.mo`: the state and the blocks' contents survive a
  canister upgrade.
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
