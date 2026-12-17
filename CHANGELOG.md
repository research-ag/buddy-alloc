# buddy-alloc changelog

The shape of `BuddyAlloc.State`, which a canister stores, is part of the interface. A change to it is listed as **Breaking (stored state)**.

## Unreleased

- `coalesce`: merges free buddies on request, class by class, so freed small blocks can serve larger requests. `free` still doesn't merge. No change to the stored state. Also in `Tracked`.

## 0.0.1

- First version, as specified in `docs/spec.md`.
  - `BuddyAlloc`: a buddy allocator in one `Region`, with power-of-two classes from 16 bytes to 64 KiB and runs of whole pages above. A sized interface: `alloc`, `allocChecked`, `free`, `offset`, `region` and `stats`, plus `classOf` and `blockBytes`. Free lists are singly linked and LIFO; freed blocks are not merged.
  - The Region has at most 2^20 − 1 pages (`maxPages`), just under 64 GiB, so every block has a `Nat32` pointer.
  - `Tracked`: a debug variant that keeps the allocated blocks, catches wrong-size frees, double frees and frees of unknown pointers, and checks the invariants (`check`, `checkState`).
