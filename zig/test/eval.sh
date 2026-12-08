#!/usr/bin/env bash
# Compare pure evaluation with OCaml, preserving answer multiplicities.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
case "${1:-}" in
    "") (cd interp && dune build); (cd zig && zig build) ;;
    --no-build) ;;
    *) echo "usage: $0 [--no-build]" >&2; exit 2 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
# The shared suite has known failures. Its replay manifest contains the
# actual command arguments, independent of its hard-coded expectations.
TWO="$root/interp/_build/default/bin/main.exe" TWO_RECORD="$tmp/runs" \
    interp/test/run.sh --no-build >"$tmp/suite.log" 2>&1 || true
if [[ ! -s "$tmp/runs" ]]; then
    cat "$tmp/suite.log" >&2
    exit 1
fi
python3 - "$root" "$tmp/runs" <<'PY'
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import runpy
import subprocess
import sys

root, manifest = map(Path, sys.argv[1:])
interp = root / "interp"
ref = interp / "_build/default/bin/main.exe"
zig = root / "zig/zig-out/bin/two"
records = manifest.read_bytes()
if not records.endswith(b"\0\0"):
    sys.exit("The shared suite did not finish recording its pure runs")
fields = iter(records[:-2].decode().split("\0"))
groups = {"run.sh": [], "cover.txt": [], "pattern guide": []}
for label in fields:
    count = int(next(fields))
    groups["run.sh"].append((label, [next(fields) for _ in range(count)]))
skipped = []
for line in (interp / "test/cover.txt").read_text().splitlines():
    word, _, argument = line.partition(" ")
    if not word or word.startswith("#"):
        continue
    if "!" in word:
        skipped.append(word)
    else:
        groups["cover.txt"].append((word, ["--main", word, "--input", argument]))
guide = runpy.run_path(str(root / "doc/make_patterns.py"))
for _, _, words in guide["SECTIONS"]:
    for word in words:
        groups["pattern guide"].append((word, [str(guide["SRC"]), "--main", "patterns." + word]))


def run(binary, args):
    try:
        result = subprocess.run([binary, *args], cwd=interp, capture_output=True, timeout=15)
    except subprocess.TimeoutExpired:
        return "timeout", Counter(), b""
    return result.returncode, Counter(result.stdout.splitlines()), result.stderr


def compare(item):
    label, args = item
    if "--root" not in args:
        word = args[args.index("--main") + 1]
        module = word.split(".", 1)[0]
        project = interp / "test" if (interp / "test" / (module + ".two")).is_file() else root / "examples"
        args = ["--root", str(project), *args]
    expected = run(ref, args)
    actual = run(zig, args)
    if expected == actual and isinstance(expected[0], int) and expected[0] >= 0:
        return None
    missing = list((expected[1] - actual[1]).items())[:3]
    extra = list((actual[1] - expected[1]).items())[:3]
    return (f"{label} (OCaml status {expected[0]}, Zig status {actual[0]})\n"
            f"  missing {missing}, extra {extra}\n"
            f"  OCaml stderr {expected[2][:200]!r}, Zig stderr {actual[2][:200]!r}")


print("Outside Zig comparison: effect words, jobs, networking, --check, --effects, --lsp, "
      "twoc, compile reports, and guide freshness.")
if skipped:
    print("Effect entries skipped from cover.txt:", ", ".join(skipped))
total = failures = 0
with ThreadPoolExecutor(max_workers=4) as pool:
    for group, items in groups.items():
        mismatches = 0
        for failure in pool.map(compare, items):
            if failure:
                print(f"FAIL {group}: {failure}")
                mismatches += 1
        print(f"{group}: {len(items) - mismatches}/{len(items)} matched")
        total += len(items)
        failures += mismatches
print(f"Pure evaluation comparison: {total - failures}/{total} matched, {failures} mismatches")
sys.exit(bool(failures))
PY
