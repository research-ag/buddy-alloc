// @testmode wasi
// Long random sequences of alloc and free, through the debug variant, which
// checks every allocation against the allocated blocks and every free
// against its size. The invariants are checked every 500 operations.
//
// Every allocation is filled with bytes of its own, which are checked
// before it is freed: an overlap that slipped past the checks would show up
// as changed bytes.
//
// Scenarios, each with a unit and a seed of its own, grow, churn and drain
// the allocator, then free everything:
// - mixed: mostly small (16 and 91 bytes, as in the UTXO set, and 1–400
//   bytes), some from 1 KiB to 64 KiB, and a few runs over 64 KiB;
// - small: 1–64 bytes, so blocks are split deep and the small classes churn;
// - boundaries: one byte below, at and above every class size of the unit
//   and every multiple of 64 KiB up to 3 pages.
import Array "mo:core/Array";
import Debug "mo:core/Debug";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Region "mo:core/Region";

import BuddyAlloc "../src";
import Tracked "../src/Tracked";
import Rng "support/Rng";

type Block = { p : BuddyAlloc.Ptr; size : Nat; first : Nat8 };

// The bytes of a block: first, first + 1, … (mod 256).
func bytes(b : Block) : Blob = Array.tabulate<Nat8>(b.size, func i = b.first +% (i % 256).toNat8()).toBlob();

func scenario(name : Text, unit : Nat, seed : Nat64, opsPerPhase : Nat, randomSize : Rng.Rng -> Nat) {
  let rng = Rng.Rng(seed);
  let heap = Tracked.new(unit);
  let s = heap.state;
  let blocks = List.empty<Block>();

  func alloc() {
    let size = randomSize(rng);
    let b = { p = heap.alloc(size); size; first = rng.nat8() };
    s.region.storeBlob(s.offset(b.p), bytes(b));
    blocks.add(b);
  };

  // Frees a random block: swaps it with the last and removes that.
  func free() {
    let j = rng.natRange(0, blocks.size());
    let b = blocks.at(j);
    blocks.put(j, blocks.at(blocks.size() - 1 : Nat));
    ignore blocks.removeLast();
    assert s.region.loadBlob(s.offset(b.p), b.size) == bytes(b);
    heap.free(b.p, b.size);
  };

  func run(ops : Nat, allocPercent : Nat) {
    for (i in Nat.range(0, ops)) {
      if (blocks.size() == 0 or rng.natRange(0, 100) < allocPercent) alloc() else free();
      if (i % 500 == 0) heap.check();
    };
    heap.check();
  };

  func report(phase : Text) {
    let live = blocks.foldLeft<Nat, Block>(0, func(sum, b) = sum + b.size);
    Debug.print(
      name # " (unit " # unit.toText() # "), " # phase # ": " # blocks.size().toText() # " blocks, " # live.toText() # " bytes live, Region " #
      s.stats().regionPages.toText() # " pages"
    );
  };

  run(opsPerPhase, 70);
  report("grow");
  run(5 * opsPerPhase, 50);
  report("churn");
  run(opsPerPhase / 2, 30);
  report("drain");

  // Free the rest: then nothing is allocated, and the whole Region is free.
  let sizes = blocks.map<Block, Nat>(func b = b.size);
  while (blocks.size() > 0) free();
  heap.check();
  let st = s.stats();
  assert st.liveBlocks == Array.repeat<Nat>(0, s.classes());
  assert st.liveRunPages == 0;

  // Freed blocks are reused: allocating the same sizes again doesn't grow
  // the Region. Each class has as many free blocks as it gets requests.
  // Runs are left out: they always take fresh pages. (Requests of a larger
  // class than was freed could grow it: freed blocks are never merged.)
  for (size in sizes.values()) {
    if (size <= BuddyAlloc.pageBytes) ignore heap.alloc(size);
  };
  heap.check();
  assert s.stats().regionPages == st.regionPages;
};

func mixed(rng : Rng.Rng) : Nat {
  let r = rng.natRange(0, 1000);
  if (r < 400) 16 else if (r < 550) 91 else if (r < 830) rng.natRange(1, 401) else if (r < 980) rng.natRange(1024, 65_537) else rng.natRange(65_537, 300_000);
};

// The sizes one byte below, at and above every class size of a unit and
// every multiple of 64 KiB up to 3 pages.
func boundaries(unit : Nat) : [Nat] {
  let sizes = List.empty<Nat>();
  var size = unit;
  while (size <= BuddyAlloc.pageBytes) {
    sizes.add(size - 1 : Nat);
    sizes.add(size);
    sizes.add(size + 1);
    size *= 2;
  };
  for (k in Nat.range(2, 4)) {
    let size = k * BuddyAlloc.pageBytes;
    sizes.add(size - 1 : Nat);
    sizes.add(size);
    sizes.add(size + 1);
  };
  sizes.toArray();
};

func atBoundaries(unit : Nat) : Rng.Rng -> Nat {
  let sizes = boundaries(unit);
  func rng = sizes[rng.natRange(0, sizes.size())];
};

scenario("mixed", 16, 0x6275_6464_795f_7465, 4000, mixed);
scenario("mixed", 4096, 0x6d69_7865_645f_3132, 500, mixed);
scenario("small", 8, 0x736d_616c_6c5f_7465, 6000, func rng = rng.natRange(1, 65));
scenario("boundaries", 16, 0x626f_756e_6461_7279, 1000, atBoundaries(16));
scenario("boundaries", 8, 0x626f_756e_645f_3038, 600, atBoundaries(8));
scenario("boundaries", 32, 0x626f_756e_645f_3332, 600, atBoundaries(32));
