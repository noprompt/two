#!/usr/bin/env bash
# Compare the Zig formatter with the OCaml reference, including diagnostics.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
case "${1:-}" in
    "") (cd interp && dune build); (cd zig && zig build) ;;
    --no-build) ;; # Use existing binaries, e.g. in a sandbox without Dune RPC.
    *) echo "usage: $0 [--no-build]" >&2; exit 2 ;;
esac

ref="$root/interp/_build/default/bin/main.exe"
zig="$root/zig/zig-out/bin/two"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
files=0
corpus_errors=0
valid=0
invalid=0
failures=0

compare() {
    local file=$1 expected=$2 label=$3 ref_status=0 zig_status=0
    "$ref" --fmt "$file" >"$tmp/ref.out" 2>"$tmp/ref.err" || ref_status=$?
    "$zig" --fmt "$file" >"$tmp/zig.out" 2>"$tmp/zig.err" || zig_status=$?
    if [[ $expected == oracle ]] && ((ref_status != 0)); then
        corpus_errors=$((corpus_errors + 1))
    fi
    if [[ ( $expected != oracle && $ref_status != "$expected" ) || $zig_status != "$ref_status" ]] ||
        ! cmp -s "$tmp/ref.out" "$tmp/zig.out" ||
        ! cmp -s "$tmp/ref.err" "$tmp/zig.err"; then
        echo "FAIL $label (OCaml status $ref_status, Zig status $zig_status, expected $expected)" >&2
        diff -u --label OCaml-stdout --label Zig-stdout "$tmp/ref.out" "$tmp/zig.out" >&2 || true
        diff -u --label OCaml-stderr --label Zig-stderr "$tmp/ref.err" "$tmp/zig.err" >&2 || true
        failures=$((failures + 1))
    fi
}

find examples interp/test -type f -name '*.two' -print0 >"$tmp/files"
while IFS= read -r -d '' file; do
    compare "$file" oracle "$file"
    files=$((files + 1))
done <"$tmp/files"
if ((files == 0)); then
    echo "No .two files found" >&2
    exit 1
fi

fixture() {
    local expected=$1 label=$2
    printf '%s' "$3" >"$tmp/input.two"
    compare "$tmp/input.two" "$expected" "$label"
    if ((expected == 0)); then
        valid=$((valid + 1))
    else
        invalid=$((invalid + 1))
    fi
}

fixture 0 'empty program' ''
fixture 0 'literal normalization' $'.a { get <-00042 001.2E+003 b"A\\x00" x"AB cd" -000 7^u008 (1 * 2 + 3) ["\300\200"]> }'
fixture 0 'comment at each closing position' $'.a { all (/// "x") | /// "y"}\n@k { /// [:rule !note] end { /// "z"}}\n/// "trailing"'
fixture 0 'multiple kinds of names' $'req std//io\n.a { get <a/b:x a/b^set @!k\'x a/b@k\'v a/b@!k\'v> exe a/b!read }'
fixture 1 'unexpected character' $'\n.a { get $ }'
fixture 1 'leading slash' '.a { exe /std/io!read }'
fixture 1 'malformed name' '.a { exe std/io! }'
fixture 1 'missing custom variable name' ".a { get @!k' }"
fixture 1 'legacy pattern variable' '.a { get ?/x }'
fixture 1 'legacy custom variable' '.a { get @k/x }'
fixture 1 'legacy qualified effectful custom variable' '.a { get mod/a@!k/x }'
fixture 1 'standalone apostrophe' ".a { get ' }"
fixture 0 'apostrophes and slashes in literal text' $'/// "don\'t rewrite ?/x or @k/x"\n.a { get "don\'t rewrite ?/x or @k/x" }'
fixture 1 'malformed number' $'\n.a { get -12E+03oops }'
fixture 1 'width too large' $'\n.a { get ^u16777217 }'
fixture 0 'widest width' '.a { get ^u16777216 }'
fixture 1 'signed width too large' '.a { get ^i99999999999999999999 }'
fixture 1 'unterminated multiline string' $'.a { get "x\ny'
fixture 1 'invalid UTF-8' $'.a { get "x\xff"\n}'
fixture 1 'unterminated hex bytes' '.a { get x"ab'
fixture 1 'odd hex digits' '.a { get x"a" }'
fixture 1 'non-hex character' $'.a { get x"\t" }'
fixture 1 'non-ASCII byte string' '.a { get b"é" }'
fixture 1 'missing word body' '.a'
fixture 1 'missing control' '.a {}'
fixture 1 'missing closing brace' '.a { get 1'
fixture 1 'missing closing bracket' '.a { get [1'
fixture 1 'wrong word reference' '.a { exe 1 }'
fixture 1 'mixed pattern operators' '.a { get 1 + 2 \. 3 }'
fixture 1 'mixed control operators' '.a { get 1 | get 2 ; get 3 }'
fixture 1 'unknown pattern function' '.a { get pack(1) }'
fixture 1 'pattern function arity' $'.a { get char()\n}'
fixture 1 'repeat bounds' '.a { get many(1 0 18446744073709551616) }'
fixture 1 'comment inside pattern' $'.a { get [1 /// "no"\n] }'
fixture 0 'comment between kind rules' '@k { /// "doc" new { /// [] } }'
fixture 0 'inert word references without separating whitespace' ".a { /// mod/a.f///[?'x !end] }"
fixture 1 'missing comment operand' '.a { /// }'
fixture 1 'extra comment operand' '.a { /// "first" "second" }'
fixture 1 'word reference outside comment' '.a { get [.missing] }'
fixture 1 'module wrapper' 'wrapper { .a { get 1 } }'
fixture 1 'bad req path' 'req a.b'
fixture 1 'qualified set declaration' 'mod^name {}'
fixture 2 'invalid Unicode scalar' $'.a { get "\355\240\200" }'

echo "Formatter comparison: $files .two files ($corpus_errors rejected by OCaml), $valid additional valid inputs, $invalid malformed inputs, $failures mismatches"
((failures == 0))
