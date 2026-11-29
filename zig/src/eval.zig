//! Running programs (doc/two.md §3, §4, §5.6, §6, §7): get (build), set
//! (match), fair answer streams, effect words, and the job scheduler.
//!
//! Uses: value, seed, syntax, load. Port of build.ml, matcher.ml,
//! stream.ml and eval.ml. Search state belongs to the evaluator and is
//! freed branch by branch; one matching step works in an arena that is
//! reset when it ends (doc/two.md §12.2). Status: not started.
