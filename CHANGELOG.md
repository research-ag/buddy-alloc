# buddy-alloc changelog

The shape of `BuddyAlloc.State`, which a canister stores, is part of the interface. A change to it is listed as **Breaking (stored state)**.

## 0.1.0

- First version, after `docs/spec.md`, with the unit chosen at creation instead of fixed at 16 bytes.
  - `BuddyAlloc`: a buddy allocator in one `Region`, with a unit that is a power of two from 8 bytes to 64 KiB (`new(unitBytes)`), power-of-two classes from one unit to a 64 KiB page, and runs of whole pages above. A sized interface: `alloc`, `allocChecked`, `free`, `offset`, `region` and `stats`, plus `unitBytes`, `classes`, `maxPages`, `classOf` and `blockBytes`. Free lists are singly linked and LIFO; freed blocks are not merged.
  - The Region holds at most 2^32 units, less one page (`maxPages`), so every block has a `Nat32` pointer: just under 64 GiB with 16-byte units.
  - `Tracked`: a debug variant that keeps the allocated blocks, catches wrong-size frees, double frees and frees of unknown pointers, and checks the invariants (`check`, `checkState`).
