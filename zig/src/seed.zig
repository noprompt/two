//! Seeds (doc/two.md §7.3, §8): the run key from the seed text (BLAKE2s),
//! child keys for choice points, SipHash-2-4 coins, and the swap-or-not
//! permutation with unranking.
//!
//! Uses: value. Port of interp/src/key.ml and prp.ml; std.crypto has
//! BLAKE2s and SipHash. Status: not started.
