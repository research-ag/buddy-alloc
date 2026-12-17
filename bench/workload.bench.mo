import Array "mo:core/Array";
import Nat64 "mo:core/Nat64";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";
import Bench "mo:bench-helper";

import BuddyAlloc "../src";

module {
  // A skewed mix, mostly small blocks and a few larger ones: 16, 91, 57, 123
  // and 187 bytes, 2100 : 90 : 5 : 2 : 1 times as often. This bench measures
  // 1000 operations of that mix on allocators that already hold 1000, 10_000 or
  // 100_000 such blocks and have churned, so the free lists hold blocks of
  // every size. Allocation and freeing are constant time: the computation
  // doesn't depend on how full the allocator is. The page charges depend on
  // how many pages the reused blocks lie on.
  //
  // Every cell runs on an allocator of its own, prepared in `init`, outside
  // the measurement. The alloc and free rows change the allocator, so a
  // cell traps if it runs twice (`mops bench` runs each once; `--query`
  // discards the changes). The alloc-then-free row leaves the allocator as
  // it found it.

  let ops = 1000;

  // A deterministic stream of sizes from the mix.
  class Sizes(seed : Nat64) {
    var x = seed;
    public func next() : Nat {
      x := x *% 6_364_136_223_846_793_005 +% 1_442_695_040_888_963_407;
      let r = (x >> 33) % 2198;
      if (r < 2100) 16 else if (r < 2190) 91 else if (r < 2195) 57 else if (r < 2197) 123 else 187;
    };
  };

  public func init() : Bench.V1 {
    let fills : [Nat] = [1000, 10_000, 100_000];
    let schema : Bench.Schema = {
      name = "Skewed size mix";
      description = "Instructions for 1000 operations on an allocator that holds n blocks of the skewed size mix.";
      rows = ["alloc", "free", "alloc, then free"];
      cols = fills.map<Nat, Text>(func n = n.toText() # " blocks");
    };

    // An allocator holding `fill` blocks, after churn: twice `fill` blocks
    // allocated, every other one freed. Returns it with the sizes of the
    // live blocks and the live blocks themselves.
    func prepared(fill : Nat, seed : Nat64) : (BuddyAlloc.State, [(BuddyAlloc.Ptr, Nat)]) {
      let s = BuddyAlloc.new();
      let sizes = Sizes(seed);
      let all = Array.tabulate<(BuddyAlloc.Ptr, Nat)>(
        2 * fill,
        func _ {
          let size = sizes.next();
          (s.alloc(size), size);
        },
      );
      for (i in Nat.range(0, fill)) {
        let (p, size) = all[2 * i];
        s.free(p, size);
      };
      (s, Array.tabulate<(BuddyAlloc.Ptr, Nat)>(fill, func i = all[2 * i + 1]));
    };

    let routines : [[() -> ()]] = Array.tabulate<[() -> ()]>(
      schema.rows.size(),
      func ri = fills.map<Nat, () -> ()>(
        func fill {
          let (s, live) = prepared(fill, (7 * ri + fill).toNat64());
          let sizes = Array.tabulate<Nat>(ops, func i = live[i].1);
          switch ri {
            case 0 func() { for (size in sizes.values()) ignore s.alloc(size) };
            case 1 func() {
              // The first `ops` live blocks: allocated in random order of
              // size, so these are spread over the Region.
              for (i in Nat.range(0, ops)) {
                let (p, size) = live[i];
                s.free(p, size);
              };
            };
            case _ func() {
              for (size in sizes.values()) s.free(s.alloc(size), size);
            };
          };
        }
      ),
    );

    let runs = VarArray.repeat<Nat>(0, schema.rows.size() * schema.cols.size());
    Bench.V1(
      schema,
      func(ri, ci) {
        let cell = ri * schema.cols.size() + ci;
        if (ri < 2 and runs[cell] > 0) Runtime.trap("workload.bench: a cell runs once, on its prepared allocator");
        runs[cell] += 1;
        routines[ri][ci]();
      },
    );
  };
};
