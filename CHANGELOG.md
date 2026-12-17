# buddy-alloc changelog

The shape of `BuddyAlloc.State`, which a canister stores, is part of the interface. A change to it is listed as **Breaking (stored state)**.

## Unreleased

- **Breaking (stored state):** freed runs are reused. A freed run stays whole, on a list of freed runs of its length, and serves later runs of that length or less; when the class lists are empty, it also serves smaller requests, page by page. Before, a freed run's pages went onto the class-12 list one by one, and every run took fresh pages, so allocating and freeing runs grew the Region every time. Freeing a run now writes only its first page.
  - `State` has two new fields, `runs` and `freeRunPages`; `Stats` has `freeRunPages`.
  - `StateV0` and `upgrade` migrate a 0.0.1 `State` in an actor's migration function.
  - `Tracked` checks the freed runs, and `Tracked.freeRuns` lists them.

## 0.0.1

- First version, as specified in `docs/spec.md`.
  - `BuddyAlloc`: a buddy allocator in one `Region`, with power-of-two classes from 16 bytes to 64 KiB and runs of whole pages above. A sized interface: `alloc`, `allocChecked`, `free`, `offset`, `region` and `stats`, plus `classOf` and `blockBytes`. Free lists are singly linked and LIFO; freed blocks are not merged.
  - The Region has at most 2^20 − 1 pages (`maxPages`), just under 64 GiB, so every block has a `Nat32` pointer.
  - `Tracked`: a debug variant that keeps the allocated blocks, catches wrong-size frees, double frees and frees of unknown pointers, and checks the invariants (`check`, `checkState`).
