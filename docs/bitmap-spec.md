# BuddyAlloc with bitmaps: implementation spec

This document specifies a version of `BuddyAlloc` that merges freed buddies
and keeps no free lists. Free blocks are recorded in bitmaps outside the
blocks, in a Region of their own, which starts with a small index that finds
them.

It builds on [spec.md](spec.md), which specifies version 0.0.1, and on the
unit chosen at creation from the branch `initial-package-var-size` (pull
request #3). Section 9 compares the three designs.

The rules were checked against a Python model,
[bitmap-model.py](bitmap-model.py). It implements the layout below bit for
bit and compares every operation with a reference that computes the free
blocks directly from the allocated ones (`python3 docs/bitmap-model.py`).

## 1. Overview

- **One Region for the blocks**, as in 0.0.1. A second Region holds the
  index and the bitmaps.
- **Classes all the way up.** A block of class c has 2^c units, from one
  unit to 2^31 units, and is aligned to its own size. A 64 KiB page is just
  one of the classes. A request over 64 KiB is a run of whole pages, cut from
  a free block of the smallest class that holds it.
- **Merging on free.** A freed block merges with its buddy whenever the
  buddy is free, and the merged block with its own buddy, and so on. So the
  free blocks are always the largest aligned blocks that fit in the free
  space.
- **No free lists.** The allocator never reads or writes a block. A block
  holds only the caller's bytes, whether it is allocated or free.
- **Smallest class, then lowest offset.** `alloc` takes a free block of the
  smallest class that fits, and among those the one at the lowest offset.
- **Local.** In a Region of up to 12,224 groups (2.98 GiB with 16-byte
  units), an `alloc` of 64 KiB or less touches two 64 KiB pages of the
  bitmap Region: the index's first page and the record of the group it is
  cut from. A `free` touches the record of its group, and the index too
  when it changes it. Runs touch a few more. In a larger Region, an
  operation also touches the index pages with the leaf words of the groups
  it splits into or merges across: up to 5 pages for a small `alloc` and 6
  for a small `free` (section 5).
  Nothing touches a page of the block Region, and the heap holds only the
  `State` record.

## 2. Constants

| Name                    | Value                     | Meaning                                                               |
| ----------------------- | ------------------------- | --------------------------------------------------------------------- |
| unit                    | `2^s` bytes, s = 3 … 16   | Chosen at creation: 8 bytes to 64 KiB                                 |
| class c                 | c = 0 … 31                | A block of `2^c` units, starting at a multiple of `2^c` units         |
| page class P            | `16 − s`                  | A 64 KiB page: class 12 with 16-byte units. The Region grows in pages |
| group                   | class G = 14              | `2^14` units: 256 KiB with 16-byte units. One bitmap record per group |
| index                   | 17 pages                  | Pages 0–16 of the bitmap Region (section 4.3)                         |
| record                  | 521 words, 4,168 bytes    | The bitmaps of one group (section 4.2)                                |
| records per bitmap page | 15                        | 62,520 bytes of each 64 KiB page, from page 17                        |
| `Ptr`                   | `Nat32`                   | Offset in units                                                       |
| max Region size         | `2^32` units, less a page | `maxPages = 2^(16+s) − 1`, as on `initial-package-var-size`           |

- **Buddy:** the buddy of block (c, x), of class c at unit offset x, is at
  `x XOR 2^c`. Together they form block (c + 1, `x AND NOT 2^c`).
- **Request:** let `n = ceil(size / unit)`.
  - If `n ≤ 2^P`, it is a block of class `ceil(log2 n)`.
  - Otherwise it is a run of `k = ceil(size / 64 KiB)` pages. It is cut from
    a block of class `P + ceil(log2 k)`. A run of more than `2^(31−P)` pages
    has no class and always takes fresh pages.
- **Why groups of `2^14` units:** a record must not cross a page of the
  bitmap Region, or an operation could touch two. A group's bits are two per
  unit plus their summaries, a little over `2^(G+1)` bits, so a group never
  fills a page exactly. With G = 14, 15 records fit in a page and leave 4.6%
  of it unused. With G = 17, a record is just over half a page, so only one
  fits; with G = 18, none does. Smaller groups leave less unused but make
  the index larger.

## 3. Interface

```motoko
module BuddyAlloc {
  public type Ptr = Nat32;
  public type State;   // section 4
  public type Stats = {
    unitBytes : Nat;
    regionPages : Nat;     // the block Region
    bitmapPages : Nat;     // the bitmap Region: 17 index pages, then records
    freeBlocks : [Nat];    // per class 0..31, free blocks
    liveBlocks : [Nat];    // per class 0..P, blocks currently allocated
    liveRunPages : Nat;    // pages in currently allocated runs
  };

  public func new(unitBytes : Nat) : State;
  public func alloc(self : State, size : Nat) : Ptr;
  public func allocChecked(self : State, size : Nat) : ?Ptr;
  public func free(self : State, p : Ptr, size : Nat);
  public func offset(self : State, p : Ptr) : Nat64;   // p << s
  public func region(self : State) : Region;
  public func stats(self : State) : Stats;
  public func unitBytes(self : State) : Nat;
  public func maxPages(self : State) : Nat;
  public func classOf(self : State, size : Nat) : Nat;
  public func blockBytes(self : State, size : Nat) : Nat;
}
```

The functions behave as on `initial-package-var-size`, with these changes:

- **Block contents:** the allocator writes nothing into blocks. A newly
  allocated block holds what its bytes held before: the data of a block
  freed earlier, or zeros in pages the Region has just grown by. The caller
  must write before it reads.
- **`classes()`** is no longer needed: free blocks can be of any class from
  0 to 31.
- **A failed `allocChecked`** returns `null` and leaves the blocks, the
  bits and the counters unchanged, as before. The bitmap Region may keep
  pages it grew by first (section 4.4).
- **Wrong frees** stay undefined behavior: freeing with a wrong size, twice,
  or a pointer that was never allocated. They corrupt the bitmaps instead of
  a free list. The debug check of section 7 catches them in tests.

## 4. State

```motoko
public type State = {
  region : Region;           // the blocks
  bitmap : Region;           // the top index, then one record per group, 15 per page
  shift : Nat64;             // the unit is 2^shift bytes
  var nonEmpty : Nat32;      // bit c: some block of class c is free
  freeBlocks : [var Nat];    // 32 counters
  liveBlocks : [var Nat];    // P + 1 counters
  var liveRunPages : Nat;
};
```

- **Persistence:** the State is a stable type, as before. It changes the
  stored state of 0.0.1 and of `initial-package-var-size`. Section 10 gives
  a migration.
- **No end offset:** as in 0.0.1, every unit of the block Region is in a
  free block or an allocated one.

### 4.1 Free bits

Block (c, x) is free when its free bit is set. Let `g = x >> G` be its
group.

- **Classes below G:** the bit is in the record of group g.
- **Classes G and up:** the bit is in the leaf of the top index, at group g,
  where the block starts.

A block's buddy is in the same group for every class below G, so merging
below G stays in one record.

### 4.2 Group records

The record of group g is in the bitmap Region at page `17 + g / 15`, after
the index, at byte
`(g mod 15) · 4168` of that page. It has three areas of 64-bit words. Each
area holds one level of every class that has that level:

| Area | Record words | Level                | Class c's field starts at bit | Bits in the field |
| ---- | ------------ | -------------------- | ----------------------------- | ----------------- |
| A0   | 0 – 511      | 0: free bits, c < 14 | `2^15 − 2^(15−c)`             | `2^(14−c)`        |
| A1   | 512 – 519    | 1: summaries, c < 8  | `2^9 − 2^(9−c)`               | `2^(8−c)`         |
| A2   | 520          | 2: summaries, c < 2  | `2^3 − 2^(3−c)`               | `2^(2−c)`         |

- **Bits:** bit b of an area is bit `b mod 64` of its word `b / 64`, where
  bit 0 is the least significant. Words are stored little-endian with
  `Region.storeNat64`.
- **Free bit:** block (c, x) with c < G is bit `i = (x mod 2^G) >> c` of
  class c's level-0 field.
- **Summaries:** bit j of class c's level-(ℓ+1) field is set exactly when
  bits `64j … 64j + 63` of its level-ℓ field are not all zero.
- **Levels:** a class has a level above ℓ exactly when its level-ℓ field
  has more than 64 bits.
- **Top field:** the highest level of a class has at most 64 bits, in one
  word. It is not zero exactly when the group has a free block of that
  class.
- **Alignment:** fields of 64 bits or more start on a word boundary. Smaller
  fields share a word.
- **Unused bits:** bits 62–63 of A0 word 511, bits 62–63 of A1 word 7 and
  bits 6–63 of A2 are always zero.

With 16-byte units the fields are:

| Class c | Block size | Level 0 (A0)         | Level 1 (A1)       | Level 2 (A2) | Top field |
| ------- | ---------- | -------------------- | ------------------ | ------------ | --------- |
| 0       | 16 B       | words 0–255          | words 0–3          | bits 0–3     | level 2   |
| 1       | 32 B       | words 256–383        | words 4–5          | bits 4–5     | level 2   |
| 2       | 64 B       | words 384–447        | word 6             | –            | level 1   |
| 3       | 128 B      | words 448–479        | word 7, bits 0–31  | –            | level 1   |
| 4       | 256 B      | words 480–495        | word 7, bits 32–47 | –            | level 1   |
| 5       | 512 B      | words 496–503        | word 7, bits 48–55 | –            | level 1   |
| 6       | 1 KiB      | words 504–507        | word 7, bits 56–59 | –            | level 1   |
| 7       | 2 KiB      | words 508–509        | word 7, bits 60–61 | –            | level 1   |
| 8       | 4 KiB      | word 510             | –                  | –            | level 0   |
| 9       | 8 KiB      | word 511, bits 0–31  | –                  | –            | level 0   |
| 10      | 16 KiB     | word 511, bits 32–47 | –                  | –            | level 0   |
| 11      | 32 KiB     | word 511, bits 48–55 | –                  | –            | level 0   |
| 12      | 64 KiB     | word 511, bits 56–59 | –                  | –            | level 0   |
| 13      | 128 KiB    | word 511, bits 60–61 | –                  | –            | level 0   |

Word numbers are within each area: A1 word 7 is record word 519. Other units
use the same layout; only the block sizes change.

### 4.3 The top index

The top index is in pages 0–16 of the bitmap Region, in 64-bit words stored
like those of the records. It finds a group with a free block of a class,
and it holds the free bits of classes G and up. It has three parts:

| Part   | Words of the bitmap Region | Word of                                  |
| ------ | -------------------------- | ---------------------------------------- |
| `l2`   | 0 – 31                     | `l2[c]` is word `c`                      |
| `l1`   | 32 – 2,079                 | `l1[64c + i]` is word `32 + 64c + i`     |
| `leaf` | 2,080 – 133,151            | `leaf[32b + c]` is word `2080 + 32b + c` |

- **Leaf:** word `32b + c` covers groups `64b … 64b + 63`. Its bit j is
  about group `g = 64b + j`:
  - For c < G, it is set exactly when class c's top field in record g is not
    zero.
  - For c ≥ G, it is the free bit of block (c, `g << G`).
- **Level 1:** bit k of `l1[64c + i]` is set exactly when
  `leaf[32(64i + k) + c]` is not zero.
- **Level 2:** bit i of `l2[c]` is set exactly when `l1[64c + i]` is not
  zero.
- **Classes:** bit c of `nonEmpty`, a field of the `State`, is set exactly
  when `l2[c]` is not zero.
- **Size:** fixed, for the most groups a Region can have, `2^(32−G) = 2^18`:
  133,152 words, 1,065,216 bytes, which take 17 pages. `new` grows the
  bitmap Region by these 17 pages; they start as zeros, which is the right
  state.
- **Page 0** holds `l2`, `l1` and the first 191 blocks of 32 leaf words: the
  leaf words of groups 0 to 12,223. That is every group of a Region up to
  2.98 GiB with 16-byte units, 1.49 GiB with 8-byte units or 5.97 GiB with
  32-byte units. The leaf words of later groups are on pages 1 to 16. A
  block of 32 leaf words never crosses a page.

### 4.4 Growth

- **Block Region:** it grows in pages, as in 0.0.1. Its groups are
  `ceil(units / 2^G)`. The last group may be partial.
- **Bitmap Region:** it has at least `17 + ceil(groups / 15)` pages: the
  index from creation on, then the records. Grow it before the block
  Region, so that a failure leaves the block Region unchanged: a group must
  never exist without its record. Fresh pages are zero, which is the right
  state: nothing in them is free yet.
- **A failed grow** leaves the block Region, the bits and the counters as
  they were. If the bitmap Region grew and the block Region then can't, the
  bitmap Region keeps its new pages, since Regions can't shrink. They stay
  zero, and they are the pages that the next grow of the block Region
  needs. `stats().bitmapPages` counts them.
- **Past the end:** bits of units past the end of the block Region stay
  zero. `freeBlock` checks that a buddy lies inside the Region before it
  reads its bit.

## 5. Algorithms

```
alloc(size):
  (c, k) = request(size)            // class, and the pages of a run (0 if none)
  if c > 31 or nonEmpty >> c == 0:
    if k > 0: return grow(k)        // a run takes k fresh pages
    freeBlock(P, grow(1))           // a fresh page, freed like any page
  d = c + ctz(nonEmpty >> c)        // the smallest class with a free block
  x = find(d)                       // its free block at the lowest offset
  clearFree(d, x)
  for e = d − 1 down to c:          // split: the upper halves become free
    setFree(e, x + 2^e)
  if k > 0:                         // a run keeps its k pages
    freeRange(x + k · 2^P, x + 2^c) // and frees the rest of its block
  return x

free(p, size):
  (c, k) = request(size)
  if k > 0: freeRange(p, p + k · 2^P)
  else: freeBlock(c, p)

freeBlock(c, x):                    // frees block (c, x) and merges it
  while c < 31:
    b = x XOR 2^c                   // the buddy
    if b + 2^c > regionUnits or not isFree(c, b): break
    clearFree(c, b)
    x = min(x, b)
    c += 1
  setFree(c, x)

freeRange(x, end):                  // frees [x, end) as the largest aligned blocks
  while x < end:
    c = the largest class with x a multiple of 2^c and x + 2^c ≤ end
    freeBlock(c, x)
    x += 2^c

grow(k):                            // returns the first unit of the new pages
  if regionPages + k > maxPages: fail
  grow the bitmap Region to 17 + ceil(groups / 15) pages for the new size; fail if it can't
  old = Region.grow(region, k)
  if old == 0xFFFF_FFFF_FFFF_FFFF: fail
  return old · 2^P
```

"fail" means trap in `alloc` and return `null` in `allocChecked`. Update
`liveBlocks` and `liveRunPages` in `alloc` and `free`, and `freeBlocks` in
`setFree` and `clearFree`.

The bitmap operations, for block (c, x) in group `g = x >> G`:

```
isFree(c, x):
  if c ≥ G: return leaf bit (c, g)
  return bit (x mod 2^G) >> c of class c's level-0 field in record g

setFree(c, x):
  if c ≥ G: setTop(c, g); return
  i = (x mod 2^G) >> c
  for each level ℓ of class c, from 0 up to its top field:
    w = the bits of the level-ℓ field that share a word with bit i
    set bit i
    if w was not zero: return       // the levels above already show it
    i = i >> 6
  setTop(c, g)                      // the top field was zero

clearFree(c, x):
  if c ≥ G: clearTop(c, g); return
  i = (x mod 2^G) >> c
  for each level ℓ of class c, from 0 up to its top field:
    clear bit i
    if the bits of the level-ℓ field that share its word are not all zero: return
    i = i >> 6
  clearTop(c, g)                    // the top field is zero now

setTop(c, g):                       // set the leaf bit, then each level above
  set leaf bit (c, g); stop if its word was not zero
  set l1 bit (c, g / 64); stop if its word was not zero
  set l2 bit (c, g / 4096); stop if its word was not zero
  set nonEmpty bit c

clearTop(c, g): the reverse: clear each bit, and go up only while its word becomes zero

find(c):                            // class c has a free block
  i = ctz(l2[c])
  b = 64 · i + ctz(l1[64c + i])
  g = 64 · b + ctz(leaf[32b + c])
  if c ≥ G: return g << G
  j = ctz(class c's top field in record g)
  for each level of class c below its top field, down to level 0:
    j = 64 · j + ctz(word j of the class's field at that level)
  return (g << G) + (j << c)
```

`ctz` counts trailing zeros (`Nat64.bitcountTrailingZero`). Each step of
`find` takes the lowest set bit, so it returns the free block at the lowest
offset.

Notes:

- **Runs.** A run of k pages takes a block of class `P + ceil(log2 k)` and
  frees the rest of it at once, as at most `ceil(log2 k)` aligned blocks. When the
  run is freed, its pages merge back with those blocks and with their
  neighbors. A run takes fresh pages only when no block of its class or
  larger is free. Then it takes exactly k pages, which need not be aligned,
  as in 0.0.1.
- **Growth for a small request.** It happens only when no block of class c
  or larger is free, so the fresh page has no free buddy and doesn't merge.
  `find` then returns it.
- **No trimming of small requests**, as in 0.0.1: a 91-byte request uses its
  whole 128-byte block.
- **Order of `freeRange`.** Its blocks can merge with each other and with
  their neighbors in any order. The result is the same: the largest aligned
  blocks of the free space.

**Pages of the bitmap Region touched per operation**, counted by the model
on random sequences with units of 8 and 16 bytes, and on the UTXO size mix
with 16-byte units, in Regions of up to 12,224 groups:

| Operation                          | Pages | Which                                                                     |
| ---------------------------------- | ----- | ------------------------------------------------------------------------- |
| `alloc`, a block of 64 KiB or less | 2     | Index page 0, and the record of the group it is cut from                  |
| `free`, a block of 64 KiB or less  | 1–2   | The record of its group, and index page 0 when the free changes the index |
| `alloc`, a run                     | 0–2   | None when it takes fresh pages; else index page 0 and up to one record    |
| `free`, a run                      | 1–3   | Index page 0, and the records of its first and last groups when partial   |

- **When `free` changes the index:** when the group gains its first free
  block of a class, or loses its last one to a merge, and when a merge
  reaches class G. That is frequent when few blocks are free, as under
  steady churn, where the next `alloc` often takes the block again: 67–70%
  of frees. It is rare when many blocks are free: 0.1% of the frees that
  freed all 200,000 blocks of the UTXO mix.
- **Larger Regions:** past 12,224 groups, the leaf words of later groups are
  on index pages 1 to 16. An operation touches the index page with the leaf
  word of each group it reads or changes there: its block's group, and in a
  split or a merge, the groups of the halves and buddies of class G and up.
  Those lie up to 2^16 groups away, so they can be on several index pages.
  Over every group and class of the largest Region, a small `alloc` touches
  at most 5 pages and a small `free` at most 6:
  - With 16-byte units, allocating 8 GiB and freeing it leaves a class-29
    block at offset 0. `alloc(16)` then splits off a class-28 half in group
    16,384, whose leaf word is on index page 1. It touches pages 0, 1 and
    17, and so does its `free`.
  - Splitting a class-31 block at offset 0 down to class 0 touches index
    pages 0, 1, 2 and 4, and a record: 5 pages.
  - Freeing a small block in the last group of a class-31 block, when the
    rest of that block is free, merges up to class 31 across index pages 0,
    4, 6, 7 and 8, and touches its record: 6 pages.
  - On a random sequence with 8-byte units that grew to 41,504 groups, the
    model counted at most 3 pages for a small `free`, 3 for a run's `alloc`
    and 5 for a run's `free`.
- **Once per message:** a message pays for each page once, however many
  operations it runs. Index page 0 is shared by all of them.
- **Heap:** only the `State` record with `nonEmpty` and the counters. Every
  version, 0.0.1 included, keeps its state on the heap and touches it on
  every operation.
- **Block Region:** no page, beyond what the caller touches.

**Space:**

- **Bitmap Region:** the index's 17 pages (1.06 MiB), then 64 KiB per 15
  groups. The records are 1.67% of the block Region with 16-byte units,
  3.33% with 8-byte units and 0.83% with 32-byte units. For the UTXO set
  they are 20.2 MB.
- **A second Region:** Motoko gives every Region physical memory in 8 MiB
  steps. The first step holds the index and 111 pages of records, for 1,665
  groups: 416 MiB of blocks with 16-byte units.
- **Heap:** nothing beyond the `State` record.
- **Blocks:** no per-block overhead, as in 0.0.1.

**Instructions:** not measured yet. `find` reads `nonEmpty`, 3 words of the
index and up to 3 words of a record. Each level of `setFree`, `clearFree`
and the merge loop reads and writes one word. Every word of the index and
the records is a `Region.loadNat64` or `Region.storeNat64`, which costs more
instructions than a heap access.

## 6. Worked examples

With 16-byte units: P = 12, and a group is 4 pages (256 KiB). They run in
sequence, starting from an empty allocator; offsets are in bytes. All of
them use record 0, in page 17 of the bitmap Region, and the index in page 0.

1. `alloc(91)`:
   - Class 3 (128 B).
   - Nothing is free, so the Region grows to 1 page. The page is freed as the
     64 KiB block at 0; its buddy at 65536 is past the end.
   - `find(12)` returns it. Splitting frees 32 KiB at 32768, 16 KiB at 16384,
     8 KiB at 8192, 4 KiB at 4096, 2 KiB at 2048, 1 KiB at 1024, 512 B at
     512, 256 B at 256 and 128 B at 128.
   - Returns offset 0.
2. `free(0, 91)`:
   - The 128-byte block at 0 merges with its free buddy at 128, the 256-byte
     block at 0 with its buddy at 256, and so on up to 64 KiB at 0.
   - That block's buddy is past the end, so it stops. The Region is one free
     page again.
3. `alloc(150 KiB)`:
   - A run of 3 pages, cut from a block of class 14 (256 KiB).
   - No block of class 14 or more is free, so the Region grows by 3 pages,
     to 4.
   - Returns offset 65536. The free page at 0 stays free.
4. `free(65536, 150 KiB)`:
   - The run is freed as 64 KiB at 65536 and 128 KiB at 131072.
   - The first merges with the free page at 0 into 128 KiB at 0. The second
     then merges with that into 256 KiB at 0.
   - That is a whole group, class 14, so its free bit is now in the leaf,
     and record 0 is all zeros.
5. `alloc(100 KiB)`:
   - A run of 2 pages: class 13 (128 KiB).
   - The smallest class with a free block is 14. It takes 256 KiB at 0 and
     frees its upper half, 128 KiB at 131072.
   - The 2 pages fill the 128 KiB block, so nothing is left to free.
   - Returns offset 0.
6. `alloc(16)`:
   - Class 0. The smallest class with a free block is 13: 128 KiB at 131072.
   - Splitting frees 64 KiB at 196608, 32 KiB at 163840, and so on down to
     16 B at 131088.
   - Returns offset 131072.
7. `free(0, 100 KiB)`: frees 128 KiB at 0. Its buddy at 131072 is split, so
   it doesn't merge.
8. `free(131072, 16)`:
   - It merges 14 times: with 16 B at 131088, then 32 B at 131104, and so on
     up to 64 KiB at 196608, then with 128 KiB at 0.
   - That gives 256 KiB at 0, a whole free group, as after step 4.

## 7. Invariants and debug check

After every operation:

1. Every set free bit names a block inside the Region: (c, x) with x a
   multiple of `2^c` and `x + 2^c ≤ regionUnits`.
2. Free blocks and allocated blocks never overlap, and together they cover
   the Region exactly. An allocated block's extent is its class block, or k
   whole pages for a run.
3. No free block has a free buddy inside the Region. Together with 2, this
   means the free blocks are the largest aligned blocks that cover each gap
   between allocated blocks, taken from left to right.
4. Every summary is exact:
   - In every record, as in section 4.2.
   - In the leaf, for every class below G and every group.
   - In `l1`, `l2` and `nonEmpty`.
5. Bits past the end of the Region, the unused bits of records, the unused
   end of every page of records and the index words past the last group are
   zero.
6. The Region has at most `maxPages` pages, and the bitmap Region has the
   index's 17 pages and a record for every group. Pages past those, left by
   a failed grow, are zero.
7. The `stats()` counters match the free bits and the allocated blocks.

The debug variant (`Tracked`) keeps the allocated blocks, as before, and
checks all of these. Invariant 3 gives the reference that the model checks
against: from the allocated blocks alone, it says which free bits must be
set.

A check reads every record, 521 words per group, so call it periodically in
long tests.

## 8. Tests and benchmarks

- **Worked examples:** section 6 as unit tests.
- **Randomized test:**
  - Long random sequences of `alloc` and `free`, at units of 8, 16 and 32
    bytes and 64 KiB.
  - Mostly small sizes, with some between 1 KiB and 64 KiB and some runs.
  - After each operation, or periodically in long runs, check the
    invariants. Check also that `alloc` returned the free block at the
    lowest offset of the smallest class that fits.
  - Write distinct bytes into every allocation, and check them before
    freeing it.
- **Merging:** freeing everything leaves the Region as its largest aligned
  blocks. A run freed next to free pages merges with them.
- **Churn:** fill the allocator, then run equal numbers of allocations and
  frees. The Region's size should level off. Also run a churn that moves
  from one size to another, which 0.0.1 can't serve from its free lists.
- **Limits:** `allocChecked` when the block Region can't grow, when the
  bitmap Region can't grow, and past `maxPages`. A failed grow changes
  nothing but the size of the bitmap Region, and only when the block
  Region is the one that can't grow.
- **A large Region:** more than 12,224 groups, so that the leaf words on
  index pages 1 to 16 are used, with merges up to classes far above G. With
  8-byte units that is 1.5 GiB of blocks.
- **Pages in a large Region:** the 8 GiB example of section 5 touches pages
  0, 1 and 17. Computed from the positions of the leaf words over every
  group and class, a small `alloc` touches at most 5 pages and a small
  `free` at most 6.
- **Upgrade:** the state, the bitmaps and the block contents survive a
  canister upgrade.
- **Benchmarks:**
  - Instructions per `alloc` and `free`, as for 0.0.1.
  - `free` that merges 0, 1, 6 and 13 times.
  - Runs from a free block and from fresh pages.
  - The UTXO size mix.

## 9. Compared with 0.0.1 and the earlier merging plan

0.0.1 never merges. [spec.md](spec.md) section 9 planned merging with a
bitmap of one bit per buddy pair and doubly linked free lists. Pages are 64
KiB Wasm pages, of stable memory or of the heap; k is the number of merges.
The counts leave out each version's `State` on the heap, which every
operation touches. This spec's counts are for Regions of up to 12,224
groups. A larger Region adds up to 3 pages to a small `alloc` and up to 4 to
a small `free` (section 5).

|                                | 0.0.1            | Pair bits and lists       | This spec                                    |
| ------------------------------ | ---------------- | ------------------------- | -------------------------------------------- |
| Merging                        | no               | on `free`                 | on `free`                                    |
| Pages for `free`               | 1                | up to 2k + 3              | 1, or 2 when it changes the index            |
| Pages for `alloc`              | 1, the block's   | 3, plus 1 per split       | 2: index page 0 and a record                 |
| Pages to free a run of k pages | k                | at least k                | at most 3                                    |
| Runs reuse freed pages         | no               | no                        | yes                                          |
| Extra space, 16-byte units     | none             | 0.78% and a second Region | 1.67%, a second Region with a 1.06 MiB index |
| Data in free blocks            | a 4-byte link    | two 4-byte links          | none                                         |
| Order                          | last freed first | last freed first          | smallest class, lowest offset                |

- **The pair bits can't find free blocks.** A pair bit only says whether
  exactly one of two buddies is free. The lists find the blocks, and
  unlinking a buddy writes to its neighbors in the list, which can be
  anywhere in the Region. That is where the plan's page count comes from.
- **This spec finds free blocks through the bitmaps**, so it needs a free
  bit per block, two bits per unit, and summaries above them. That costs
  twice the space of the pair bits.
- **`alloc` and the caller's write:** in 0.0.1, `alloc` touches the
  block's page, which the caller writes right after anyway. Here `alloc`
  touches index page 0 and a record, so an allocation and its first write
  touch three pages. Index page 0 is shared by every operation of a
  message.
- **`free`:** in 0.0.1 it writes the block's page. Here it writes a record
  instead, plus index page 0 when the free changes the index: in about two
  thirds of frees under steady churn.
- **Regions past 12,224 groups** touch more pages: the leaf words of the
  groups that an operation splits into or merges across can be on index
  pages 1 to 16 (section 5).

This spec is therefore not better on every count: it uses more space, an
allocation and its first write touch two more pages, a `free` often touches
one more, and its instructions are not measured yet. It doesn't replace
[spec.md](spec.md). It replaces the merging plan in its section 9.

## 10. Not in this spec

- **Migration from 0.0.1 and `initial-package-var-size`:**
  1. Create the bitmap Region with the index's 17 pages and a record for
     every group of the Region.
  2. Walk every free list and call `freeBlock(c, p)` for each block on it.
     Pages of freed runs are on the page-class list and are freed the same
     way.
  3. Copy `liveBlocks` and `liveRunPages` from the old state. The free
     lists can't give them, and `free` of a block allocated before the
     migration needs them.
  4. Drop the old heads.

  Each block touches one record, and blocks merge as they are added.
  `setFree` counts the free blocks into `freeBlocks`.

- **A cheap double-free check.** Before freeing (c, x), `free` could trap if
  the block's own bit or that of any block containing it is set. For
  classes below G these bits are in the same record, so the check touches
  no other page.
- **Trimming small requests.** For example, a 91-byte request would take a
  64-byte block and a 32-byte block, and free the remaining 32 bytes of the
  128-byte block. 0.0.1 rejected trimming because the pieces of a freed
  block never came back together. With merging they do, but `free` would
  then free several blocks.
- **Runs that extend the free end of the Region.** A run that finds no free
  block could use free pages at the end of the Region and grow only by the
  rest.
- **A Region of exactly `2^32` units.** Nothing needs the `NIL` pointer any
  more, so the last page could be used. This spec keeps the limit of
  `initial-package-var-size`.
- **Shrinking the Region.** Regions can't shrink.
