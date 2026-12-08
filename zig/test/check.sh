#!/usr/bin/env bash
# Compare analyzer output and exit status with OCaml.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
build=true
effects=false
for arg in "$@"; do
    case "$arg" in
        --no-build) build=false ;;
        --include-effects) effects=true ;;
        *) echo "usage: $0 [--no-build] [--include-effects]" >&2; exit 2 ;;
    esac
done
if $build; then
    (cd interp && dune build)
    (cd zig && zig build)
fi

python3 - "$effects" <<'PY'
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

ref = Path("interp/_build/default/bin/main.exe")
zig = Path("zig/zig-out/bin/two")
files = sorted(f for directory in ("examples", "interp/test") for f in Path(directory).rglob("*.two"))


def run(binary, mode, file):
    try:
        result = subprocess.run([binary, mode, file], capture_output=True, timeout=60)
    except subprocess.TimeoutExpired:
        return "timeout", b"", b""
    return result.returncode, result.stdout, result.stderr


def compare(case):
    mode, file = case
    expected = run(ref, mode, file)
    actual = run(zig, mode, file)
    if expected == actual and isinstance(expected[0], int) and expected[0] >= 0:
        return False
    print(f"FAIL {mode} {file}")
    for runtime, (status, stdout, stderr) in (("OCaml", expected), ("Zig", actual)):
        print(f"  {runtime}: status {status}, stdout {stdout[:360]!r}, stderr {stderr[:360]!r}")
    return True


failures = 0
with ThreadPoolExecutor(max_workers=4) as pool:
    modes = ["--check", "--effects"] if sys.argv[1] == "true" else ["--check"]
    for mode in modes:
        bad = sum(pool.map(compare, ((mode, file) for file in files)))
        print(f"{mode}: {len(files) - bad}/{len(files)} matched")
        failures += bad
if "--effects" not in modes:
    print("--effects skipped pending the Zig inference port (use --include-effects to compare).")
sys.exit(bool(failures))
PY
