#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if (($# == 0)); then
    zig build
    set -- "$PWD/zig-out/bin/two" "$PWD"/zig-out/lib/libtwo_test_{native,no_entry,wrong_abi,std_clash,bad_word}.so
elif (($# != 6)); then
    echo "usage: $0 [TWO NATIVE NO_ENTRY WRONG_ABI STD_CLASH BAD_WORD]" >&2
    exit 2
fi
two=$1 native=$2 no_entry=$3 wrong_abi=$4 std_clash=$5 bad_word=$6
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

run() {
    local want_status=$1 want_out=$2 diagnostic=$3 status=0
    shift 3
    timeout 15 "$two" --root "$tmp" "$@" --stats >"$tmp/out" 2>"$tmp/err" || status=$?
    if [[ $status != "$want_status" || $(cat "$tmp/out") != "$want_out" ]] ||
        ! grep -Fxq 'heap.live 0' "$tmp/err" ||
        { [[ -n $diagnostic ]] && ! grep -Fq -- "$diagnostic" "$tmp/err"; }; then
        echo "FAIL $* (status $status, expected $want_status)" >&2
        cat "$tmp/out" "$tmp/err" >&2
        exit 1
    fi
}

cat >"$tmp/main.two" <<'TWO'
req std/io
req test/native

.echo { exe test/native.echo }
.fail { exe test/native.fail }
.label { set in(test/native^labels) }
!open { exe test/native!open get "opened" exe std/io!print }
!keep { exe test/native!open exe test/native!keep }
!stop { exe test/native!open exe test/native!stop }
TWO

run 0 '0 warnings' '' --ext "$native" --check "$tmp/main.two"

run 0 '[1 "ok"]' '' --ext "$native" --main main.echo --input '[1 "ok"]'
run 0 '' '' --ext "$native" --main main.fail
run 0 '"native"' '' --ext "$native" --main main.label --input '"native"'
run 0 '"opened"' 'native handle released' --ext "$native" --main main!open
[[ $(grep -Fxc 'native handle released' "$tmp/err") == 1 ]]
run 0 '' 'native handle released' --ext "$native" --main main!keep
[[ $(grep -Fxc 'native handle released' "$tmp/err") == 1 ]]
run 1 '' 'die: native failure' --ext "$native" --main main!stop
[[ $(grep -Fxc 'native handle released' "$tmp/err") == 1 ]]

run 2 '' 'cannot open shared object file' --ext "$tmp/missing.so" --main main.echo
run 2 '' 'missing entry point two_extension_init' --ext "$no_entry" --main main.echo
run 2 '' 'incompatible Two extension ABI' --ext "$wrong_abi" --main main.echo
run 2 '' 'module path under std/ is reserved' --ext "$std_clash" --main main.echo
run 2 '' 'null word function' --ext "$bad_word" --main main.echo
cp "$native" "$tmp/second.so"
run 2 '' 'module path already registered' --ext "$native" --ext "$tmp/second.so" --main main.echo

printf 'req test/native\n.x { exe test/native.missing }\n' >"$tmp/bad.two"
run 1 '' 'unknown word' --ext "$native" --main bad.x
printf 'req test/native\n.x { exe test/native!open }\n' >"$tmp/bad.two"
run 1 '' 'calls the effect word' --ext "$native" --main bad.x
printf '.x { exe test/native.echo }\n' >"$tmp/bad.two"
run 1 '' 'req' --ext "$native" --main bad.x

mkdir "$tmp/test"
printf '.echo { get [] }\n' >"$tmp/test/native.two"
run 1 '' 'is registered by an extension and provided by' --ext "$native" --main main.echo
rm -r "$tmp/test"

# two.ton names extensions relative to the project root, before any --ext.
mkdir "$tmp/proj"
cp "$native" "$tmp/proj/native.so"
cp "$tmp/main.two" "$tmp/proj/main.two"
printf '{  (:ext ["native.so"])\n   (:main "main.echo")  }\n' >"$tmp/proj/two.ton"
timeout 15 "$two" "$tmp/proj/main.two" --input '[2 "ton"]' --stats >"$tmp/out" 2>"$tmp/err" ||
    { echo "FAIL two.ton extension" >&2; cat "$tmp/out" "$tmp/err" >&2; exit 1; }
[[ $(cat "$tmp/out") == '[2 "ton"]' ]] && grep -Fxq 'heap.live 0' "$tmp/err" ||
    { echo "FAIL two.ton extension output" >&2; cat "$tmp/out" "$tmp/err" >&2; exit 1; }
status=0
timeout 15 "$two" "$tmp/proj/main.two" --ext "$tmp/proj/native.so" >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 2 ]] && grep -Fq 'module path already registered' "$tmp/err" ||
    { echo "FAIL two.ton extension then --ext (status $status)" >&2; cat "$tmp/err" >&2; exit 1; }
echo 'Extension checks passed'
