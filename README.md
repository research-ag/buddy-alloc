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
- **No merging** of freed blocks in this version. The layout already allows
  adding it later.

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
- **Runs:** a request over 64 KiB always takes fresh pages at the end of the
  Region. A freed run's pages go onto the class-12 list one by one, where they
  serve requests of 64 KiB or less, but never another run. So allocating and
  freeing runs grows the Region every time: 1000 rounds of allocating and
  freeing 100 KiB leave a Region of 2000 pages (125 MiB) with nothing
  allocated. The Region stops growing only when requests of 64 KiB or less
  use up the freed pages, or at `maxPages`.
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

On the IC, memory access costs more than computation. A message pays 160_000
instructions for each 64 KiB page of memory it writes and 80_000 for each
page it only reads, once per page however often it touches it. Region and
heap memory are charged alike. The allocator's own computation is 1_000 to
2_500 instructions per call, so the pages an operation touches decide its
cost.

### Pages touched

| Operation                                 | Region pages                                         |
| :---------------------------------------- | :--------------------------------------------------- |
| alloc, block on its free list             | reads the block's page (its free-list link)          |
| alloc, splitting a larger free block      | reads and writes one page: the one holding the block |
| alloc, growing the Region, 64 KiB or less | writes the new page when it splits it, else none     |
| alloc, run of k pages                     | none (fresh pages)                                   |
| free, 64 KiB or less                      | writes the block's page                              |
| free, run of k pages                      | writes each of its k pages                           |

- **At most one page per operation** for blocks of 64 KiB or less. A block
  is aligned to its own size, so it never spans two pages, and neither does
  any split that produces it.
- **alloc** usually adds nothing: a caller writes a new block in the same
  message, which pays for its page anyway.
- **free** writes a 4-byte link into the block, so it pays for the block's
  page, unless the message already wrote that page.
- Besides the Region, every operation reads or writes the free-list heads
  and counters in the `State`: a few arrays of 13 entries on the heap.

### Instructions

Measured with `mops bench` (mops 3.8.2, moc 2.2.8, wasm-opt -O3, pocket-ic
16.1.0, on Linux): instructions per operation, averaged over 1000
operations of one size in one message. The benchmarks are in
[`bench/`](https://github.com/research-ag/buddy-alloc/tree/main/bench).

| Operation                     |  16 B |  91 B | 1 KiB |  64 KiB | 100 KiB |
| :---------------------------- | ----: | ----: | ----: | ------: | ------: |
| alloc, block on its free list | 1_210 | 1_290 | 2_410 |   1_210 |   1_967 |
| alloc, splitting free pages   | 2_251 | 2_409 | 4_639 |   1_370 |   2_047 |
| alloc, growing the Region     | 2_412 | 2_570 | 4_807 |   2_184 |   1_935 |
| free                          | 1_247 | 1_407 | 3_647 | 161_167 | 321_823 |

- **Page charges are shared** by the operations of a cell that touch the
  same page. 1000 blocks of 16 B or 91 B lie on 1 or 2 pages, so page
  charges add at most about 320 instructions per operation. 1000 blocks of
  1 KiB lie on 16 pages, which adds about 1_300 per read and 2_600 per
  write. A 64 KiB block has a page of its own, and a 100 KiB run two.
- **A single operation in a message** pays its page charge alone: add
  160_000 to a free, as in the 64 KiB column.
- **pocket-ic doesn't charge the first read** of a page in a message, only
  later ones. The 64 KiB alloc row reads each page once, so it shows no
  page charge; on the IC it costs 80_000 more per operation. pocket-ic
  15.0.0, which measured this table before, charges only about 1_000 per
  4 KiB page written and nothing for reads.
- 100 KiB is a run of 2 pages: runs always take fresh pages, so every alloc
  row grows the Region for it. 64 KiB is class 12: it takes a whole page and
  never splits.
- With a skewed size mix (mostly 16-byte blocks, a few of 57 to 187 bytes),
  1000 allocations cost 1.26 M, 1.50 M and 1.42 M instructions on
  allocators holding 1000, 10_000 and 100_000 blocks
  ([`bench/workload.bench.mo`](https://github.com/research-ag/buddy-alloc/blob/main/bench/workload.bench.mo)).
  The computation doesn't depend on how full the allocator is; the
  differences are most likely page charges, from how many pages the reused
  blocks lie on.

Space: no per-block overhead. Rounding up to the class size wastes less than
half a block, and a run wastes less than one page. In the churn test (the
same size mix, 100_000 blocks, then a million random allocations and
frees), the Region doesn't grow and stays at about 89%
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
