// A seeded pseudo-random generator (SplitMix64) for the tests.
// `mo:core/Random` can't be used in wasi mode, which has no async.
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";

module {
  public class Rng(seed : Nat64) {
    var state = seed;

    public func nat64() : Nat64 {
      state +%= 0x9E37_79B9_7F4A_7C15;
      var z = state;
      z := (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
      z := (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
      z ^ (z >> 31);
    };

    /// A number in [from, to), to > from.
    public func natRange(from : Nat, to : Nat) : Nat = from + (nat64() % (to - from : Nat).toNat64()).toNat();

    public func nat8() : Nat8 = (nat64() >> 56).toNat8();
  };
};
