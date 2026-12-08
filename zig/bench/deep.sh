#!/usr/bin/env bash
# Exercise a recursive tail call and a recursive call with work to do on return.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
zig_root=$(dirname "$here")
mkdir -p "$zig_root/.zig-cache"
work=$(mktemp -d "$zig_root/.zig-cache/deep.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
if [[ -z ${ZIG_TWO:-} ]]; then
    (cd "$zig_root" && zig build -Doptimize=ReleaseFast --prefix "$work")
    ZIG_TWO="$work/bin/two"
fi
compiled=${ZIG_DEEP_EXE:-"$work/compiled"}
if [[ -z ${ZIG_DEEP_EXE:-} ]]; then
    TWO="$ZIG_TWO" TWO_OPTIMIZE=ReleaseFast "$zig_root/twoc" -o "$compiled" "$here/work.two"
fi

count=${DEEP_COUNT:-1000000}
python3 - "$work/input" "$count" <<'PY'
import sys
with open(sys.argv[1], "w") as out:
    out.write("[")
    out.write("1 " * int(sys.argv[2]))
    out.write("]")
PY

# Use a deliberately small native stack. Parsing the flat list, evaluating it,
# and discarding all intermediate values must all fit.
ulimit -s 1024
for entry in tail depth; do
    expected=0
    if [[ $entry == depth ]]; then expected=$count; fi
    for backend in interpreter compiled; do
        if [[ $backend == interpreter ]]; then
            command=("$ZIG_TWO" "$here/work.two")
        else
            command=("$compiled")
        fi
        output=$("${command[@]}" --main "work.$entry" --input-file "$work/input" --stats 2>"$work/stats") ||
            { cat "$work/stats" >&2; exit 1; }
        if [[ $output != "$expected" ]] ||
            { [[ $backend == compiled ]] && ! grep -qx 'heap.live 0' "$work/stats"; }; then
            printf 'FAIL %s %s at depth %s (answer %s, expected %s)\n' "$backend" "$entry" "$count" "$output" "$expected" >&2
            cat "$work/stats" >&2
            exit 1
        fi
        printf '%s %s %s: %s\n' "$backend" "$entry" "$count" "$output"
        if [[ $backend == compiled ]]; then grep -x 'heap.live 0' "$work/stats"; fi
    done
done
