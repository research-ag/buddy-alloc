// The allocator's state and the blocks' contents survive a canister upgrade.
// A Holder canister allocates, writes and frees blocks, is upgraded, and is
// checked; then it goes on allocating and freeing, and is checked again.
import Holder "../support/Holder";

actor {
  public func runTests() : async () {
    let h = await (with cycles = 10_000_000_000_000) Holder.Holder();
    await h.add(500);
    await h.removeEvery(3);
    await h.verify();
    let before = await h.stats();
    let count = await h.count();

    let h2 = await (system Holder.Holder)(#upgrade h)();
    assert (await h2.stats()) == before;
    assert before.unitBytes == 32;
    assert (await h2.count()) == count;
    await h2.verify();

    // Freed blocks are reused after the upgrade.
    await h2.add(200);
    await h2.removeEvery(2);
    await h2.verify();
  };
};
