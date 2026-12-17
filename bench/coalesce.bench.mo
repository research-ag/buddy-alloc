import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";
import Bench "mo:bench-helper";

import BuddyAlloc "../src";

module {
  // Instructions for one `coalesce` on an allocator with n free 16-byte
  // blocks, in one message.
  //
  // - "all buddies": n blocks allocated, then all freed, so everything
  //   merges back into whole pages.
  // - "no buddies": 2n blocks allocated, every other one freed, so nothing
  //   merges, but every free block is read and written.
  //
  // Every cell runs on an allocator of its own, prepared in `init`; a cell
  // traps if it runs twice.
  public func init() : Bench.V1 {
    let fills : [Nat] = [1000, 10_000, 100_000];
    let schema : Bench.Schema = {
      name = "coalesce";
      description = "Instructions for one coalesce with n free 16-byte blocks.";
      rows = ["all buddies", "no buddies"];
      cols = fills.map<Nat, Text>(func n = n.toText() # " free");
    };
    let routines : [[() -> ()]] = Array.tabulate<[() -> ()]>(
      schema.rows.size(),
      func ri = fills.map<Nat, () -> ()>(
        func n {
          let s = BuddyAlloc.new();
          if (ri == 0) {
            let ps = Array.tabulate<BuddyAlloc.Ptr>(n, func _ = s.alloc(16));
            for (p in ps.values()) s.free(p, 16);
          } else {
            let ps = Array.tabulate<BuddyAlloc.Ptr>(2 * n, func _ = s.alloc(16));
            for (i in Nat.range(0, n)) s.free(ps[2 * i], 16);
          };
          func() = s.coalesce();
        }
      ),
    );
    let runs = VarArray.repeat<Nat>(0, schema.rows.size() * schema.cols.size());
    Bench.V1(
      schema,
      func(ri, ci) {
        let cell = ri * schema.cols.size() + ci;
        if (runs[cell] > 0) Runtime.trap("coalesce.bench: a cell runs once, on its prepared allocator");
        runs[cell] += 1;
        routines[ri][ci]();
      },
    );
  };
};
