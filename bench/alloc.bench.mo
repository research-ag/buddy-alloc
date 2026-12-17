import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import VarArray "mo:core/VarArray";
import Bench "mo:bench-helper";

import BuddyAlloc "../src";

module {
  // Instructions for 1000 allocations or frees of one size, in the cases of
  // the spec (section 8): with the block already on its free list, when a
  // split or a grow is needed, and freeing.
  //
  // Every cell runs on an allocator of its own, prepared in `init`, outside
  // the measurement. The operations change the allocator, so a second run of
  // a cell would measure a different state: a cell traps if it runs twice
  // (`mops bench` runs each once; `--query` discards the changes).
  //
  // - 100 KiB is a run of 2 pages. Runs always take fresh pages, so all
  //   three alloc rows grow the Region for it.
  // - The split row starts with free pages only. Its first allocation
  //   splits a page down to the class; later ones mostly find the halves of
  //   earlier splits, so a 16-byte allocation needs about one split on
  //   average.
  // - A message pays for each 64 KiB page it reads or writes, once per
  //   page, so a cell's page charges are shared by its operations on the
  //   same page. `free` writes a block's first 4 bytes, and so do the
  //   splits; a 64 KiB block and each page of a run sit on pages of their
  //   own. pocket-ic doesn't charge the first read of a page in a message.

  let ops = 1000;

  public func init() : Bench.V1 {
    let sizes : [Nat] = [16, 91, 1024, 65_536, 100 * 1024];
    let schema : Bench.Schema = {
      name = "alloc and free";
      description = "Instructions for 1000 operations of one size on a prepared allocator.";
      rows = [
        "alloc, block on its free list",
        "alloc, splitting free pages",
        "alloc, growing the Region",
        "free",
      ];
      cols = ["16 B", "91 B", "1 KiB", "64 KiB", "100 KiB"];
    };

    func allocs(s : BuddyAlloc.State, size : Nat) : () -> () = func() {
      for (_ in Nat.range(0, ops)) ignore s.alloc(size);
    };

    let routines : [[() -> ()]] = Array.tabulate<[() -> ()]>(
      schema.rows.size(),
      func ri = sizes.map<Nat, () -> ()>(
        func size {
          let s = BuddyAlloc.new();
          switch ri {
            case 0 {
              // `ops` blocks of the size on its free list.
              let ps = Array.tabulate<BuddyAlloc.Ptr>(ops, func _ = s.alloc(size));
              for (p in ps.values()) s.free(p, size);
              allocs(s, size);
            };
            case 1 {
              // Enough free pages for all, and nothing else free.
              let pages = Array.tabulate<BuddyAlloc.Ptr>(
                ops * BuddyAlloc.blockBytes(size) / BuddyAlloc.pageBytes + 1,
                func _ = s.alloc(BuddyAlloc.pageBytes),
              );
              for (p in pages.values()) s.free(p, BuddyAlloc.pageBytes);
              allocs(s, size);
            };
            case 2 allocs(s, size);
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
        if (runs[cell] > 0) Runtime.trap("alloc.bench: a cell runs once, on its prepared allocator");
        runs[cell] += 1;
        routines[ri][ci]();
      },
    );
  };
};
