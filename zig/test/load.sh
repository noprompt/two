#!/usr/bin/env bash
# Compare loading with the OCaml reference, including diagnostics and status.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
case "${1:-}" in
    "") (cd interp && dune build); (cd zig && zig build) ;;
    --no-build) ;;
    *) echo "usage: $0 [--no-build]" >&2; exit 2 ;;
esac

ref="$root/interp/_build/default/bin/main.exe"
zig="$root/zig/zig-out/bin/two"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
failures=0
suite=0
corpus=0
corpus_errors=0
fixtures=0

compare() {
    local mode=$1 label=$2 ref_status=0 zig_status=0 expected
    shift 2
    "$ref" "$@" >"$tmp/ref.out" 2>"$tmp/ref.err" || ref_status=$?
    "$zig" "$@" >"$tmp/zig.out" 2>"$tmp/zig.err" || zig_status=$?
    case "$mode" in
        loaded)
            expected=$ref_status
            if ((ref_status == 0 && zig_status == expected)) &&
                cmp -s "$tmp/ref.out" "$tmp/zig.out" &&
                cmp -s "$tmp/ref.err" "$tmp/zig.err"; then return; fi
            ;;
        rejected|corpus)
            expected=$ref_status
            if [[ $mode == corpus ]] && ! cmp -s "$tmp/probe.err" "$tmp/ref.err"; then
                corpus_errors=$((corpus_errors + 1))
            fi
            if ((ref_status > 0 && zig_status == expected)) && [[ -s "$tmp/ref.err" ]] &&
                cmp -s "$tmp/ref.out" "$tmp/zig.out" &&
                cmp -s "$tmp/ref.err" "$tmp/zig.err"; then return; fi
            ;;
    esac
    echo "FAIL $label (OCaml status $ref_status, Zig status $zig_status, expected $expected)" >&2
    diff -u --label OCaml-stdout --label Zig-stdout "$tmp/ref.out" "$tmp/zig.out" >&2 || true
    diff -u --label OCaml-stderr --label Zig-stderr "$tmp/ref.err" "$tmp/zig.err" >&2 || true
    failures=$((failures + 1))
}

from_suite() {
    compare "$@"
    suite=$((suite + 1))
}

# Arguments from interp/test/run.sh, run from its working directory.
cd "$root/interp"
M=test/modules
from_suite loaded entry "$M/root.two" --main .main
from_suite loaded qualified-kinds "$M/kinds.two" --main .main
from_suite loaded cycle --root "$M" --main a.from-root
from_suite loaded on-demand --root "$M" --main b/c.tag
from_suite rejected missing-req "$M/missing-req.two" --main .x
from_suite rejected no-file "$M/no-file.two" --main .x
from_suite rejected wrapper "$M/wrapper.two" --main .x
from_suite rejected slash "$M/slash.two" --main .x
from_suite rejected std-no-req "$M/std-no-req.two" --main '!x'
from_suite rejected unknown --root "$M" --main zzz.x
from_suite rejected pure-calls-effect test/pure-calls-effect.two --main pure-calls-effect.x
from_suite rejected effect-without-effect test/effect-without-effect.two --main effect-without-effect!x
from_suite rejected charset-old test/charset-old.two --main .x
from_suite rejected charset-bad test/charset-bad.two --main .bad
from_suite rejected set-var test/set-var.two --main .x
from_suite rejected set-old test/set-old.two --main .x
from_suite rejected set-not-set test/set-not-set.two --main .x
from_suite rejected set-cycle test/set-cycle.two --main .x
from_suite rejected vec-no-req test/vec-no-req.two --main .x
from_suite rejected job-in-pure test/job-in-pure.two --main .x

cd "$root"
probe=load-comparison-entry-probe
find examples interp/test -type f -name '*.two' -print0 >"$tmp/files"
while IFS= read -r -d '' file; do
    # A corpus-specific missing entry means loading completed. Normalize
    # only the module in the baseline probe by using its name on an empty file.
    case "$file" in
        examples/*) project=examples ;;
        interp/test/modules/*) project=interp/test/modules ;;
        *) project=interp/test ;;
    esac
    relative=${file#"$project"/}
    module=${relative%.two}
    mkdir -p "$tmp/empty/$(dirname "$relative")"
    printf '\n' >"$tmp/empty/$relative"
    probe_status=0
    "$ref" --root "$tmp/empty" --main "$module.$probe" >"$tmp/probe.out" 2>"$tmp/probe.err" || probe_status=$?
    if ((probe_status != 1)) || [[ -s "$tmp/probe.out" || ! -s "$tmp/probe.err" ]]; then
        echo "Could not obtain the OCaml missing-entry diagnostic for $file" >&2
        exit 1
    fi
    compare corpus "$file" --root "$project" "$file" --main ".$probe"
    corpus=$((corpus + 1))
done <"$tmp/files"
((corpus > 0))

fixture() {
    local label=$1 content=$2
    shift 2
    printf '%s\n' "$content" >"$tmp/input.two"
    compare rejected "$label" "$tmp/input.two" "$@"
    fixtures=$((fixtures + 1))
}

fixture 'duplicate word' $'.x { get 1 }\n.x { get 2 }' --main .x
fixture 'duplicate kind' $'@k {}\n@k {}\n.x { get 1 }' --main .x
fixture 'duplicate set' $'^s {}\n^s {}\n.x { get 1 }' --main .x
fixture 'kind rule effect' $'req std/io\n@k { new { exe std/io!print } }\n.x { get 1 }' --main .x
fixture 'qualified symbol without req' '.x { get other:s }' --main .x
fixture 'qualified set diagnostic' $'req std/unicode\n.x { get std/unicode^absent }' --main .x
fixture 'qualified effect diagnostic' $'req std/io\n!x { exe std/io!absent }' --main '!x'
fixture 'qualified kind without req' ".x { get mod/a@k'v }" --main .x
fixture 'custom variable in a language' ".x { get ^(@mut'x) }" --main .x
fixture 'custom variable in a declared set' $'@k {}\n^s @k\'x\n.x { get [] }' --main .x
fixture 'resolved set diagnostic' $'^s in({:yes})\n.x { get 1 }' --main .x
fixture 'input uses an unknown module' '.x { get 1 }' --main .x --input 'absent:s'
fixture 'rightmost control error' '.x { exe .left exe .right }' --main .x
fixture 'kind rule diagnostic order' '@k { new { exe .first } end { exe .last } }' --main .x
fixture 'malformed entry' '.x { get 1 }' --main nowhere
fixture 'file outside project root' '.x { get 1 }' --root "$tmp/empty" --main .x
fixture 'missing entry module under the first file’s directory' '.x { get 1 }' --main missing.x
fixture 'unknown entry' '.x { get 1 }' --main .missing
fixture 'invalid --first' '.x { get 1 }' --main .x --first no
printf '%s\n' '[absent:example]' >"$tmp/args"
fixture 'input file names a missing module' '.x { get 1 }' --main .x --input-file "$tmp/args"
printf '%s\n' '.x { get 1 }' >"$tmp/app.two"
printf '%s\n' '.y { get 2 }' >"$tmp/extra.two"
printf '%s\n' '[]' >"$tmp/args"
compare loaded 'explicit files and run options' --root "$tmp/." --input-file "$tmp/args" \
    "$tmp/app.two" "$tmp/extra.two" --main .x --seed 3 --first 0x7fffffffffffffff \
    --no-index --quiet -- --program-argument
fixtures=$((fixtures + 1))

echo "Load comparison: $((suite + corpus + fixtures)) cases ($suite from run.sh, $corpus corpus files with $corpus_errors load errors, $fixtures additional cases), $failures mismatches"
((failures == 0))
