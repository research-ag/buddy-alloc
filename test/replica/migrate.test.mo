// An allocator of buddy-alloc 0.0.1, with freed runs on its class-12 list,
// migrates to the current version with `BuddyAlloc.upgrade` in an actor's
// migration function. The blocks keep their bytes, the invariants hold, and
// the allocator goes on working, freed runs included.
import HolderV0 "../support/HolderV0";
import HolderV1 "../support/HolderV1";

actor {
  public func runTests() : async () {
    let h = await (with cycles = 10_000_000_000_000) HolderV0.HolderV0();
    await h.add(500);
    await h.removeEvery(3);
    let pages = await h.regionPages();

    let h2 = await (system HolderV1.HolderV1)(#upgrade h)();
    await h2.verify();
    let st = await h2.stats();
    assert st.regionPages == pages;
    assert st.freeRunPages == 0;

    await h2.add(200);
    await h2.removeEvery(2);
    await h2.verify();
    assert (await h2.stats()).freeRunPages > 0;
  };
};
