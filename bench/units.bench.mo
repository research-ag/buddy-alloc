import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";
import Bench "mo:bench-helper";

import BuddyAlloc "../src";

module {
  // Instructions for 1000 allocations or frees of 8 bytes, with units of 8
  // to 64 bytes: the unit changes how much of the Region a block takes, not
  // what an operation costs. An 8-byte request is class 0 in every unit.
  //
  // Every cell runs on an allocator of its own, prepared in `init`, outside
  // the measurement. The operations change the allocator, so a cell traps
  // if it runs twice (`mops bench` runs each once; `--query` discards the
  // changes).

  let ops = 1000;
  let size = 8;

  public func init() : Bench.V1 {
    let units : [Nat] = [8, 16, 32, 64];
    let schema : Bench.Schema = {
      name = "Units";
      description = "Instructions for 1000 operations of 8 bytes, by the allocator's unit.";
      rows = [
        "alloc, block on its free list",
        "alloc, splitting free pages",
        "free",
      ];
      cols = units.map<Nat, Text>(func u = "unit " # u.toText() # " B");
    };

    func allocs(s : BuddyAlloc.State) : () -> () = func() {
      for (_ in Nat.range(0, ops)) ignore s.alloc(size);
    };

    let routines : [[() -> ()]] = Array.tabulate<[() -> ()]>(
      schema.rows.size(),
      func ri = units.map<Nat, () -> ()>(
        func unit {
          let s = BuddyAlloc.new(unit);
          switch ri {
            case 0 {
              let ps = Array.tabulate<BuddyAlloc.Ptr>(ops, func _ = s.alloc(size));
              for (p in ps.values()) s.free(p, size);
              allocs(s);
            };
            case 1 {
              let pages = Array.tabulate<BuddyAlloc.Ptr>(
                ops * s.blockBytes(size) / BuddyAlloc.pageBytes + 1,
                func _ = s.alloc(BuddyAlloc.pageBytes),
              );
              for (p in pages.values()) s.free(p, BuddyAlloc.pageBytes);
              allocs(s);
            };
            case _ {
              let ps = Array.tabulate<BuddyAlloc.Ptr>(ops, func _ = s.alloc(size));
              func() { for (p in ps.values()) s.free(p, size) };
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
        if (runs[cell] > 0) Runtime.trap("units.bench: a cell runs once, on its prepared allocator");
        runs[cell] += 1;
        routines[ri][ci]();
      },
    );
  };
};
