# buddy-alloc changelog

The shape of `BuddyAlloc.State`, which a canister stores, is part of the interface. A change to it is listed as **Breaking (stored state)**.

## Unreleased

- **Breaking:** the unit is chosen at creation, a power of two from 8 bytes to 64 KiB, instead of fixed at 16 bytes. Classes go from one unit to a 64 KiB page, so their number follows the unit, and a `Ptr` counts units.
  - `new(unitBytes)` and `Tracked.new(unitBytes)` take the unit.
  - `offset`, `classOf` and `blockBytes` take the state. `unitBytes`, `classes` and `maxPages` are functions of the state instead of constants; `minUnitBytes` and `maxUnitBytes` are new constants.
  - `Stats` has a new field `unitBytes`.
  - The Region holds at most 2^32 units, less one page (`maxPages`): just under 64 GiB with 16-byte units, as in 0.0.1.
- **Breaking (stored state):** `State` has a new field `shift`, the unit's power of two. A `State` stored by 0.0.1 can't be upgraded to it.

## 0.0.1

- First version, as specified in `docs/spec.md`.
  - `BuddyAlloc`: a buddy allocator in one `Region`, with power-of-two classes from 16 bytes to 64 KiB and runs of whole pages above. A sized interface: `alloc`, `allocChecked`, `free`, `offset`, `region` and `stats`, plus `classOf` and `blockBytes`. Free lists are singly linked and LIFO; freed blocks are not merged.
  - The Region has at most 2^20 − 1 pages (`maxPages`), just under 64 GiB, so every block has a `Nat32` pointer.
  - `Tracked`: a debug variant that keeps the allocated blocks, catches wrong-size frees, double frees and frees of unknown pointers, and checks the invariants (`check`, `checkState`).
