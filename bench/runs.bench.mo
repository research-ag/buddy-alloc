import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";
import Bench "mo:bench-helper";

import BuddyAlloc "../src";

module {
  // Instructions for 100 operations in one message on runs of 2 and of 16
  // pages, on an allocator that holds 100 such runs:
  // - freeing them: one 4-byte store on each run's first page;
  // - allocating runs of the same size again, after all were freed: each
  //   reuses a freed run;
  // - allocating 64 KiB blocks (class 12) when the class lists are empty and
  //   only freed runs are left: each takes the first page of a freed run and
  //   puts the rest back as a smaller run, which writes the rest's first page.
  //
  // Every cell runs on an allocator of its own, prepared in `init`; a cell
  // traps if it runs twice.
  let ops = 100;

  public func init() : Bench.V1 {
    let pages : [Nat] = [2, 16];
    let schema : Bench.Schema = {
      name = "runs";
      description = "Instructions for 100 operations on runs of k pages.";
      rows = ["free a run", "alloc a run, reusing a freed one", "alloc 64 KiB from freed runs"];
      cols = pages.map<Nat, Text>(func k = k.toText() # " pages");
    };
    let routines : [[() -> ()]] = Array.tabulate<[() -> ()]>(
      schema.rows.size(),
      func ri = pages.map<Nat, () -> ()>(
        func k {
          let s = BuddyAlloc.new();
          let size = k * BuddyAlloc.pageBytes;
          let ps = Array.tabulate<BuddyAlloc.Ptr>(ops, func _ = s.alloc(size));
          if (ri == 0) return func() { for (p in ps.values()) s.free(p, size) };
          for (p in ps.values()) s.free(p, size);
          if (ri == 1) func() { for (_ in ps.values()) ignore s.alloc(size) } else func() {
            for (_ in ps.values()) ignore s.alloc(BuddyAlloc.pageBytes);
          };
        }
      ),
    );
    let runs = VarArray.repeat<Nat>(0, schema.rows.size() * schema.cols.size());
    Bench.V1(
      schema,
      func(ri, ci) {
        let cell = ri * schema.cols.size() + ci;
        if (runs[cell] > 0) Runtime.trap("runs.bench: a cell runs once, on its prepared allocator");
        runs[cell] += 1;
        routines[ri][ci]();
      },
    );
  };
};
