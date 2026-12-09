#!/usr/bin/env bash
# Compare cut-off nested searches, wide arithmetic, and float edge cases.
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-}" in
    "") (cd interp && dune build); (cd zig && zig build) ;;
    --no-build) ;;
    *) echo "usage: $0 [--no-build]" >&2; exit 2 ;;
esac

python3 - <<'PY'
import json
from pathlib import Path
import random
import resource
import subprocess
import tempfile

root = Path.cwd()
ref = root / "interp/_build/default/bin/main.exe"
zig = root / "zig/zig-out/bin/two"
fixtures = root / "zig/test/edge"
total = 0


def limit_memory():
    # Large enough for the debug executable, far smaller than the search.
    limit = 128 << 20
    resource.setrlimit(resource.RLIMIT_AS, (limit, limit))


def compare(main, arg, first=None, project=fixtures, bounded=False, status=0, ordered=False):
    global total
    args = ["--root", project, "--main", main, "--input", arg]
    if first is not None:
        args += ["--first", str(first)]
    results = []
    for binary in (ref, zig):
        # OCaml probes up to 2,001 answers even with --first 1.
        timeout = 60 if binary == ref else 5
        try:
            run = subprocess.run(
                [binary, *args],
                capture_output=True,
                timeout=timeout,
                preexec_fn=limit_memory if binary == zig and bounded else None,
            )
        except subprocess.TimeoutExpired as exc:
            raise AssertionError(f"{binary.name} {main} {arg[:100]!r} first={first}: timed out after {timeout}s") from exc
        output = run.stdout if ordered else sorted(run.stdout.splitlines())
        results.append((run.returncode, output, run.stderr))
    if results[0] != results[1] or results[0][0] != status:
        raise AssertionError(f"{main} {arg!r}: OCaml {results[0]!r}, Zig {results[1]!r}")
    total += 1


wide = "[680564733841876926926749214863536422912^u256]"
for word, arg, first in (
    ("unbound-get", "[]", None),
    ("nested-pick", "[^u256]", 1),
    ("nested-splits", '["abcdefghijklmnop"]', 1),
    ("fair", "[0]", 3),
    ("diagonal", "[0 0]", 3),
    ("multiplicity", "[0 0]", None),
    ("scaled-sum", "18446744073709551615", None),
    ("extrema", "[1000000]", 1),
    ("known-float-max", "0.0", None),
    ("known-float-max", "-0.0", None),
    ("fit-first", "[]", None),
    ("float-run", "[0.0]", 1),
    ("wide-sum", wide, None),
    ("wide-product", wide, None),
):
    compare("search." + word, arg, first, bounded=True)

# Cutoffs compare a constant result because answer order is unspecified.
# Exhaustive comparisons below also inspect bindings and duplicate counts.
def set_search(word, domain, first=1, status=0):
    compare("search." + word, f"[{domain}]", first, bounded=True, status=status)


for sign, widths in (("u", range(257)), ("i", range(1, 257))):
    for width in widths:
        domain = f"^{sign}{width}"
        # OCaml collects up to 2,001 answers before honoring a cutoff.
        # Exercise free picks on all listed widths and representative
        # described widths, and known picks across every described width.
        if width <= 12 or width in (13, 16, 32, 64, 128, 256):
            set_search("nested-pick", domain)
            set_search("set-picks", domain)
        if width > 12:
            set_search("known-picks", domain)
            set_search("known-partition", domain, status=1)
        elif width <= 4:
            set_search("set-partition", domain)
        if width <= 4:
            set_search("set-bindings", domain, first=None)
            set_search("set-union", domain, first=None)
        if width <= 2:
            set_search("overlap-bindings", domain, first=None)
            set_search("union-bindings", domain, first=None)
            set_search("split-bindings", domain, first=None)

for fmt in ("f8", "f8e4m3", "f8e5m2", "f16", "f32", "f64"):
    domain = "^" + fmt
    described = int(fmt in ("f16", "f32", "f64"))
    set_search("set-picks", domain)
    set_search("set-union", domain)
    if described:
        set_search("set-partition", domain, status=1)
        set_search("split-bindings", domain, status=1)
    else:
        set_search("single-binding", domain, first=None)
    compare("search.known-set-pick", f"[[0.0] {domain}]", 1, bounded=True)

for domain in ("std/ascii^digit", "std/ascii^char", "std/latin1^char", "std/unicode^char", "std/unicode^letter"):
    described = int(domain.startswith("std/unicode"))
    set_search("set-picks", domain)
    if described or domain == "std/ascii^digit":
        set_search("set-partition", domain, status=described)
    compare("search.known-set-pick", f'[["A"] {domain}]', 1, bounded=True)
set_search("set-bindings", "std/ascii^digit", first=None)
set_search("overlap-bindings", "std/ascii^blank", first=None)

for size in (0, 1, 2, 4, 16, 128, 256):
    domain = "{" + " ".join(map(str, range(size))) + "}"
    for word in ("set-picks", "set-union", "set-with-empty"):
        set_search(word, domain)
    if size <= 4:
        set_search("set-overlap", domain)
        for word in ("set-bindings", "union-bindings", "set-partition", "overlap-bindings", "split-bindings"):
            set_search(word, domain, first=None)

# Float widths and their remainders use the same permuted compact ranks.
for domain in ("^f16", "^f32", "^f64"):
    compare("search.float-pick-bindings", domain, first=3, bounded=True, ordered=True)
    compare("search.set-bindings", f"[{domain}]", first=3, bounded=True, ordered=True)
    compare("search.float-pick-after-hole", f"[0.0 {domain}]", first=3, bounded=True, ordered=True)
    compare("search.float-enumerate-after-hole", f"[nan {domain}]", first=3, bounded=True, ordered=True)

# Removing an interior element exercises range unranking with an exclusion.
for domain in ("^u12", "^u13", "^u256"):
    compare("search.range-with-hole", f"[1 {domain}]", 1, bounded=True)

# The selected extras must be unioned as one set so described remainders
# have the same representation as OCaml, including the empty subset.
for arg in ('[[0 1] ^u13]', '[[0 5] ^u13]', '[[0.0 1.0] ^f16]', '[["a" "b"] std/unicode^char]'):
    compare("search.known-union", arg, bounded=True)

compare("search.free-float-max", "1.0", status=1)

with tempfile.TemporaryDirectory() as temporary:
    project = Path(temporary)
    pattern = " \\. ".join(["{}"] * 64 + ["?'rest"])
    (project / "wide.two").write_text(f".partition {{ set ({pattern}) get ?'rest }}\n")
    compare("wide.partition", "{1 2}", project=project, bounded=True)

rng = random.Random(4721)
texts = [
    "", ".", "-", "+", "-.", "+.", "+-", "-+", "--", "++", "--1", "-+1",
    "--+1", "+-.1", "e2", ".e2", "-.e2", "1e+", "1e-", "0x1p0", "-0X1p0",
    "inf", "-inf", "+inf", "nan", "-nan", "NaN", "-0", "-0.0",
    " 1", "1 ", "1z", "1_0", "١", "1\t", "1.2.3", "1e2e3",
]
for base in ("1", "-1", "0", "1.00"):
    for exponent in (308, 309, -323, -324, 10000, -10000, 10**18, -(10**18), 2**62, -(2**62) - 1):
        texts.append(f"{base}e{exponent}")
texts.extend(("1e-4611686018427387904", "2.4703282292062327e-324", "2.4703282292062328e-324"))
for n in (17, 80, 350, 1000):
    for _ in range(8):
        digits = "".join(rng.choices("0123456789", k=n))
        texts.append(f"{digits}e{rng.randint(-n - 320, -n + 310)}")
for text in texts:
    compare("search.float-parse-show", json.dumps(text, ensure_ascii=False))

bits = [
    0, 1, 1 << 63, (1 << 63) + 1, 0x7FEFFFFFFFFFFFFF, 0x0010000000000000,
    0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000001, 0xFFF800000000000A,
]
bits += [rng.getrandbits(64) for _ in range(256)]
for bit_pattern in bits:
    compare("search.float-from-bits-show", str(bit_pattern))

hexes = [
    "0x1p0", "0x1.p0", "0x.1p0", "-0x0p-10000", "0X1P+0",
    "0x1p1000000000000000000", "0x1p-1000000000000000000",
    "0x1.fffffffffffff8p1023", "0x1.00000000000000001p-1075",
    "0x1p-1075", "0x1.000000000000001p-1075", "0x0.fffffffffffffcp-1022",
    "0x1_0p0", "0x1p1_0",
]
for _ in range(128):
    digits = "".join(rng.choices("0123456789abcdef", k=rng.choice((1, 13, 14, 24, 200))))
    whole = rng.choice("0123456789abcdef")
    exponent = rng.choice((-1077, -1075, -1074, -1023, -1022, 1023, 1024, rng.randint(-1100, 1050)))
    hexes.append(f"{rng.choice(('', '-'))}0x{whole}.{digits}p{exponent}")
for literal in hexes:
    compare("search.float-parse-show", json.dumps(literal))

print(f"Evaluator edge comparison: {total} matched, 0 mismatches")
PY
