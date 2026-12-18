#!/usr/bin/env python3
"""Regenerate doc/patterns.md by running every example in examples/patterns.two.

    python3 doc/make_patterns.py           # rewrite doc/patterns.md
    python3 doc/make_patterns.py --check   # fail if doc/patterns.md is stale

Select the runtime with --two PATH or TWO. The default is the OCaml binary.
"""
import argparse
import os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_TWO = os.path.join(ROOT, "interp/_build/default/bin/main.exe")
SRC = os.path.join(ROOT, "examples/patterns.two")
OUT = os.path.join(ROOT, "doc/patterns.md")

SECTIONS = [
    ("Comments `/// p`", "A comment control passes the current object through. two parses its operand and leaves the names and variables in it untouched.",
     ["comment"]),
    ("Numbers and symbols", "A constant builds itself and matches only itself.",
     ["num-get", "num-set", "num-set-fail", "sym-get", "sym-set", "sym-set-fail"]),
    ("Variables `?'x`", "`set` binds a variable the first time and compares every time after that. `get` needs it bound.",
     ["var-get", "var-get-fail", "var-set", "var-set-twice"]),
    ("Lists `[…]`", "A list pattern has a fixed length; `[]` is the empty list.",
     ["list-get", "list-set", "list-set-fail", "nil-get", "nil-set"]),
    ("Joining lists `.`", "`get` joins lists end to end. `set` finds every way of cutting the list into pieces. On lists, `\\.` is the same as `.`.",
     ["cat-get", "cat-set", "head-tail", "find", "disj-list"]),
    ("Strings `\"…\"` and `char(…)`", "A string is its own kind of object, never equal to a list. `.` joins strings and splits them, like lists. `char(p)` is the one-character string with code point p, so it connects strings and numbers.",
     ["str-get", "str-set", "str-not-list", "char-get", "char-set", "char-split"]),
    ("Addition `+`", "`+` adds numbers. It is `.` restricted to numbers: on numbers `.` is addition too, while `+` fails on anything that isn't a number. `set` finds every way of writing the number as a sum, which also gives subtraction and comparison.",
     ["add-get", "add-set", "dot-numbers", "plus-lists", "dec", "dec-zero", "le", "not-le"]),
    ("Multiplication `*`", "`*` multiplies, and binds tighter than `+`. Matching against it finds every factorization, so it also divides: `5 * ?'q + ?'d` with d ≤ 4 is division with remainder, solved directly rather than by trying every split.",
     ["mul-get", "mul-set", "mul-prime", "precedence", "divmod", "zero-product"]),
    ("Widths `^uN`", "A width after a pattern checks that the number fits in N bits, both when building and when matching.",
     ["width-get", "width-get-fail", "width-set", "width-set-fail"]),
    ("Types `^uN`", "On its own, `^uN` is the set of all N-bit numbers.",
     ["type-get", "type-set"]),
    ("Sets `{…}`", "Sets have no order and no duplicates. `{?'x ?'y}` does not require x and y to differ.",
     ["set-get", "set-set", "set-same", "empty-set"]),
    ("Union `.` on sets", "`get` takes the union. `set` finds every way of covering the set with the parts, which may overlap.",
     ["union-get", "union-set", "member"]),
    ("Disjoint union `\\.` on sets", "`get` takes the union only if the parts don't overlap. `set` finds every way of dividing the set into parts that don't overlap. Picking one element is `{?'x} \\. ?'rest`; with `.` instead, each element comes out twice.",
     ["disj-get", "disj-get-fail", "disj-set", "pick", "pick-union", "neq", "neq-fail", "not-in", "not-in-fail"]),
    ("Entries `(k v)`", "An entry binds a key to a value. In a pattern, `( )` with one item groups and with two is an entry. No set may hold two entries with the same key, so a set of entries works as a map.",
     ["entry-get", "entry-set", "map-get", "map-get-fail", "map-set", "map-each"]),
    ("Vectors `<…>`", "A vector has a fixed size and is never equal to a list. It behaves like numbers, one component at a time: `+` and `.` add vectors of one size elementwise, `*` scales a vector by numbers, and matching splits or divides each component, so a vector of n components has the product of their answers. A matrix is a vector of vectors.",
     ["vec-get", "vec-add", "vec-scale", "vec-sizes", "vec-parts", "vec-not-list", "vec-split", "vec-divide", "vec-factor", "vec-matrix", "vec-points"]),
    ("Floats", "Floats are their own kind of number, with a width: `^f16`, `^f32`, `^f64` (the default), `^f8` (E4M3) and `^f8e5m2`. A float is a value, and a width is a check, as for integers: `0.1^f32` is the float32 nearest to 0.1. `+` and `*` round as IEEE 754 says, in the width in force, left to right. Equality is by bits, so `nan` is `nan` and `-0.0` is not `0.0`, and the order is totalOrder. Matching shows the rounding: every value that rounds to the target is an answer. A width is a set of floats, so `\\.` takes one out of it and leaves the rest.",
     ["flt-get", "flt-sum", "flt-width", "flt-sum32", "flt-absorb", "flt-mixed", "flt-nan", "flt-zeros", "flt-check", "flt-check-ok", "flt-order", "flt-minus", "flt-divide", "flt-linear", "flt-saturate", "flt-type", "flt-pick", "flt-vec"]),
    ("Bytes `x\"…\"` and `b\"…\"`", "Bytes are their own kind: a sequence of bytes, never equal to a string or a list. `x\"…\"` is written in hex, two digits a byte, and `b\"…\"` in ASCII with escapes; bytes print in hex. `.` joins and splits them as it does strings, `byte(p)` is one byte whose value is the number p, and `std/bytes^byte` is the set of all 256 one-byte values.",
     ["by-hex", "by-ascii", "by-cat", "by-prefix", "by-byte", "by-set", "by-not-text"]),
    ("Binary encodings `u32le(…)`, `utf8(…)`, …", "A value encoded as bytes, both ways: `get` encodes and `set` decodes. Integers are `u8`, `i8`, and `u16`, `u32`, `u64`, `i16`, `i32`, `i64` with `le` or `be` for the byte order; floats are `f32le`, `f32be`, `f64le`, `f64be`; text is `utf8`, `latin1`, `utf16le`, `utf16be`. A value that does not fit, or bytes that do not decode, fail. So one pattern both parses a binary format and writes it, and arithmetic patterns take bit fields apart.",
     ["pk-get", "pk-set", "pk-range", "pk-record", "pk-nibbles", "pk-utf8", "pk-utf8-set", "pk-utf8-bad", "pk-float"]),
    ("Sizes `sized(n p)`", "`sized(n p)` is `p` with exactly `n` elements: bytes, characters or list items. With `n` known it takes exactly that many, which is how length-prefixed data is read; with `n` unknown it binds the length.",
     ["sz-prefix", "sz-count", "sz-check"]),
    ("Custom variables `@kind'name`", "Writing and reading run the kind's `new`, `set` and `get` rules, left to right. `@mut` is built in; `@fifo` is declared at the top of `examples/patterns.two`.",
     ["mut", "fifo", "read-unset"]),
    ("Maximum `max(…)`", "`max(…)` is the largest of its numbers (written with no space before the parenthesis). Matching against it gives every number up to a limit, because max(x, n) = n exactly when x ≤ n; `max(?'x + 1  n)` gives the numbers below n.",
     ["max-get", "max-get-fail", "max-set", "upto", "below", "le-max", "le-max-fail"]),
    ("Minimum `min(…)` and the default width", "`min(…)` is the smallest of its numbers. Matching against it gives every number from a limit up to the top of the operand's width, so it is finite only because every number has a width. A number with no width written is checked against 64 bits.",
     ["min-get", "min-set", "from", "from-default", "default-max", "default-over", "wider"]),
    ("Signed numbers `^iN`", "Numbers may be negative, and `^iN` is the signed type of N bits, from −2^(N−1) to 2^(N−1) − 1. `get` builds negative numbers freely. A number that matching has to discover ranges over its width, which is unsigned 64 bits unless a signed width is written, so `?'x + 1` never matches a negative number but `?'x^i8 + 1` does. The width keeps the search finite: over all integers, a + b = −3 would have infinitely many answers.",
     ["neg-get", "neg-width", "neg-width-fail", "neg-type", "neg-dec", "neg-unsigned", "neg-split", "negate", "neg-half"]),
    ("Sets of strings and lists `^(…)` and `many(…)`", "`^(p)` is the set of every string or list `p` describes, and `many(q n m)` is from n to m copies of `q` joined with `.`, like `q{n,m}` in regular expressions; the counts default to 0 and the top of `u64`, so `many(q)` is any number of copies and `many(q 3 3)` exactly three. Such a set may be infinite, but every test on it is finite: membership (`in(…)`, or picking a known element with `\\.`) is decided directly, while listing its members stops the program with an error. A finite one with few members is listed, like a small range. Bound variables may appear inside, and two descriptions are equal when they are written the same way (deciding equality in general is open).",
     ["lang-get", "lang-range", "lang-mem", "lang-exact", "lang-mem-fail", "lang-finite", "lang-pick", "lang-list", "lang-bytes", "lang-bytes-not", "lang-string", "lang-bound", "lang-equal"]),
    ("Character sets: `std/ascii`, `std/unicode`", "The character sets are sets declared by built-in modules, so a file says `req std/ascii` and writes `std/ascii^digit`. `std/ascii` has `^char`, `^digit`, `^lower`, `^upper`, `^alpha`, `^alnum`, `^xdigit`, `^space`, `^blank`, `^punct`, `^graph`, `^print` and `^control`; `std/latin1` has `^char`; `std/unicode` has `^char`, `^assigned`, `^letter`, `^upper`, `^lower`, `^digit`, `^number`, `^punct`, `^symbol`, `^mark`, `^space`, `^control`, `^id-start` and `^id-continue`, from the Unicode Character Database. Their elements are one-character strings, so `in(…)` tests or picks a character, `.` takes unions, and inside `^(…)` they describe strings. A set equal to a built-in one prints by its name.",
     ["cs-digit", "cs-mem", "cs-mem-fail", "cs-ascii-fail", "cs-unicode", "cs-u-upper", "cs-u-digit", "cs-a-digit", "cs-union", "cs-control", "cs-listed", "cs-word", "cs-minus"]),
    ("Declared sets `^name`", "A file declares a set with `^name pattern`: the set of every object the pattern builds, with no variables. Here `^color in({:red :green :blue})`, `^point {(\"x\" in(^u8)) (\"y\" in(^u8))}` and the recursive `^tree [] . many([in(^u8 . ^tree)])` are declared at the top of `examples/patterns.two`. Membership is a match against the pattern, so `set in(^point)` checks a record's shape; a set may refer to itself inside an element. A small finite set is listed; other sets print by name, and two declared sets are equal when they have the same name.",
     ["set-list", "set-mem", "set-record", "set-record-not", "set-tree", "set-tree-not", "set-name"]),
    ("`many(…)` with `get` and `set`", "`get many(…)` gives each object the repetition describes, like `get in(^(many(…)))`; each copy chooses for itself. `set many(q n m)` cuts a string or list into non-empty pieces, each matching `q`. Variables bind once, so every piece matches the same value: `set many([?'x])` means all elements are equal. A count that is not yet known is matched against the number of pieces, so `many(q ?'n ?'n)` binds how many times `q` occurred. On a set, `many({p})` takes one element at a time: every element matches `p`.",
     ["many-get", "many-each", "many-count", "many-period", "many-equal", "many-unequal", "many-set", "many-set-not"]),
    ("Testing elements with `max(…)`", "As a test on an element, `max(?'x 2)` keeps elements of 2 or more, but at the boundary it has several answers: 2 = max(x, 2) for x = 0, 1 and 2. To bind an element and test it, match it with a variable and then test with `get max(…)`; or use `?'d . 2`, which matches exactly the elements of 2 or more, once each.",
     ["elem-max", "elem-max-edge", "elem-max-fail", "elem-plus", "select"]),
    ("Quantifiers `all`, `any`, `one`", "`all` gives every answer (the default). `any` gives the answers of one arm, chosen by the seed, moving on to another arm if that one has none. `one` gives only the first answer. Which arm or answer is chosen depends on the seed; the answers shown are for seed 0. `one` makes a fold over a set give one answer instead of n! copies (`fold`, using the word `sum-once`).",
     ["all", "one", "one-pick", "any", "any-fallback", "fold"]),
    ("Membership `in(…)`", "`in(S)` is any element of the set S. Its argument is an input: with `set` it tests membership, and with `get` it gives each element as a separate answer. If S is not yet known when the match reaches it (as in `[in(?'s) ?'s]`), the check waits until the rest of the match is done; if S is still unknown then, that is an error, not a failure. Types are sets, so `in(^u8)` means \"any byte\".",
     ["in-known", "in-later", "in-not", "in-get", "in-get-pairs", "in-type", "in-type-not"]),
    ("Putting them together", "A repeated variable joins two parts of a structure.",
     ["join"]),
]

def words(two):
    """Each word's body in the standard layout, one step per line."""
    src = open(SRC).read()
    found = {}
    for m in re.finditer(r"^  \.([a-z0-9-]+)\s*\{(.*?)\}\s*$", src, re.M):
        found[m.group(1)] = m.group(2)
    for m in re.finditer(r"^  \.([a-z0-9-]+) \{\n(.*?)\n  \}", src, re.M | re.S):
        found[m.group(1)] = "\n" + m.group(2) + "\n"
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "words.two")
        with open(path, "w") as f:
            for name, body in found.items():
                f.write("." + name + " {" + body + "}\n\n")
        out = subprocess.run([two, "--fmt", path], capture_output=True, text=True, check=True).stdout
    laid = {}
    for block in out.strip().split("\n\n"):
        head, *body = block.split("\n")
        body[-1] = body[-1][: -len(" }")]
        if not any(l.startswith(("|", ";")) for l in body):
            body = [body[0][1:].lstrip(" ")] + [l[3:] for l in body[1:]]  # drop the brace column
        else:
            body[-1] += " }"
        laid[head[1:]] = "\n".join(body)
    return laid

def run(two, word):
    out = subprocess.run([two, SRC, "--main", "patterns." + word],
                         capture_output=True, text=True, timeout=30).stdout
    lines = sorted(l for l in out.splitlines() if l)
    return lines

def render(two):
    ws = words(two)
    lines = [
        "# Patterns by example",
        "",
        "Every pattern, used with `get` (build) and with `set` (match). Each",
        "program below is a word in `examples/patterns.two`, and every answer",
        "shown was produced by running that word with two. This file is",
        "generated by `doc/make_patterns.py`. Answers are sorted by their printed",
        "text (search order depends on the seed), and a program with no answers",
        "fails. Symbols are qualified by their module, so `:red` written in",
        "module `patterns` prints as `patterns:red`.",
        "",
    ]
    for title, intro, names in SECTIONS:
        lines += ["## " + title, "", intro, ""]
        for n in names:
            ans = run(two, n)
            shown = "No answers." if not ans else "Answers: " + ", ".join("`" + a + "`" for a in ans)
            if len(ans) == 1:
                shown = "Answer: `" + ans[0] + "`"
            lines += ["```two", ws[n], "```", "", shown, ""]
    return "\n".join(lines)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--two", default=os.environ.get("TWO") or DEFAULT_TWO,
                        help="two executable (default: TWO or the OCaml binary)")
    parser.add_argument("--check", action="store_true",
                        help="fail if doc/patterns.md is stale")
    args = parser.parse_args()
    text = render(args.two)
    if args.check:
        if open(OUT).read() != text:
            sys.exit("doc/patterns.md is out of date: run python3 doc/make_patterns.py")
    else:
        open(OUT, "w").write(text)
