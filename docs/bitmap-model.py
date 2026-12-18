"""Model of the bitmap buddy allocator in docs/bitmap-spec.md.

It follows the spec's layout bit for bit: the top index in the first pages
of a bitmap Region, then the group records. A reference computes the free
blocks directly from the allocated ones, so every operation can be checked
against it.

All offsets and sizes are in units unless a name says bytes.
"""

import random
import sys

G = 14  # a group is a block of class G: 2^14 units
MAX_CLASS = 31  # a Ptr is a Nat32 count of units
CLASSES = MAX_CLASS + 1
WORDS_PER_PAGE = 65536 // 8
REC_WORDS = 521  # 512 words of free bits, 8 of level 1, 1 of level 2
RECS_PER_PAGE = WORDS_PER_PAGE // REC_WORDS  # 15
AREA = [0, 512, 520]  # first word of the level-0, -1 and -2 areas in a record
M64 = (1 << 64) - 1

# The top index: words at the start of the bitmap Region.
MAX_GROUPS = 1 << (32 - G)  # 2^18
L2 = 0  # l2[c] is word L2 + c
L1 = L2 + CLASSES  # l1[64c + i] is word L1 + 64c + i
LEAF = L1 + 64 * CLASSES  # leaf[32b + c] is word LEAF + 32b + c
INDEX_WORDS = LEAF + 32 * (MAX_GROUPS // 64)  # 133,152 words
INDEX_PAGES = -(-INDEX_WORDS // WORDS_PER_PAGE)  # 17; the records follow
LEAF_IN_PAGE_0 = (WORDS_PER_PAGE - LEAF) // 32 * 64  # groups: 12,224
assert (INDEX_WORDS, INDEX_PAGES, LEAF_IN_PAGE_0) == (133_152, 17, 12_224)


def l2_word(c):
    return L2 + c


def l1_word(c, i):
    return L1 + 64 * c + i


def leaf_word(c, b):
    return LEAF + 32 * b + c


def ctz(x):
    return (x & -x).bit_length() - 1


def ceil_log2(n):
    return (n - 1).bit_length()


def levels(c):
    """The levels of class c in a record: 0 = free bits, then summaries."""
    if c < 2:
        return 3
    if c < 8:
        return 2
    return 1


def level_bits(level, c):
    return 1 << (G - c - 6 * level)


def level_start(level, c):
    """First bit of class c's field in the area of `level`."""
    top = G + 1 - 6 * level
    return (1 << top) - (1 << (top - c))


class Fail(Exception):
    pass


class Alloc:
    def __init__(self, unit_shift):
        assert 3 <= unit_shift <= 16
        self.s = unit_shift
        self.P = 16 - unit_shift  # page class
        self.page = 1 << self.P
        self.max_pages = (1 << (32 - self.P)) - 1
        self.R = 0  # Region size in units
        # The bitmap Region, in 64-bit words, WORDS_PER_PAGE per Wasm page. It
        # starts with the index's pages, grown at creation.
        self.bitmap = [0] * (INDEX_PAGES * WORDS_PER_PAGE)
        self.mask = 0  # nonEmpty
        self.free_blocks = [0] * CLASSES
        self.live_blocks = [0] * (self.P + 1)
        self.live_run_pages = 0
        self.touched = set()  # bitmap Region pages touched by the current op
        self.max_region_pages = None  # to model Region.grow failing

    # -- bitmap words -------------------------------------------------------

    def rec_word(self, g, w):
        page, slot = divmod(g, RECS_PER_PAGE)
        return (INDEX_PAGES + page) * WORDS_PER_PAGE + slot * REC_WORDS + w

    def load(self, i):
        self.touched.add(i // WORDS_PER_PAGE)
        return self.bitmap[i]

    def store(self, i, v):
        self.touched.add(i // WORDS_PER_PAGE)
        self.bitmap[i] = v

    def field(self, g, level, c, i):
        """(word index, bit) of bit i of class c's field at `level` in record g."""
        b = level_start(level, c) + i
        return self.rec_word(g, AREA[level] + (b >> 6)), b & 63

    def field_word(self, g, level, c, i):
        """The bits of class c's field at `level` that share a word with bit i,
        shifted so that bit 0 is the field's bit (i & ~63)."""
        n = level_bits(level, c)
        if n >= 64:
            w, _ = self.field(g, level, c, i & ~63)
            return self.load(w)
        w, b0 = self.field(g, level, c, 0)
        return (self.load(w) >> b0) & ((1 << n) - 1)

    # -- the top index (words at the start of the bitmap Region) --------------

    def set_top(self, c, g):
        b, j = divmod(g, 64)
        w = leaf_word(c, b)
        was = self.load(w)
        self.store(w, was | (1 << j))
        if was:
            return
        i, k = divmod(b, 64)
        w = l1_word(c, i)
        was = self.load(w)
        self.store(w, was | (1 << k))
        if was:
            return
        w = l2_word(c)
        was = self.load(w)
        self.store(w, was | (1 << i))
        if not was:
            self.mask |= 1 << c

    def clear_top(self, c, g):
        b, j = divmod(g, 64)
        w = leaf_word(c, b)
        v = self.load(w) & ~(1 << j)
        self.store(w, v)
        if v:
            return
        i, k = divmod(b, 64)
        w = l1_word(c, i)
        v = self.load(w) & ~(1 << k)
        self.store(w, v)
        if v:
            return
        w = l2_word(c)
        v = self.load(w) & ~(1 << i)
        self.store(w, v)
        if not v:
            self.mask &= ~(1 << c)

    def top_bit(self, c, g):
        b, j = divmod(g, 64)
        return (self.load(leaf_word(c, b)) >> j) & 1

    # -- free bits ----------------------------------------------------------

    def is_free(self, c, x):
        g = x >> G
        if c >= G:
            return self.top_bit(c, g)
        i = (x & ((1 << G) - 1)) >> c
        w, b = self.field(g, 0, c, i)
        return (self.load(w) >> b) & 1

    def set_free(self, c, x):
        self.free_blocks[c] += 1
        g = x >> G
        if c >= G:
            self.set_top(c, g)
            return
        i = (x & ((1 << G) - 1)) >> c
        for level in range(levels(c)):
            was = self.field_word(g, level, c, i)
            w, b = self.field(g, level, c, i)
            self.store(w, self.load(w) | (1 << b))
            if was:
                return
            i >>= 6
        self.set_top(c, g)  # the top field was empty

    def clear_free(self, c, x):
        self.free_blocks[c] -= 1
        g = x >> G
        if c >= G:
            self.clear_top(c, g)
            return
        i = (x & ((1 << G) - 1)) >> c
        for level in range(levels(c)):
            w, b = self.field(g, level, c, i)
            self.store(w, self.load(w) & ~(1 << b))
            if self.field_word(g, level, c, i):
                return
            i >>= 6
        self.clear_top(c, g)

    def find(self, c):
        """The free block of class c with the lowest offset."""
        i = ctz(self.load(l2_word(c)))
        b = 64 * i + ctz(self.load(l1_word(c, i)))
        g = 64 * b + ctz(self.load(leaf_word(c, b)))
        if c >= G:
            return g << G
        top = levels(c) - 1
        i = ctz(self.field_word(g, top, c, 0))
        for level in range(top - 1, -1, -1):
            i = 64 * i + ctz(self.field_word(g, level, c, 64 * i))
        return (g << G) + (i << c)

    # -- blocks -------------------------------------------------------------

    def free_block(self, c, x):
        """Frees block (c, x), merging it with free buddies."""
        while c < MAX_CLASS:
            b = x ^ (1 << c)
            if b + (1 << c) > self.R or not self.is_free(c, b):
                break
            self.clear_free(c, b)
            x = min(x, b)
            c += 1
        self.set_free(c, x)

    def free_range(self, x, end):
        """Frees [x, end) as the largest aligned blocks, left to right."""
        while x < end:
            c = min(ctz(x) if x else MAX_CLASS, MAX_CLASS)
            while x + (1 << c) > end:
                c -= 1
            self.free_block(c, x)
            x += 1 << c

    def grow(self, k):
        pages = self.R >> self.P
        if pages + k > self.max_pages:
            raise Fail("past maxPages")
        # The bitmap Region first: a failure of the block Region below
        # leaves its new pages, which stay zero.
        groups = (self.R + (k << self.P) + (1 << G) - 1) >> G
        need = INDEX_PAGES + (groups + RECS_PER_PAGE - 1) // RECS_PER_PAGE
        while len(self.bitmap) < need * WORDS_PER_PAGE:
            self.bitmap += [0] * WORDS_PER_PAGE
        if self.max_region_pages is not None and pages + k > self.max_region_pages:
            raise Fail("Region.grow failed")
        old = self.R
        self.R += k << self.P
        return old

    # -- interface ------------------------------------------------------------

    def request(self, size):
        """(class, pages of a run or 0) for a size in bytes."""
        assert size >= 1
        n = -(-size >> self.s) if size & ((1 << self.s) - 1) else size >> self.s
        if n <= self.page:
            return ceil_log2(n), 0
        k = -(-size // 65536)
        return self.P + ceil_log2(k), k

    def alloc(self, size):
        self.touched = set()
        c, k = self.request(size)
        m = self.mask >> c
        if not m:
            if k:
                x = self.grow(k)  # a run takes k fresh pages
                self.live_run_pages += k
                return x
            self.free_block(self.P, self.grow(1))
            m = self.mask >> c
        d = c + ctz(m)
        x = self.find(d)
        self.clear_free(d, x)
        for e in range(d - 1, c - 1, -1):
            self.set_free(e, x + (1 << e))
        if k:
            self.free_range(x + (k << self.P), x + (1 << c))
            self.live_run_pages += k
        else:
            self.live_blocks[c] += 1
        return x

    def free(self, x, size):
        self.touched = set()
        c, k = self.request(size)
        if k:
            self.free_range(x, x + (k << self.P))
            self.live_run_pages -= k
        else:
            self.free_block(c, x)
            self.live_blocks[c] -= 1

    # -- reading the whole state, for checks ------------------------------------

    def groups(self):
        return (self.R + (1 << G) - 1) >> G

    def read_field(self, g, level, c):
        """Class c's whole field at `level` in record g, as one integer."""
        n = level_bits(level, c)
        start = level_start(level, c)
        v = 0
        for k in range((n + 63) // 64):
            b = start + 64 * k
            word = self.bitmap[self.rec_word(g, AREA[level] + (b >> 6))]
            v |= (word >> (b & 63)) << (64 * k)
        return v & ((1 << n) - 1)

    def free_set(self):
        """Every (class, offset) whose free bit is set."""
        out = set()
        for g in range(self.groups()):
            base = self.rec_word(g, 0)
            for w, word in enumerate(self.bitmap[base : base + 512]):
                while word:
                    bit = ctz(word)
                    word &= word - 1
                    b = 64 * w + bit
                    c = G + 1 - ceil_log2((1 << (G + 1)) - b)
                    assert c < G, "a bit past the last class field is set"
                    out.add((c, (g << G) + ((b - level_start(0, c)) << c)))
            for c in range(G, CLASSES):
                if self.top_bit(c, g):
                    out.add((c, g << G))
        return out


# -- reference ---------------------------------------------------------------


def extent(a, x, size):
    c, k = a.request(size)
    return (x, x + (k << a.P)) if k else (x, x + (1 << c))


def canonical(a, live):
    """The free blocks that eager merging leaves: the largest aligned blocks
    covering each gap between allocated extents, left to right."""
    spans = sorted(extent(a, x, size) for x, size in live.items())
    out, at = set(), 0
    for lo, hi in spans + [(a.R, a.R)]:
        assert lo >= at, "overlap"
        x = at
        while x < lo:
            c = min(ctz(x) if x else MAX_CLASS, MAX_CLASS)
            while x + (1 << c) > lo:
                c -= 1
            out.add((c, x))
            x += 1 << c
        at = hi
    assert at == a.R
    return out


def check(a, live):
    free = a.free_set()
    assert free == canonical(a, live), "free bits differ from the reference"
    for c in range(CLASSES):
        assert a.free_blocks[c] == sum(1 for (d, _) in free if d == c)
    # Summaries in every record, and the top index.
    groups = a.groups()
    for g in range(groups):
        base = a.rec_word(g, 0)
        if not any(a.bitmap[base : base + REC_WORDS]):
            for c in range(G):  # an empty record: no summaries to check
                assert not a.top_bit(c, g), (g, c)
            continue
        for c in range(G):
            below = a.read_field(g, 0, c)
            for level in range(1, levels(c)):
                want = 0
                for i in range(level_bits(level, c)):
                    if (below >> (64 * i)) & M64:
                        want |= 1 << i
                field = a.read_field(g, level, c)
                assert field == want, (g, c, level)
                below = field
            assert a.top_bit(c, g) == (below != 0), (g, c)
        for w in (519, 520):  # the unused ends of the level-1 and -2 areas
            used = 62 if w == 519 else 6
            assert a.bitmap[a.rec_word(g, w)] >> used == 0
    # The unused end of every record page.
    for page in range(INDEX_PAGES, len(a.bitmap) // WORDS_PER_PAGE):
        end = (page + 1) * WORDS_PER_PAGE
        assert not any(a.bitmap[end - WORDS_PER_PAGE % REC_WORDS : end]), page
    # Nothing after the last group's record: no record of a group past the
    # end, and pages left by a failed grow are zero.
    assert not any(a.bitmap[a.rec_word(groups, 0) :]), "bits past the last record"
    # The top index: leaf blocks in use, nothing past them, then l1 and l2.
    nb = (groups + 63) // 64
    for b in range(nb):
        for c in range(CLASSES):
            word = a.bitmap[leaf_word(c, b)]
            assert word >> max(0, groups - 64 * b) == 0 or 64 * (b + 1) <= groups
            i, k = divmod(b, 64)
            assert ((a.bitmap[l1_word(c, i)] >> k) & 1) == (word != 0)
    end = INDEX_PAGES * WORDS_PER_PAGE
    assert not any(a.bitmap[leaf_word(0, nb) : end]), "index bits past the last group"
    for c in range(CLASSES):
        l2 = a.bitmap[l2_word(c)]
        for i in range(64):
            l1 = a.bitmap[l1_word(c, i)]
            assert ((l2 >> i) & 1) == (l1 != 0)
            assert l1 >> max(0, min(64, nb - 64 * i)) == 0, (c, i)
        assert ((a.mask >> c) & 1) == (l2 != 0)
    # No bit past the end of the Region: the reference already covers [0, R),
    # and free_set reads only whole groups, so a bit past R would show there.
    for (c, x) in free:
        assert x + (1 << c) <= a.R
    # Counters of allocated blocks.
    lb = [0] * (a.P + 1)
    rp = 0
    for x, size in live.items():
        c, k = a.request(size)
        if k:
            rp += k
        else:
            lb[c] += 1
    assert lb == a.live_blocks and rp == a.live_run_pages


def expected_alloc(a, live, size):
    """What alloc must return: the lowest free block of the smallest class
    that fits, or the start of the grown pages."""
    c, k = a.request(size)
    free = canonical(a, live)
    fits = [(d, x) for (d, x) in free if d >= c]
    if fits:
        d = min(d for d, _ in fits)
        return min(x for (e, x) in fits if e == d)
    return a.R


# -- tests -------------------------------------------------------------------


def random_size(rng):
    r = rng.random()
    if r < 0.80:
        return rng.randint(1, 300)
    if r < 0.95:
        return rng.randint(301, 65536)
    return rng.randint(65537, 600_000)


def random_test(unit_shift, ops, seed, check_every=1):
    rng = random.Random(seed)
    a = Alloc(unit_shift)
    live = {}
    for step in range(ops):
        if live and rng.random() < 0.45:
            x = rng.choice(list(live))
            a.free(x, live.pop(x))
        else:
            size = random_size(rng)
            want = expected_alloc(a, live, size)
            x = a.alloc(size)
            assert x == want, (step, size, x, want)
            assert x not in live
            live[x] = size
        if step < 300 or step % check_every == 0:
            check(a, live)
    # Free everything: the Region must end as its largest aligned blocks.
    for x in list(live):
        a.free(x, live.pop(x))
    check(a, live)
    return a


def limits_test():
    a = Alloc(4)
    a.max_region_pages = 3
    live = {}
    x = a.alloc(100_000)  # 2 pages
    live[x] = 100_000
    try:
        a.alloc(70_000)  # 2 more: past the Region's limit
        raise AssertionError("expected a failure")
    except Fail:
        pass
    check(a, live)  # a failed grow leaves everything as it was
    y = a.alloc(16)  # 1 more page fits
    live[y] = 16
    check(a, live)

    # The bitmap Region grows first. When the block Region then can't grow,
    # the bitmap Region keeps its new record page, zero, and nothing else
    # changes. The next grow uses that page.
    a = Alloc(4)
    a.max_region_pages = 0
    try:
        a.alloc(16)
        raise AssertionError("expected a failure")
    except Fail:
        pass
    assert a.R == 0 and len(a.bitmap) == (INDEX_PAGES + 1) * WORDS_PER_PAGE
    check(a, {})
    a.max_region_pages = None
    assert a.alloc(16) == 0
    assert len(a.bitmap) == (INDEX_PAGES + 1) * WORDS_PER_PAGE
    check(a, {0: 16})


def large_test():
    """More groups than index page 0 has leaf words for: with 8-byte units,
    over 12,224 groups (1.5 GiB), so the leaf continues on pages 1 and up.
    Runs of 1 to 8 MiB, mixed with small blocks, then everything freed."""
    rng = random.Random(11)
    a = Alloc(3)
    live = {}

    def size():
        return rng.randint(1, 300) if rng.random() < 0.3 else rng.randint(1 << 20, 8 << 20)

    step = 0
    while a.groups() <= LEAF_IN_PAGE_0 + 2000:
        step += 1
        if live and rng.random() < 0.3:
            x = rng.choice(list(live))
            a.free(x, live.pop(x))
        else:
            z = size()
            want = expected_alloc(a, live, z)
            x = a.alloc(z)
            assert x == want, (step, z, x, want)
            live[x] = z
        if step % 500 == 0:
            check(a, live)
    check(a, live)
    order = list(live)
    rng.shuffle(order)
    for n, x in enumerate(order):
        a.free(x, live.pop(x))
        if n % 500 == 0:
            check(a, live)
    check(a, live)
    assert a.free_set() == canonical(a, {})


def page_bound():
    """The most bitmap pages a small alloc and a small free can touch, over
    every group and class of the largest Region: index page 0, the index
    pages with the leaf words of the block's group and of the halves or
    buddies it splits off or merges with, and one record."""

    def page(g):
        return leaf_word(0, g // 64) // WORDS_PER_PAGE

    def fits(g, d):  # block (d, g << G) ends before the Region's last group
        return g + (1 << (d - G)) < MAX_GROUPS

    most_alloc = most_free = 0
    for d in range(G, CLASSES):
        n = d - G
        # alloc: block (d, g << G) split down to class 0
        for g in range(0, MAX_GROUPS, 1 << n):
            if fits(g, d):
                pages = {0, page(g)} | {page(g + (1 << j)) for j in range(n)}
                most_alloc = max(most_alloc, len(pages) + 1)
        # free: a block in group g merges up to class d, then reads the
        # buddy of class d. Groups that share a leaf word give the same
        # pages, so the first group of each 64 is enough.
        for g in range(0, MAX_GROUPS, 64):
            top = g >> n << n
            if not fits(top, d):
                continue
            pages = {0, page(g), page(top)}
            pages |= {page(((g >> j) ^ 1) << j) for j in range(n)}
            if d < MAX_CLASS and fits(top ^ (1 << n), d):
                pages.add(page(top ^ (1 << n)))
            most_free = max(most_free, len(pages) + 1)
    return most_alloc, most_free


def large_pages_test():
    """Pages touched past 12,224 groups (spec section 5). With 16-byte units,
    8 GiB freed is a class-29 block at 0. A small block cut from it splits off
    a class-28 half in group 16,384, whose leaf word is on index page 1."""
    a = Alloc(4)
    x = a.alloc(1 << 33)
    a.free(x, 1 << 33)
    x = a.alloc(16)
    assert sorted(a.touched) == [0, 1, INDEX_PAGES], sorted(a.touched)
    check(a, {x: 16})
    a.free(x, 16)
    assert sorted(a.touched) == [0, 1, INDEX_PAGES], sorted(a.touched)
    check(a, {})
    assert page_bound() == (5, 6), page_bound()


def examples_test():
    """The worked examples of the spec, section 6: 16-byte units, offsets in
    bytes. Each step lists the free blocks after it as (bytes, offset)."""
    a = Alloc(4)
    live = {}

    def free_blocks():
        return sorted(((1 << (c + 4)), x * 16) for c, x in a.free_set())

    def alloc(size, want, free):
        x = a.alloc(size)
        live[x] = size
        check(a, live)
        assert x * 16 == want, (size, x * 16)
        assert free_blocks() == sorted(free), free_blocks()
        return x

    def free(x, free):
        a.free(x, live.pop(x))
        check(a, live)
        assert free_blocks() == sorted(free), free_blocks()

    KiB = 1024
    halves = lambda lo, hi, base: [(1 << n, base + (1 << n)) for n in range(lo, hi)]
    p = alloc(91, 0, halves(7, 16, 0))  # 128 B at 128 … 32 KiB at 32768
    free(p, [(64 * KiB, 0)])
    r = alloc(150 * KiB, 64 * KiB, [(64 * KiB, 0)])
    assert a.R >> a.P == 4
    free(r, [(256 * KiB, 0)])
    r = alloc(100 * KiB, 0, [(128 * KiB, 128 * KiB)])
    q = alloc(16, 128 * KiB, halves(4, 17, 128 * KiB))
    free(r, [(128 * KiB, 0)] + halves(4, 17, 128 * KiB))
    free(q, [(256 * KiB, 0)])
    assert a.R >> a.P == 4


if __name__ == "__main__":
    examples_test()
    print("worked examples: ok")
    limits_test()
    for s in (3, 4, 5, 10, 16):
        random_test(s, 1500, seed=s, check_every=10)
        print("unit", 1 << s, "bytes: ok", flush=True)
    random_test(4, 20000, seed=99, check_every=500)
    print("long run: ok")
    large_test()
    print("leaf past index page 0: ok")
    large_pages_test()
    print("pages past index page 0: ok")
