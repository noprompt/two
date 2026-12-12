#!/usr/bin/env bash
# Runs example programs and checks their answers. Answers are compared as
# sorted multisets, since their order depends on the seed.
# Resolve paths supplied relative to the caller before entering interp/.
if [[ ${TWO:-} == */* && $TWO != /* ]]; then TWO="$PWD/$TWO"; fi
if [[ ${TWOC:-} == */* && $TWOC != /* ]]; then TWOC="$PWD/$TWOC"; fi
cd "$(dirname "$0")/.."
OCAML_TWO=./_build/default/bin/main.exe
TWO=${TWO:-$OCAML_TWO}
TWOC=${TWOC:-./twoc}
zig_runtime=no
if [[ $TWO != "$OCAML_TWO" ]]; then
  if [[ $("$TWO" --version) == *"(Zig runtime)"* ]]; then
    zig_runtime=yes
    export TWO
    if [[ $TWOC == ./twoc ]]; then TWOC=../zig/twoc; fi
  fi
fi
if [[ $zig_runtime == no && ${1:-} != --no-build ]]; then dune build 2>&1 || exit 1; fi
# Two projects: the examples, and the test modules in test/. A run goes to
# the project of its --main word's module.
TWOP=two_in_project
two_in_project() {
  local tool="$TWO" module="" previous="" arg seconds=""
  if [[ $1 == --timeout ]]; then seconds=$2; shift 2; fi
  for arg in "$@"; do
    if [[ $previous == --main ]]; then
      module=${arg%%[.!]*}
    fi
    previous=$arg
  done
  local root=../examples
  [[ -n $module && -f test/$module.two ]] && root=test
  if [[ -n $seconds ]]; then
    timeout "$seconds" "$tool" --root "$(cd "$root" && pwd)" "$@"
  else
    "$tool" --root "$(cd "$root" && pwd)" "$@"
  fi
}
pass=0; fail=0

# Every pure run checked below is also recorded, and at the end each answer
# must be covered by the word's inferred effect (two --effects).
COVER=$(mktemp)
# Runs without --first or --seed are also replayed under other seeds and
# without the index, and must give the same answers (the seed only orders).
SEEDS=$(mktemp)
record() {
  local m="" i="[]" whole=yes
  while [ $# -gt 0 ]; do
    case "$1" in --main) m="$2"; shift;; --input) i="$2"; shift;; --first|--seed) whole=no; shift;; esac; shift
  done
  case "$m" in *'!'*|'') ;; *)
    printf '%s %s\n' "$m" "$i" >> "$COVER"
    [ "$whole" = yes ] && printf '%s %s\n' "$m" "$i" >> "$SEEDS";;
  esac
}

# Optional replay manifest for zig/test/eval.sh. NUL framing preserves
# shell arguments, including multiline patterns. Snapshot temporary inputs.
record_pure() {
  [[ -n ${TWO_RECORD:-} ]] || return 0
  local label=$1
  shift
  local args=() main="" snapshot
  while (($#)); do
    case "$1" in
      --main) main=$2; args+=("$1" "$2"); shift 2 ;;
      --input-file)
        snapshot=$(mktemp "${TWO_RECORD}.input.XXXXXX")
        cp -- "$2" "$snapshot"
        args+=(--input-file "$snapshot")
        shift 2 ;;
      *) args+=("$1"); shift ;;
    esac
  done
  case "$main" in *'!'*|'') return 0 ;; esac
  printf '%s\0' "$label" "${#args[@]}" "${args[@]}" >> "$TWO_RECORD"
}

check() {   # check NAME EXPECTED ARGS...
  local name="$1" expected="$2"; shift 2
  record_pure "$name" "$@"
  [[ ${TWO_RECORD_ONLY:-} == 1 ]] && return 0
  record "$@"
  local got
  got=$($TWOP --timeout 20 "$@" 2>&1 | sort)
  local want
  want=$(printf '%s' "$expected" | sort)
  if [ "$got" == "$want" ]; then pass=$((pass+1)); else
    fail=$((fail+1)); echo "FAIL $name"; echo "  want: $(echo $want)"; echo "  got:  $(echo $got)"; fi
}

check_count() {   # check_count NAME N ARGS...
  local name="$1" n="$2"; shift 2
  record_pure "$name" "$@"
  [[ ${TWO_RECORD_ONLY:-} == 1 ]] && return 0
  record "$@"
  local got
  got=$($TWOP --timeout 20 "$@" 2>&1 | sort -u | wc -l)
  if [ "$got" -eq "$n" ]; then pass=$((pass+1)); else
    fail=$((fail+1)); echo "FAIL $name: want $n distinct answers, got $got"; fi
}

# examples/
check reverse        '[3 2 1]'                       --main lists.reverse --input '[1 2 3]'
check length         '3'                             --main lists.length --input '[1 2 3]'
check member         $'1\n1'                         --main lists.member --input '[1 [1 2 1]]'
check subset         '[{1} {1 2}]'                   --main sets.subset --input '[{1} {1 2}]'
check not-subset     ''                              --main sets.subset --input '[{3} {1 2}]'
check intersection   '{2}'                           --main sets.intersection --input '[{1 2} {2 3}]'
check powerset       $'{}\n{1}\n{2}\n{1 2}'          --main sets.powerset --input '{1 2}'
check_count perms    6                               --main sets.permutations --input '{1 2 3}'
check sum            $'6\n6\n6\n6\n6\n6'             --main sets.sum --input '{1 2 3}'
check staff          $'["ada" db:math]\n["grace" db:navy]' --main db.staff
check encode         '"[null, [true]]"'              --main json.encode --input '[json:null [json:true]]'
check decode         '[json:ok [json:null [json:true]]]' --main json.decode --input '"[null, [true]]"'
check roundtrip      '"[false, [], [null, true]]"'   --main json.roundtrip --input '"[false, [], [null, true]]"'
check json-object    '[json:ok {("a" [1 {("b" json:null)}]) ("c" "hi")}]' --main json.decode --input '"{\"a\": [1, {\"b\": null}], \"c\": \"hi\"}"'
check json-lines     '[json:error [3 3] "expected a value"]'   --main json.decode --input '"[true,\n  false,\n  oops]"'
check json-dup       '[json:error [1 10] "duplicate key"]'     --main json.decode --input '"{\"a\": 1, \"a\": 2}"'
check json-unterm    '[json:error [1 1] "unterminated array"]' --main json.decode --input '"[1, 2"'
check json-comma     '[json:error [1 4] "expected , or ]"]'    --main json.decode --input '"[1 2]"'
check json-negative  '[json:ok [-12 0 0 {("code" -32601)}]]' --main json.decode --input '"[-12, 0, -0, {\"code\": -32601}]"'
check json-min-i64   '[json:ok -9223372036854775808]'         --main json.decode --input '"-9223372036854775808"'
check json-minus     '[json:error [1 5] "expected a digit after -"]' --main json.decode --input '"[1, -]"'
check json-neg-out   '"[-1, 0, 32700, -32700]"'               --main json.encode --input '[-1 0 32700 -32700]'
check json-neg-trip  '"{\"a\": -7}"'                          --main json.roundtrip --input '"{\"a\": -7}"'
check signed-pred    '-4'                                     --main signed.pred --input -3
check unsigned-pred  ''                                       --main signed.unsigned-pred --input -3
check signed-split   $'[-1 -2]\n[-2 -1]'                      --main signed.split --input -3
check_count signed-split8 252                                 --main signed.split8 --input 3
check signed-half    '-3'                                     --main signed.half --input -6
check signed-negate  $'3'                                     --main signed.negate --input -3
check signed-type    '{-2 -1 0 1}'                            --main signed.small
check signed-range   ''                                       --main signed.too-big
check lang-list-all  'unsupported: listing the members of an infinite set, which never finishes' --main lang.list-all
check lang-pick      'unsupported: listing the members of an infinite set, which never finishes' --main lang.pick-unknown
check lang-no-kind   'unsupported: ^(…) must show whether it describes strings or lists: begin it with "" . or [] .' --main lang.no-kind
check lang-mixed     'unsupported: ^(…) mixes strings and lists' --main lang.mixed
check lang-union-in  '^("ab" . many("c"))'                 --main lang.union-in
check lang-union-out '(^("ab" . many("c")) . {"x"})'         --main lang.union-out
check lang-union-mem '"x"'                                    --main lang.union-mem --input '"x"'
check lang-union-mem2 '"abcc"'                                --main lang.union-mem --input '"abcc"'
check lang-union-not ''                                       --main lang.union-mem --input '"y"'
check lang-empty     ''                                       --main lang.empty
check lang-ident     '"snake_case"'                           --main lang.identifier --input '"snake_case"'
check lang-ident-not ''                                       --main lang.identifier --input '"Camel"'
check die            'die: the config file is missing'        --main lang.die
# which of its three messages it dies with depends on the seed (§6)
got=$($TWOP --timeout 20 --main lang.die-value 2>&1)
case "$got" in 'die: ["cannot split" [] [1 2]]'|'die: ["cannot split" [1] [2]]'|'die: ["cannot split" [1 2] []]') pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL die-value: $got";; esac
check die-unbuilt    "die: (the message ?'x could not be built)" --main lang.die-unbuilt
check die-unreached  '3'                                      --main lang.die-later
check rep            '{"abcc" "abccc"}'                       --main lang.rep
check rep-exact      '[1 2 3]'                                --main lang.rep-exact
check many-count     '3'                                      --main lang.count --input '"ababab"'
check many-period    $'["ab" 3]\n["ababab" 1]'                --main lang.period --input '"ababab"'
check many-all-equal '[7 3]'                                  --main lang.all-equal --input '[7 7 7]'
check many-not-equal ''                                       --main lang.all-equal --input '[7 8 7]'
check many-at-least  '"abc"'                                  --main lang.at-least --input '"abcabc"'
check many-empty     '0'                                      --main lang.empty-count --input '""'
check many-ambiguous $'2\n2\n3'                               --main lang.ambiguous --input '"aaa"'
check many-unpack    $'"ab"\n"abab"\n"ababab"'                --main lang.unpack
check many-each      $'"aa"\n"ab"\n"ba"\n"bb"'               --main lang.unpack-each
check many-unpack-n  '"xxx"'                                  --main lang.unpack-count --input 3
got=$($TWOP --timeout 20 --main lang.die 2>/dev/null; echo "exit $?")
if [ "$got" == 'exit 1' ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL die exit status: $got"; fi
# the whole seed counts: seeds that differ only in their last character
long=$(printf 'x%.0s' $(seq 1 200))
a=$($TWOP --main rand.any-u32 --first 5 --seed "${long}a" | tr '\n' ' ')
b=$($TWOP --main rand.any-u32 --first 5 --seed "${long}b" | tr '\n' ' ')
c=$($TWOP --main rand.any-u32 --first 5 --seed "${long}a" | tr '\n' ' ')
if [ "$a" != "$b" ] && [ "$a" == "$c" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL long seeds: $a / $b / $c"; fi
# orders of large products (doc/two.md §8.3): mixed radix for get,
# dovetailing for set; the first 8 answers must not share a first element
for w in order.pairs order.picks; do
  n=$($TWOP --main $w --first 8 | sed 's/^\[\([0-9]*\) .*/\1/' | sort -u | wc -l)
  if [ "$n" -ge 3 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $w: the first 8 answers have $n first elements"; fi
done
for t in "order.two 16" "order.three 24" "order.big3 4096"; do
  set -- $t
  for sd in 0 1 2 hello; do
    got=$($TWOP --main $1 --seed $sd | sort | uniq | wc -l)/$($TWOP --main $1 --seed $sd | wc -l)
    if [ "$got" == "$2/$2" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1 seed $sd: distinct/total $got, want $2/$2"; fi
  done
done
got=$($TWOP --main order.holes | sort -n | awk '/^(5|6|8191)$/{bad++} END{print NR, bad+0}')
if [ "$got" == "8189 0" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL order.holes (answers, removed ones): $got"; fi
# whether a run errs does not depend on the seed, even when answers come first
errs=$(for s in 0 1 2 3 4 5 6 7 8 9; do $TWOP --main lang.die-arm --seed $s >/dev/null 2>&1; echo $?; done | sort -u)
if [ "$errs" == "1" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL die-arm exit status by seed: $errs"; fi
got=$($TWO --check test/lang.two 2>&1)
if echo "$got" | grep -q "lang.list-all: this lists the members of an infinite" \
  && echo "$got" | grep -q "lang.die-unbuilt: ?'x is not bound here, so this die cannot build its message"; then
  pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL lang --check: $got"; fi
got=$($TWO --check test/effects.two 2>&1)
if echo "$got" | grep -q "effects.!ambiguous: this set can match in several ways inside an effect word"; then
  pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL effect-word several answers --check: $got"; fi
got=$(timeout 20 $TWO test/rep-outside.two --main rep-outside.x 2>&1)
if [ "$got" == 'unsupported: listing the members of an infinite set, which never finishes' ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL get many without a maximum: $got"; fi
check json-colon     '[json:error [1 6] "expected :"]'         --main json.decode --input '"{\"a\" 1}"'
check json-key       '[json:error [1 2] "expected a string key"]' --main json.decode --input '"{1: 2}"'
check json-string    '[json:error [1 1] "unterminated string"]' --main json.decode --input '"\"abc"'
check json-fraction  '[json:error [1 2] "fractions are not supported"]' --main json.decode --input '"1.5"'
check json-trailing  '[json:error [1 5] "unexpected text after the value"]' --main json.decode --input '"[1] x"'
check json-value     '[json:null [1 -2 "x" {("k" [json:true])}]]' --main json.is-value --input '[json:null [1 -2 "x" {("k" [json:true])}]]'
check json-value-deep '{("a" {("b" {("c" [])})})}'          --main json.is-value --input '{("a" {("b" {("c" [])})})}'
check json-value-big '-9223372036854775808'                    --main json.is-value --input '-9223372036854775808'
check json-value-sym ''                                        --main json.is-value --input '[json:maybe]'
check json-value-key ''                                        --main json.is-value --input '{(1 json:null)}'
check json-value-entry ''                                      --main json.is-value --input '[1 [2 (3 4)]]'
check json-decoded   '[json:true {("k" [1 -2 "é"])}]'          --main json.decoded-value --input '"[true, {\"k\": [1, -2, \"é\"]}]"'
check json-bad-escape '[json:error [1 2] "unknown escape"]' --main json.decode --input '"\"\\q\""'
check json-escape    '[json:ok "tab\\q"]'      --main json.decode --input '"\"tab\\\\q\""'
check json-encode    '"{\"k\": [1, 2]}"'                      --main json.encode --input '{("k" [1 2])}'
check json-digits    '"18446744073709551615"'                  --main json.encode --input '18446744073709551615'
check json-quote     '"[\"a \\\"q\\\"\"]"'                  --main json.encode --input '["a \"q\""]'
check histogram      '{[stats:a 2] [stats:b 1]}'     --main stats.histogram --input '[stats:a stats:b stats:a]'
check histogram-empty '{}'                             --main stats.histogram --input '[]'
check subset-sum     $'{1 4}\n{2 3}'                 --main rand.subset-sum --input '[{1 2 3 4} 5]'
check sum-once       '6'                             --main sets.sum-once --input '{1 2 3}'
check_count any-u32  5                               --main rand.any-u32 --first 5
check_count main     6                               --main app.main

# doc/two.md §10 and friends
check alt            $'1\n2'                         --main doc.alt
check softcut        '[1]'                           --main doc.softcut
check softcut2       '3'                             --main doc.softcut2
check positions      $'1\n2\n3'                      --main doc.positions
check pick           $'0\n1\n2\n3'                   --main doc.pick
check_count pick-union 8                             --main doc.pick-union
check_count pairs    12                              --main doc.pairs
check_count fifty-six 56                             --main doc.fifty-six
check member-yes     '{0 1 2 3}'                             --main doc.member --input '2'
check member-no      ''                              --main doc.member --input '9'
check le             '3'                             --main doc.le --input '[2 5]'
check not-le         ''                              --main doc.le --input '[5 2]'
check scope-fail     ''                              --main doc.scope-fail
check scope-ok       '1'                             --main doc.scope-ok
check dups           $'1\n1\n1'                      --main doc.dups
check inc            '10'                            --main doc.inc --input '9'
check fifo           '[1 2]'                         --main doc.fifo
check overflow       ''                              --main doc.overflow
check widths         '2'                             --main doc.widths
check decrement      '2'                             --main doc.decrement
check_count pick-big 3                               --main doc.pick-big --first 3
check mut            '2'                             --main doc.mut

# Indexing (doc/two.md §2): same answers with and without the index...
same_without_index() {   # same_without_index NAME ARGS...
  local name="$1"; shift
  local a b
  a=$($TWOP --timeout 20 "$@" 2>&1 | sort); b=$($TWOP --timeout 20 --no-index "$@" 2>&1 | sort)
  if [ "$a" == "$b" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $name: index changes the answers"; fi
}
same_without_index idx-staff        --main db.staff
same_without_index idx-histogram    --main stats.histogram --input '[stats:a stats:b stats:a]'
same_without_index idx-fifty-six    --main doc.fifty-six
same_without_index idx-intersection --main sets.intersection --input '[{1 2} {2 3}]'
same_without_index idx-pairs-only   --main doc.pairs-only --input '{1 2 :x [1 2] [3 4] [5 6 7] {1}}'
check pairs-only     $'[1 2]\n[3 4]'                 --main doc.pairs-only --input '{1 2 :x [1 2] [3 4] [5 6 7] {1}}'

# ...and a lookup by a known key in a large map-like set examines one element.
big=$(mktemp)
echo "[5000 {$(seq 0 19999 | awk '{printf "[%d %d] %d ", $1, $1*2, $1}')}]" > "$big"
check lookup         '10000'                         --main doc.lookup --input-file "$big"
n=$($TWOP --main doc.lookup --stats --quiet --input-file "$big" 2>&1 >/dev/null | awk '/examined/ {print $2}')
if [ "$n" -le 2 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL lookup examined $n elements"; fi
n=$($TWOP --main doc.lookup --stats --quiet --no-index --input-file "$big" 2>&1 >/dev/null | awk '/examined/ {print $2}')
if [ "$n" -ge 20000 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL without the index, lookup examined only $n"; fi
rm -f "$big"

# Entries (doc/two.md §2): at most one entry per key in any set.
check get-entry      '"bar"'                          --main doc.get-entry --input '["foo" {("foo" "bar") 1 :x}]'
check get-missing    ''                               --main doc.get-entry --input '["nope" {("foo" "bar") 1 :x}]'
check each           $'("foo" "bar")\n1\n:x'          --main doc.each --input '{("foo" "bar") 1 :x}'
check parts          '["x" 1]'                        --main doc.parts --input '("x" 1)'
check conflict       ''                               --main doc.conflict
check agree          '{("a" 1)}'                      --main doc.agree
check dup-key-input  'error: the input must be a ground object (no variables, no two entries with one key)' --main doc.each --input '{("a" 1) ("a" 2)}'
entries=$(mktemp)
echo "[\"k5000\" {$(seq 0 19999 | awk '{printf "(\"k%d\" %d) %d ", $1, $1, $1}')}]" > "$entries"
check entry-lookup   '5000'                           --main doc.get-entry --input-file "$entries"
n=$($TWOP --main doc.get-entry --stats --quiet --input-file "$entries" 2>&1 >/dev/null | awk '/examined/ {print $2}')
if [ "$n" -le 2 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL entry lookup examined $n elements"; fi
rm -f "$entries"

# Quantifiers: one gives exactly one answer and any the answers of one arm,
# for every seed; max ranges over everything up to the limit.
any_lists=no
any_other=no
for s in 1 2 3 4 5 6 7 8; do
  n=$($TWOP --main patterns.one --seed $s | wc -l)
  if [ "$n" -eq 1 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL one (seed $s): $n answers"; fi
  out=$($TWOP --main patterns.any --seed $s | LC_ALL=C sort)
  case "$out" in
    $'[1 2]\n[1]\n[]') any_lists=yes; pass=$((pass+1));;
    'patterns:other') any_other=yes; pass=$((pass+1));;
    *) fail=$((fail+1)); echo "FAIL any (seed $s): $out";;
  esac
done
if [ "$any_lists" = yes ] && [ "$any_other" = yes ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL any ignores the seed"; fi
firsts=$(for s in 1 2 3 4 5 6 7 8 9 10 11 12; do $TWOP --main patterns.one --seed $s; done | sort -u | wc -l)
if [ "$firsts" -ge 2 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL one ignores the seed"; fi
check any-fallback   '3'                             --main patterns.any-fallback
check fold           '10'                            --main patterns.fold
check upto           $'0\n1\n2\n3\n4'               --main patterns.upto
check below          $'0\n1\n2\n3'                  --main patterns.below
check at-least-2     '[3 2 5]'                       --main lists.at-least-2 --input '[3 1 2 0 5]'
check min-u3         $'[5 5]\n[5 6]\n[5 7]\n[6 5]\n[7 5]'  --main patterns.min-set
check default-over   ''                              --main patterns.default-over
check wider          '18446744073709551616'          --main patterns.wider
check_count from-default 3                           --main patterns.from-default
check mul-factors    $'[1 12]\n[12 1]\n[2 6]\n[3 4]\n[4 3]\n[6 2]'  --main patterns.mul-set
check divmod         '[9 2]'                         --main patterns.divmod
check zero-product   '0'                             --main patterns.zero-product
check in-flounder    'error: in(…) was used before its set was known: bind it earlier in the program or the pattern'  --main doc.flounder
check in-later       '{1 2 3}'                       --main patterns.in-later
check in-get         $'1\n2\n3'                       --main patterns.in-get
check in-big         '5'                             --main doc.in-big
check plus-lists     ''                              --main patterns.plus-lists
check dot-numbers    '5'                             --main patterns.dot-numbers
check precedence     '10'                            --main patterns.precedence
check largest        '9'                             --main top.largest --input '[3 9 4 1]'
check top-two        '[9 4]'                         --main top.top-two --input '[3 9 4 1]'
check top-two-dup    '[9 9]'                         --main top.top-two --input '[3 9 4 9 1]'
check top-two-one    '[7]'                           --main top.top-two --input '[7]'
check_count max-big  5                               --main doc.max-big --first 5

# Strings are their own kind: never equal to lists, and char( bridges to numbers.
check str-not-list   ''                              --main doc.str-list
check char-get       '"A"'                           --main doc.char-get
check char-set       '[104 "i"]'                     --main doc.char-set
check unicode        '[955 "λx"]'                    --main doc.unicode
check str-index      '"apple"'                       --main doc.str-index
n=$($TWOP --main doc.str-index --stats --quiet 2>&1 >/dev/null | awk '/examined/ {print $2}')
if [ "$n" -le 1 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL string prefix lookup examined $n elements"; fi

# Effect words (doc/two.md §5.6): programs that read stdin and write stdout.
effect() {   # effect NAME EXPECTED STDIN ARGS...
  local name="$1" expected="$2" input="$3"; shift 3
  local got
  got=$(printf '%s' "$input" | $TWOP --timeout 20 "$@" 2>&1)
  if [ "$got" == "$expected" ]; then pass=$((pass+1)); else
    fail=$((fail+1)); echo "FAIL $name"; echo "  want: $expected"; echo "  got:  $got"; fi
}
effect hello      'hello, world'          ''                          --main hello!main
effect cat        $'héllo\nwörld'          $'héllo\nwörld\n'           --main cat!main
effect grep       $'apple pie\npineapple apple' $'apple pie\nbanana\npineapple apple\n' --main grep!main --input '"apple"'
printf 'one\ntwo\n' > test/two-lines.txt
effect nl         $'1  one\n2  two'        ''                          --main nl!main --input '"test/two-lines.txt"'
effect nl-missing 'nl: no-such-file: No such file or directory' '' --main nl!main --input '"no-such-file"'
got=$(printf '%s\n' '{"jsonrpc": "2.0", "method": "notifications/initialized"}' \
  '{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "add", "arguments": {"a": 2, "b": 40}}}' \
  | $TWOP --timeout 20 --main mcp!main)
if [ "$(echo "$got" | wc -l)" -eq 1 ] && echo "$got" | grep -q '"id": 3' && echo "$got" | grep -q '"text": "42"'; then
  pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL mcp: $got"; fi
got=$(printf '%s\n' 'not json' '{"jsonrpc": "2.0", "id": 7, "method": "nope"}' \
  | $TWOP --timeout 20 --main mcp!main)
if [ "$(echo "$got" | wc -l)" -eq 2 ] && echo "$got" | grep -q '"code": -32700' \
  && echo "$got" | grep '"id": 7' | grep -q '"code": -32601'; then
  pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL mcp errors: $got"; fi
n=$($TWOP --timeout 20 --main trace!main | sort -u | wc -l)
if [ "$n" -eq 6 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL trace: $n permutations"; fi
effect ambiguous  $'runtime error: this step has several answers inside an effect word; choose with one ( … ) or all ( … ): get "ab"  set ?\'a . ?\'b' '' --main effects!ambiguous
effect failed     $'error: effects.!fails failed; the last step that failed was:\n    set [std/io:ok]' '' --main effects!fails
effect any-arm    $'b' '' --main effects!case
got=$(timeout 20 $TWO test/pure-calls-effect.two --main pure-calls-effect.x 2>&1)
if [ "$got" == "error: the pure word pure-calls-effect.x calls the effect word std/io.!print; make it an effect word (!x)" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL pure calls effect: $got"; fi
got=$(timeout 20 $TWO test/effect-without-effect.two --main effect-without-effect!x 2>&1)
if [ "$got" == "error: the effect word effect-without-effect.!x calls no effect word; make it a pure word (.x)" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL effect without effect: $got"; fi

# The soft cut cannot see past a left arm that recurses forever.
if $TWOP --timeout 3 --main doc.loop --first 1 >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL loop: expected no answer"; else pass=$((pass+1)); fi

# Seeds change the order, never the answers.
a=$($TWOP --main app.main --seed 1 | head -1); b=$($TWOP --main app.main --seed 1 | head -1)
if [ "$a" == "$b" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL same seed, different order"; fi
firsts=$(for s in 1 2 3 4 5 6 7 8 9 10 11 12; do $TWOP --main app.main --seed $s | head -1; done | sort -u | wc -l)
if [ "$firsts" -ge 3 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL seeds: only $firsts distinct first answers"; fi

# The formatter is idempotent, and examples/ is already formatted
# (except patterns.two, a table of one-line programs).
for f in ../examples/*.two; do
  case "$f" in *patterns.two) continue;; esac
  if $TWO --fmt "$f" | cmp -s - "$f"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $f is not formatted"; fi
done

# The analyzer finds every trap we hit, and nothing in the examples
# (patterns.two deliberately contains four programs that fail).
out=$($TWO --check test/traps.two)
for w in softcut reuse loop flounder unbound twice kinds; do
  if echo "$out" | grep -q "^traps.$w:"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL --check misses traps.$w"; fi
done
for w in fine; do
  if echo "$out" | grep -q "^traps.$w:"; then fail=$((fail+1)); echo "FAIL --check wrongly flags traps.$w"; else pass=$((pass+1)); fi
done
n=$($TWO --check $(ls ../examples/*.two | grep -v patterns.two) | tail -1)
if [ "$n" == "0 warnings" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL --check on examples: $n"; fi

# modules: a file is a module, req loads and permits, paths from the root
M=test/modules
mod_check() {   # mod_check NAME EXPECTED ARGS...
  local name="$1" want="$2"; shift 2
  local got; got=$($TWO "$@" 2>&1)
  if [ "$got" == "$want" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL modules $name"; echo "  want: $want"; echo "  got:  $got"; fi
}
mod_check entry       '5'       $M/root.two --main .main
mod_check cycle       '101'     --root $M --main a.from-root
mod_check on-demand   'b/c:done' --root $M --main b/c.tag
mod_check qualified-kinds '[7 3]' "$M/kinds.two" --main .main

# Legacy variable separators are diagnosed by the lexer.
legacy=$(mktemp)
for kind in '?' '@k' 'mod/a@!k'; do
  printf '.x { get %s/x }\n' "$kind" > "$legacy"
  status=0
  got=$("$TWO" --fmt "$legacy" 2>&1) || status=$?
  if [[ $status -ne 0 && $got == "line 1: write ${kind}'x, not $kind/x" ]]; then
    pass=$((pass+1))
  else
    fail=$((fail+1))
    echo "FAIL legacy variable $kind: $got (status $status)"
  fi
done
rm -f "$legacy"

mod_check missing-req 'error: module missing-req uses a without requiring it: add req a' $M/missing-req.two --main .x
mod_check no-file     "error: no module nowhere: $M/nowhere.two does not exist" $M/no-file.two --main .x
mod_check wrapper     "$M/wrapper.two:1: a file is a module, so its declarations go at the top level: remove the wrapper wrapper { … }" $M/wrapper.two --main .x
mod_check slash       "$M/slash.two:2: paths start at the project root, so there is no leading /: /a.twice" $M/slash.two --main .x
mod_check std-no-req  'error: module std-no-req uses std/io without requiring it: add req std/io' $M/std-no-req.two --main '!x'
mod_check unknown     "error: no module zzz: $M/zzz.two does not exist" --root $M --main zzz.x

# character sets, and the old global names
got=$($TWO test/charset-old.two --main .x 2>&1)
if [ "$got" == "error: unknown set digit in module charset-old; the character sets live in modules now: std/ascii^digit or std/unicode^digit (with req)" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL old charset name: $got"; fi
got=$($TWO test/charset-bad.two --main .bad 2>&1)
if [ "$got" == "error: unknown set nope in module charset-bad" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL unknown charset: $got"; fi
# Locale collation can consider different Unicode code points equal.
n=$($TWO test/charsets.two --main .all --first 2000 | LC_ALL=C sort -u | wc -l)
if [ "$n" -eq 2000 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL std/unicode^char enumeration: $n distinct of 2000"; fi

# declared sets
got=$($TWO test/set-var.two --main .x 2>&1)
if [ "$got" == "error: the set set-var^bad has the variable ?'x; a set's pattern has none" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL set with a variable: $got"; fi
got=$($TWO test/set-old.two --main .x 2>&1)
if [ "$got" == "error: the set set-old^coin is declared as in({1 5 10 25}); a declaration gives the set itself, without in( )" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL set declared with in: $got"; fi
got=$($TWO test/set-not-set.two --main .x 2>&1)
if [ "$got" == "error: the set set-not-set^pair is declared as [1 2], which is not a set; for the set of everything that pattern builds write ^([1 2])" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL set that is not a set: $got"; fi
# a set written out is that set: three flavors chosen from two, 8 ways
got=$($TWO test/declared.two --main .triples | sort -u | wc -l)
if [ "$got" -eq 8 ] && [ "$($TWO test/declared.two --main .flavors)" == "{declared:pumpkin-spice declared:turtle}" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL a declared set written out: $got"; fi
got=$($TWO test/set-cycle.two --main .x 2>&1)
if echo "$got" | grep -q "refers to itself without consuming anything"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL set cycle: $got"; fi
if $TWO --fmt test/declared.two | cmp -s - test/declared.two; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL declared.two is not formatted"; fi
check set-tree       '[1 [2 [3 []]]]'                         --main declared.tree --input '[1 [2 [3 []]]]'
check set-tree-not   ''                                       --main declared.tree --input '[1 [2 [300]]]'
check set-user       '{("id" 1) ("name" "λx")}'               --main declared.user --input '{("id" 1) ("name" "λx")}'
check set-user-not   ''                                       --main declared.user --input '{("id" 1) ("name" "")}'

# encodings: write in each, read back, and the errors
edir=$(mktemp -d)
for e in utf8 latin1 utf16le utf16be ascii; do
  text='"héllo λ😀"'; [ $e = latin1 ] && text='"héllo"'; [ $e = ascii ] && text='"hello"'
  $TWO test/encodings.two --main '!write-in' --input "[\"$edir/$e.txt\" std/io:$e $text]"
  got=$($TWO test/encodings.two --main '!read-in' --input "[\"$edir/$e.txt\" std/io:$e]")
  if [ "$got" == "$text" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL encoding $e: $got"; fi
done
if [ "$(head -c 4 "$edir/utf16le.txt" | od -An -tx1 | tr -d ' ')" == "6800e900" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL utf16le bytes"; fi
got=$($TWO test/encodings.two --main '!write-in' --input "[\"$edir/bad.txt\" std/io:latin1 \"aλ\"]")
if [ "$got" == '[encodings:error "\"λ\" cannot be written in std/io:latin1"]' ] && [ ! -s "$edir/bad.txt" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL latin1 refuses λ: $got"; fi
got=$($TWO test/encodings.two --main '!read-in' --input "[\"$edir/latin1.txt\" std/io:ascii]")
if [ "$got" == '[encodings:error "the input is not ASCII"]' ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL ascii input: $got"; fi
got=$($TWO test/encodings.two --main '!read-in' --input "[\"$edir/latin1.txt\" std/io:utf8]")
if [ "$got" == '[encodings:error "the input is not valid UTF-8"]' ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL utf8 input: $got"; fi
rm -rf "$edir"

# vectors
check vec-add        '<5 7 9>'                                --main vectors.add
check vec-cat        '<4 6>'                                  --main vectors.cat
check vec-scale      '<2 4 6>'                                --main vectors.scale
check vec-sizes      ''                                       --main vectors.sizes
check vec-scalar     ''                                       --main vectors.scalar-plus
check_count vec-splits 20                                     --main vectors.splits --input '<3 4>'
check vec-divide     '<2 3>'                                  --main vectors.divide --input '<6 9>'
check vec-indivisible ''                                      --main vectors.divide --input '<6 10>'
check vec-factor     '3'                                      --main vectors.factor --input '<6 9>'
check vec-solve      '<4 5>'                                  --main vectors.solve --input '<5 7>'
check vec-widths     '<1 1>'                                  --main vectors.widths --input '<1 1>'
check vec-too-wide   ''                                       --main vectors.widths --input '<1 2>'
check vec-matrix     '<<11 22> <33 44>>'                      --main vectors.matrix
check vec-unscale    '<<1 2> <3 4>>'                          --main vectors.unscale --input '<<3 6> <9 12>>'
check vec-points     '{<1 2> <1 3>}'                          --main vectors.points
check vec-parts      '[1 2 3]'                                --main vectors.parts --input '<1 2 3>'
check vec-not-list   ''                                       --main vectors.parts --input '[1 2 3]'
got=$($TWO test/vectors.two --main .add --input '(1 2 3)' 2>&1)
if [ "$got" == "--input:1: ( ) holds one pattern (grouping) or two (an entry, (key value)); use <…> for a vector or […] for a list" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL three in parentheses: $got"; fi

# std/vec
vw() { $TWO test/vec-words.two --main ".$1" --input "$2" 2>&1 | tr '\n' ' ' | sed 's/ $//'; }
for t in "size|<1 2 3>|3" "at|[<5 6 7> 1]|6" "at|[<5 6 7> 3]|" "with|[<5 6 7> 0 9]|<9 6 7>" "dot|[<1 2 3> <4 5 6>]|32" "dot|[<1 2> <4 5 6>]|" \
         "cross|[<1 0 0> <0 1 0>]|<0 0 1>" "matmul|[<<1 2> <3 4>> <<5 6> <7 8>>]|<<19 22> <43 50>>" "matmul|[<<1 2> <3 4>> <1 1>]|<3 7>" \
         "matmul|[<<1 2 3>> <<1 2>>]|" "transpose|<<1 2 3> <4 5 6>>|<<1 4> <2 5> <3 6>>" "zeros|3|<0 0 0>" "identity|2|<<1 0> <0 1>>" \
         "from|[1 2 3]|<1 2 3>" "list|<1 2 3>|[1 2 3]" "rotate|<3 4>|<-4 3>" "norm2|<3 4>|25" "dot|[<9223372036854775807 2> <9223372036854775807 2>]|"; do
  IFS='|' read -r w i want <<< "$t"
  got=$(vw "$w" "$i")
  if [ "$got" == "$want" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL std/vec.$w $i: want '$want' got '$got'"; fi
done

got=$($TWO test/vec-no-req.two --main .x 2>&1)
if [ "$got" == "error: module vec-no-req uses std/vec without requiring it: add req std/vec" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL std/vec without req: $got"; fi

# floats
check flt-sum        '0.30000000000000004'                    --main floats.sum
check flt-sum32      '0.30000001192092896'                    --main floats.sum32
check flt-lit32      '0.10000000149011612'                    --main floats.lit32
check flt-absorbed   '1e+16'                                  --main floats.absorbed
check flt-order      '{-inf -1.0 -0.0 0.0 2.5 inf nan}'       --main floats.order
check flt-mixed      ''                                       --main floats.mixed
check flt-zeros      ''                                       --main floats.zeros
check flt-nan        'nan'                                    --main floats.nan
check flt-fits32     '1.5'                                    --main floats.fits32 --input 1.5
check flt-not-f32    ''                                       --main floats.fits32 --input 0.1
check flt-minus      $'1.9999999999999998\n2.0'               --main floats.minus --input 3.0
check flt-third      $'0.3333333333333333\n0.33333333333333337' --main floats.third --input 1.0
check flt-exact      '2.0'                                    --main floats.third --input 6.0
check flt-linear     '3.0'                                    --main floats.linear --input 7.0
check flt-saturate   '448.0'                                  --main floats.saturate
check_count flt-pairs8 331                                    --main floats.pairs8 --input 2.0
check_count flt-all8 255                                      --main floats.all8
check_count flt-e5m2 251                                      --main floats.all8e5m2
check flt-types      '[^f8 ^f8 ^f8e5m2 ^f16 ^f32 ^f64]'       --main floats.type8
check flt-pick       '^f64 minus {1.0}'                       --main floats.pick --input '[1.0 ^f64]'
check flt-pick-f32   '^f32 minus {1.0}'                       --main floats.pick --input '[1.0 ^f32]'
check flt-pick-f16   '^f16 minus {1.0}'                       --main floats.pick --input '[1.0 ^f16]'
check flt-pick-f8    '^f8 minus {1.0}'                        --main floats.pick --input '[1.0 ^f8e4m3]'
check flt-pick-e5m2  '^f8e5m2 minus {nan}'                    --main floats.pick --input '[nan ^f8e5m2]'
check flt-pick-removed ''                                    --main floats.pick-member --input '[1.0 ^f64 1.0]'
check flt-pick-other '2.0'                                   --main floats.pick-member --input '[1.0 ^f64 2.0]'
check flt-pick-removed32 ''                                  --main floats.pick-member --input '[1.0 ^f32 1.0]'
check flt-pick-other32 '2.0'                                 --main floats.pick-member --input '[1.0 ^f32 2.0]'
check flt-pick-outside ''                                    --main floats.pick --input '[1e300 ^f32]'
check flt-pick-inexact ''                                    --main floats.pick --input '[0.1 ^f32]'
check flt-pick-zero  '^f64 minus {0.0}'                       --main floats.pick --input '[0.0 ^f64]'
check flt-pick-negzero '^f64 minus {-0.0}'                    --main floats.pick --input '[-0.0 ^f64]'
check flt-pick-zero-removed ''                               --main floats.pick-member --input '[0.0 ^f64 0.0]'
check flt-pick-negzero-kept '-0.0'                            --main floats.pick-member --input '[0.0 ^f64 -0.0]'
check flt-pick-zero-kept '0.0'                                --main floats.pick-member --input '[-0.0 ^f64 0.0]'
check flt-pick-nan   '^f64 minus {nan}'                       --main floats.pick --input '[nan ^f64]'
check flt-pick-nan-removed ''                                --main floats.pick-member --input '[nan ^f64 nan]'
check flt-pick-twice '^f64 minus {1.0 2.0}'                   --main floats.pick-twice
check flt-pick-union $'^f64\n^f64 minus {1.0}'                --main floats.pick-union
check flt-pick-rejoin '^f64'                                  --main floats.pick-rejoin
check flt-pick-union-holes '^f64 minus {2.0}'                  --main floats.pick-union-holes

# Check the value and its exact exclusion together, without fixing the seed's
# answer order. The edge suite also compares the ordered output to OCaml.
record_pure flt-pick-variable --main floats.pick-variable --input '^f64' --first 3
if [[ ${TWO_RECORD_ONLY:-} != 1 ]]; then
  got=$($TWOP --timeout 20 --main floats.pick-variable --input '^f64' --first 3)
  if [[ $(printf '%s\n' "$got" | wc -l) == 3 ]] && printf '%s\n' "$got" |
    awk '$2 != "^f64" || $3 != "minus" || $4 != "{" substr($1, 2) "}]" {exit 1}
         seen[$1]++ {exit 1}'; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL flt-pick-variable: $got"
  fi
fi

check flt-vec        '<3.5 5.25>'                             --main floats.vec
check_count flt-vec-solve 4                                   --main floats.vec-solve --input '<3.0 5.0>'
check flt-div        '0.3333333333333333'                     --main floats.div --input '[1.0 3.0]'
check flt-div-zero   'inf'                                    --main floats.div --input '[1.0 0.0]'
check flt-lt         '[1.0 2.0]'                              --main floats.less --input '[1.0 2.0]'
check flt-lt-nan     ''                                       --main floats.less --input '[nan 1.0]'
check flt-floor      '-3'                                     --main floats.floor --input -2.5
check flt-floor-nan  ''                                       --main floats.floor --input nan
check flt-sqrt       '1.4142135623730951'                     --main floats.sqrt --input 2.0
check flt-parse      '325.0'                                  --main floats.parse --input '"3.25e2"'
check flt-parse-bad  ''                                       --main floats.parse --input '"abc"'
# check runs each case under the shared 20-second timeout.
check flt-parse-overflow inf --main floats.parse --input '"1e400"'
check flt-parse-underflow 0.0 --main floats.parse --input '"1e-400"'
check flt-parse-large inf --main floats.parse --input '"1e100000000"'
check flt-parse-max-int inf --main floats.parse --input '"1e4611686018427387903"'
check flt-parse-zero-max-int 0.0 --main floats.parse --input '"0e4611686018427387903"'
check flt-parse-beyond-int inf --main floats.parse --input '"1e99999999999999999999"'
check flt-parse-negative-overflow -inf --main floats.parse --input '"-1e99999999999999999999"'
check flt-parse-negative-underflow -0.0 --main floats.parse --input '"-1e-99999999999999999999"'
check flt-parse-zero-beyond-int 0.0 --main floats.parse --input '"0e99999999999999999999"'
check flt-parse-negative-zero -0.0 --main floats.parse --input '"-0e-99999999999999999999"'
check flt-parse-invalid-huge '' --main floats.parse --input '"1e99999999999999999999+"'
check flt-parse-leading-zeros 1.0 --main floats.parse --input '"0.001e+00000000000000000003"'
check flt-parse-max-finite 1.7976931348623157e+308 --main floats.parse --input '"1.7976931348623157e308"'
check flt-parse-above-max inf --main floats.parse --input '"1.8e308"'
check flt-parse-min-subnormal 5e-324 --main floats.parse --input '"5e-324"'
check flt-parse-below-half 0.0 --main floats.parse --input '"2e-324"'
check flt-parse-above-half 5e-324 --main floats.parse --input '"2.4703282292062328e-324"'
check flt-huge-literals '[inf -0.0 0.0]' --main floats.huge-literals
check flt-huge-widths '[inf -0.0 inf -448.0 -0.0]' --main floats.huge-widths
check flt-show       '"0.1"'                                  --main floats.show --input 0.1
check flt-bits       '4607182418800017408'                    --main floats.bits --input 1.0
check flt-from-int   '3.0'                                    --main floats.from-int --input 3
check flt-dot        '4.0'                                    --main floats.dot --input '[<1.5 2.0> <2.0 0.5>]'
check flt-rotate     '<-4.0 3.0>'                             --main floats.rotate --input '<3.0 4.0>'
if $TWO --fmt test/floats.two | cmp -s - test/floats.two; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL floats.two is not formatted"; fi

# std/os and std/proc: arguments, environment, exit status, running programs
os_check() {   # os_check NAME EXPECTED-OUTPUT EXPECTED-STATUS COMMAND...
  local name="$1" want="$2" status="$3"; shift 3
  local got; got=$("$@" 2>&1); local st=$?
  if [ "$got" == "$want" ] && [ "$st" == "$status" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $name (status $st)"; echo "  want: $want"; echo "  got:  $got"; fi
}

# Standard result unwrappers and definite drops of exception answers.
ok_check() {
  local label="$1" want="$2" status="$3" input="$4"
  record_pure "$module $label" --main "$module.ok" --input "$input"
  [[ ${TWO_RECORD_ONLY:-} == 1 ]] && return 0
  os_check "$module $label" "$want" "$status" $TWO --main "$module.ok" --input "$input"
}
for module in std/io std/fs std/net std/proc; do
  ok_check 'empty success' '[]' 0 "[$module:ok]"
  ok_check 'one value' '"payload"' 0 "[$module:ok \"payload\"]"
  ok_check 'several values' '[1 "two" [3]]' 0 "[$module:ok 1 \"two\" [3]]"
  ok_check 'exception' 'die: the reason' 1 "[$module:error \"the reason\"]"
  for other in end none; do
    ok_check "$other" '' 0 "[$module:$other]"
  done
  ok_check 'wrong tag' '' 0 '[std/os:ok 1]'
  ok_check 'wrong error shape' '' 0 "[$module:error 1 2]"
done
module=std/io
ok_check 'non-string reason' 'die: [1 2]' 1 '[std/io:error [1 2]]'
os_check 'write failure keeps reason' 'die: !write expects [handle string]' 1 $TWO test/exceptions.two --main '!throw'

expected_drops() {
  local word module effect
  while read -r word module effect; do
    printf '%s: the [%s:error why] answer of %s!%s is dropped here: handle it, or exe %s.ok\n    exe %s!%s\n' \
      "$word" "$module" "$module" "$effect" "$module" "$module" "$effect"
  done
}
expected=$(expected_drops <<'CASES'
exceptions.!all-arms std/io read
exceptions.!all-soft-arms std/io read
exceptions.!called std/net accept
exceptions.!fs std/fs info
exceptions.!proc std/proc run
exceptions.!sized std/io write
exceptions.!split std/io read-bytes
exceptions.!wrong-module std/io write
CASES
printf '8 warnings\n')
os_check 'definite exception drops' "$expected" 1 $TWO --check test/exceptions.two

warning=$(expected_drops <<'CASES'
effects.!fails std/io write
CASES
)
got=$($TWO --check test/effects.two 2>&1)
if [[ "$got" == *"$warning"$'\n2 warnings' ]]; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL direct std/io!write drop: $got"
fi

os_check proc-run    '[std/proc:ok 3 "from stdin\n" "err\n"]' 0 $TWO test/os.two --main '!run' --input '["sh" ["-c" "cat; echo err >&2; exit 3"] "from stdin\n"]'
os_check proc-args   '[std/proc:ok 0 "a b c\n" ""]' 0 $TWO test/os.two --main '!run' --input '["echo" ["a b" "c"] ""]'
os_check proc-missing '[std/proc:error "No such file or directory"]' 0 $TWO test/os.two --main '!run' --input '["two-no-such-program" [] ""]'
os_check proc-shape  '[std/proc:error "!run expects [program [arguments] input], all strings"]' 0 $TWO test/os.two --main '!run' --input '["echo" [1] ""]'
os_check os-args     $'["one" "two words" "-x" "--main"]\n[std/os:ok "yes"]\n[std/os:none]' 0 env TWO_TEST_VAR=yes $TWO test/os.two --main '!show' -- one "two words" -x --main
os_check os-exit     'bye' 7 $TWO test/os.two --main '!leave' --input 7
os_check os-exit-bad $'bye\nerror: std/os!exit takes a status from 0 to 255, not 300' 1 $TWO test/os.two --main '!leave' --input 300
C=../examples/cli.two
os_check cli-greet   'hello, ada' 0 $TWO $C --main '!main' -- greet ada
os_check cli-home    '/somewhere' 0 env HOME=/somewhere $TWO $C --main '!main' -- home
os_check cli-upper   'HELLO WORLD' 0 $TWO $C --main '!main' -- upper "hello world"
os_check cli-usage   'usage: cli (greet NAME | home | upper TEXT)' 2 $TWO $C --main '!main' -- nonsense
os_check cli-no-home 'HOME is not set' 1 env -u HOME $TWO $C --main '!main' -- home
os_check change-none 'no three coins make that' 0 $TWO ../examples/change.two --main '!main' -- 4
os_check change-usage 'usage: change AMOUNT' 2 $TWO ../examples/change.two --main '!main' -- x
got=$($TWO ../examples/change.two --main '!main' -- 31 | sort | tr '\n' ' ')
if [ "$got" == "1 + 25 + 5 1 + 5 + 25 25 + 1 + 5 25 + 5 + 1 5 + 1 + 25 5 + 25 + 1 " ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL change 31: $got"; fi
check change-15      '[5 5 5]'                                --main change.three-coins --input 15

# std/text and std/int
tw() { $TWO test/text.two --main ".$1" --input "$2" 2>&1 | tr '\n' ' ' | sed 's/ $//'; }
while IFS='|' read -r w i want; do
  [ -z "$w" ] && continue
  got=$(tw "$w" "$i")
  if [ "$got" == "$want" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL std/text $w $i: want '$want' got '$got'"; fi
done <<'CASES'
length|"héllo"|5
chars|"λx"|["λ" "x"]
split|["a,b,,c" ","]|["a" "b" "" "c"]
split|["abc" ""]|
join|[["a" "b" "c"] ", "]|"a, b, c"
lines|"one\r\ntwo\n\nthree\n"|["one" "two" "" "three"]
words|"  the quick\tbrown\n fox "|["the" "quick" "brown" "fox"]
trim|"  hi there \n"|"hi there"
trim-start|"  hi "|"hi "
trim-end|"  hi "|"  hi"
find|["hello" "ll"]|2
find|["hello" "z"]|
contains|["hello" "ell"]|["hello" "ell"]
starts|["hello" "he"]|["hello" "he"]
ends|["hello" "he"]|
replace|["a-b-c" "-" " + "]|"a + b + c"
upper|"héllo ω ß"|"HÉLLO Ω ß"
lower|"HÉLLO Ω"|"héllo ω"
repeat|["ab" 3]|"ababab"
reverse|"abc"|"cba"
at|["héllo" 1]|"é"
at|["hi" 5]|
slice|["hello" 1 3]|"el"
pad-start|["7" 3 "0"]|"007"
pad-end|["ab" 5 "."]|"ab..."
parse|"-42"|-42
parse|"4x"|
parse|""|
show|-42|"-42"
parse-base|["ff" 16]|255
parse-base|["102" 2]|
show-base|[255 16]|"ff"
show-base|[-5 2]|"-101"
show-base|[35 36]|"z"
config|"width = 80, depth=3 ,  name = 7"|{("depth" 3) ("name" 7) ("width" 80)}
CASES

# std/fs, std/path and std/time
os_check fs-tour $'[std/fs:ok]\n[std/fs:ok]\n[std/fs:ok]\n[std/fs:ok "héllo\\nmore\\n"]\n[std/fs:file 12]\n[std/fs:ok]\n[std/fs:ok ["b.txt"]]\n[std/fs:none]\nfiles:missing-file-is-an-error\nfiles:non-empty-directory-is-an-error\n[std/fs:ok]\n[std/fs:ok]\n[std/fs:ok]\n[std/fs:none]' 0 $TWO test/files.two --main '!tour'
os_check time-clock  'files:slept' 0 $TWO test/files.two --main '!clock'
check path-parts     '["/a/b" "report.final.txt" ".txt" "report.final"]' --main files.path-parts --input '"/a/b/report.final.txt"'
check time-date      '[2026 11 14 9 30 0 0]'                  --main files.date --input 1794648600000
check time-from-date '1794648600000'                          --main files.from-date --input '[2026 11 14 9 30 0 0]'
check time-leap      '1709164800000'                          --main files.from-date --input '[2024 2 29 0 0 0 0]'
check time-no-day    ''                                       --main files.from-date --input '[2023 2 30 0 0 0 0]'
check time-iso       '"2026-11-14T09:30:00.000Z"'             --main files.iso --input 1794648600000
check time-parse     '1794648600000'                          --main files.parse-iso --input '"2026-11-14T09:30:00Z"'
check time-parse-ms  '1794648600250'                          --main files.parse-iso --input '"2026-11-14T09:30:00.25Z"'
check time-parse-bad ''                                       --main files.parse-iso --input '"yesterday"'
check time-before-1970 '[1969 12 31 23 59 59 999]'            --main files.date --input -1

# bytes, std/bytes and std/bits
LC_ALL=C check 'bytes cuts' $'[x"" x"0102"]\n[x"01" x"02"]\n[x"0102" x""]' --main bytes.cuts --input 'x"0102"'
bw() { $TWO test/bytes.two --main ".$1" --input "$2" 2>&1 | sort | tr '\n' ' ' | sed 's/ $//'; }
while IFS='|' read -r w i want; do
  [ -z "$w" ] && continue
  got=$(bw "$w" "$i")
  if [ "$got" == "$want" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL bytes $w $i: want '$want' got '$got'"; fi
done <<'CASES'
header|x"44415441 0300 00100000 aabb"|[3 4096 x"aabb"]
header|x"4441544b 0300 00100000"|
write-header|[3 4096 x"aabb"]|x"44415441030000100000aabb"
strings|x"0002 6869 0000 0003 cebb21"|["hi" "" "λ!"]
strings|x"0005 6869"|
nibbles|x"a7"|[10 7]
same-bytes|x"070707"|[7 3]
is-byte|x"41"|x"41"
is-byte|x"4142"|
float|x"0000c03f"|[1.5 x"3ff8000000000000"]
text|x"68c3a9"|["hé" x"68e9" x"6800e900"]
text|x"ff"|
length|x"010203"|3
at|[x"0a0b0c" 1]|11
at|[x"0a" 1]|
slice|[x"0a0b0c0d" 1 3]|x"0b0c"
list|x"00ff"|[0 255]
from-list|[0 255 16]|x"00ff10"
from-list|[256]|
hex|x"00ff"|"00ff"
from-hex|"00FF"|x"00ff"
from-hex|"0g"|
and|[12 10]|8
or|[12 10]|14
xor|[12 10]|6
shl|[1 40]|1099511627776
shr|[256 4]|16
not|[5 8]|250
count|255|8
shl|[1 70]|
CASES
os_check bytes-tour $'[std/fs:ok]\n[std/fs:ok x"00ff1040e20100cebb"]\n[std/io:ok x"00"]\n[std/io:ok x"ff10"]\n[std/io:ok x"40e20100cebb"]\n[std/io:end]\n[std/io:ok]\n[std/io:error "text is written to a handle with a text encoding; this one was opened with std/io:bytes"]\n10\n[std/fs:ok]' 0 $TWO test/bytes.two --main '!tour'

check comment-pass 41 --main comments.pass --input 41
check comment-arm 42 --main comments.arm --input 42
check comment-kind 43 --main comments.kind --input 43

# All replay records have been emitted by this point.
if [[ ${TWO_RECORD_ONLY:-} == 1 && -n ${TWO_RECORD:-} ]]; then
  printf '\0' >> "$TWO_RECORD"
  rm -f "$COVER" "$SEEDS"
  exit 0
fi

# std/net: an echo server, and clients in Two and in Python
E=../examples/echo.two
srv=$(mktemp)
$TWO $E --main '!serve' -- 0 > "$srv" 2>&1 &
for i in $(seq 1 50); do grep -q listening "$srv" && break; sleep 0.1; done
PORT=$(sed -n 's/listening on //p' "$srv")
os_check net-echo    'HÉLLO OVER TCP' 0 $TWO $E --main '!send' -- "$PORT" "héllo over tcp"
os_check net-again   'SECOND CONNECTION' 0 $TWO $E --main '!send' -- "$PORT" "second connection"
got=$(python3 -c "
import socket, sys
port = int(sys.argv[1])
# three connections open at once, used out of order: each is its own job
conns = [socket.create_connection(('127.0.0.1', port)) for _ in range(3)]
files = [c.makefile('rw', encoding='utf-8') for c in conns]
for i in (2, 0, 1, 0, 2):
    files[i].write('from %d\n' % i); files[i].flush(); print(files[i].readline().strip())
" "$PORT" 2>&1 | tr '\n' ' ')
if [ "$got" == "FROM 2 FROM 0 FROM 1 FROM 0 FROM 2 " ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL net concurrent connections: $got"; fi
os_check net-quit    'QUIT' 0 $TWO $E --main '!send' -- "$PORT" quit
wait
os_check net-refused 'cannot connect: Connection refused' 1 $TWO $E --main '!send' -- "$PORT" "nobody home"
rm -f "$srv"

# jobs: mailboxes, endings, overlapping waits, deadlock, and the seeded scheduler
J=test/jobs.two
os_check job-mail    $'[jobs:result 144]\n[jobs:result 25]\n[std/job:ok jobs:stopped]\njobs:noise' 0 $TWO $J --main '!main'
os_check job-endings $'[std/job:died "out of ideas"]\n[std/job:failed "get 1  set 2"]\n[1 2]\n[std/job:ok [1 2]]' 0 $TWO $J --main '!endings'
os_check job-naps    'jobs:overlapped' 0 $TWO $J --main '!naps'
os_check job-stuck   'runtime error: every job is waiting for a message or for another job, so none can go on (a deadlock)' 1 $TWO $J --main '!stuck'
os_check job-copies  $'2\n[std/job:ok 2]\n1' 0 $TWO $J --main '!copies'
orders=$(for sd in 0 1 2 3 4 5 6 7 8 9 10 11; do $TWO $J --main '!race' --seed $sd | tr '\n' ' '; echo; done | sort -u | wc -l)
if [ "$orders" -ge 3 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL job schedules: only $orders distinct orders in 12 seeds"; fi
a=$($TWO $J --main '!race' --seed 3 | tr '\n' ' '); b=$($TWO $J --main '!race' --seed 3 | tr '\n' ' ')
if [ "$a" == "$b" ] && [ "$(echo $a | tr ' ' '\n' | sort | tr '\n' ' ')" == "1> 2> 3> <job <job <job jobs:done " ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL job schedule not reproducible: $a / $b"; fi
got=$($TWO test/job-in-pure.two --main .x 2>&1)
if [ "$got" == "error: the pure word job-in-pure.x calls the effect word job (starting a job is an effect); make it an effect word (!x)" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL job in a pure word: $got"; fi

# /// comments survive formatting, and don't change what a program does.
cdir=$(mktemp -d); c="$cdir/comments.two"
$TWO --fmt test/comments.two > "$c"
if $TWO --fmt "$c" | cmp -s - "$c" && cmp -s "$c" test/comments.two \
   && grep -Fxq '      /// "the last line of a block" ) }' "$c" \
   && [ "$($TWO "$c" --main comments.pick)" == "comments:two" ] && [ "$($TWO test/comments.two --main comments.inc --input 41)" == "42" ]; then
  pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL comments"; fi
removed='nop is gone: write /// p'
printf '.old { get 1 %s [] }\n' "${removed%% *}" > "$cdir/old.two"
os_check removed-control "line 1: $removed" 1 "$TWO" --fmt "$cdir/old.two"
os_check comment-analysis '0 warnings' 0 "$TWO" --check test/comments.two
rm -rf "$cdir"

# Number errors name the whole token; a width too large is a syntax error.
ndir=$(mktemp -d)
number_error() {   # number_error NAME SOURCE MESSAGE
  printf '.x\n{  get %s }\n' "$2" > "$ndir/bad.two"
  os_check "$1 run" "$ndir/bad.two:2: $3" 1 "$TWO" "$ndir/bad.two" --main bad.x
  os_check "$1 check" "$ndir/bad.two:2: $3" 2 "$TWO" --check "$ndir/bad.two"
  os_check "$1 fmt" "line 2: $3" 1 "$TWO" --fmt "$ndir/bad.two"
}
number_error malformed-negative '-12x' 'malformed number -12x'
number_error malformed-positive '12x' 'malformed number 12x'
number_error malformed-float '-1.5e-3abc' 'malformed number -1.5e-3abc'
printf '.x { get ^u16777216 }\n.y { get ^i16777216 }\n' > "$ndir/widest.two"
os_check widest-unsigned '^u16777216' 0 "$TWO" "$ndir/widest.two" --main widest.x
os_check widest-signed '^i16777216' 0 "$TWO" "$ndir/widest.two" --main widest.y
number_error wide-unsigned '^u16777217' 'width too large: ^u16777217 (at most ^u16777216)'
number_error wide-unsigned-huge '^u4611686018427387904' 'width too large: ^u4611686018427387904 (at most ^u16777216)'
number_error wide-signed '^i99999999999999999999' 'width too large: ^i99999999999999999999 (at most ^i16777216)'
rm -rf "$ndir"

# two.ton marks the project root and may name the entry word (§5.4).
case $TWO in */*) two_abs=$(realpath "$TWO") ;; *) two_abs=$TWO ;; esac
os_check ton-main '"ton"' 0 $TWO test/ton/mod/a.two
os_check ton-word '"ton"' 0 $TWO test/ton/mod/a.two --main .name
os_check ton-inside '"ton"' 0 bash -c 'cd test/ton/mod && exec "$0"' "$two_abs"
os_check ton-inside-file '"ton"' 0 bash -c 'cd test/ton/mod && exec "$0" a.two --main .name' "$two_abs"
os_check ton-check '0 warnings' 0 $TWO --check test/ton/mod/a.two
os_check ton-root-flag 'error: no module mod/b: test/ton/mod/mod/b.two does not exist' 1 $TWO test/ton/mod/a.two --root test/ton/mod --main .name
tdir=$(mktemp -d)
mkdir -p "$tdir/inner"
printf '{  (:main "nowhere.word")  }\n' > "$tdir/two.ton"
printf '{}\n' > "$tdir/inner/two.ton"
printf '.w\n{ get "inner" }\n' > "$tdir/inner/m.two"
os_check ton-nearest '"inner"' 0 $TWO "$tdir/inner/m.two" --main .w
ton_error() {   # ton_error NAME CONTENTS MESSAGE
  printf '%s\n' "$2" > "$tdir/inner/two.ton"
  os_check "$1 run" "error: $tdir/inner/two.ton$3" 1 $TWO "$tdir/inner/m.two" --main .w
  os_check "$1 check" "error: $tdir/inner/two.ton$3" 2 $TWO --check "$tdir/inner/m.two"
}
ton_error ton-unknown '{(:mian "m.w")}' ': unknown setting :mian (the settings are :ext and :main)'
ton_error ton-not-map '[(:main "m.w")]' ': expected a map of settings, such as {(:main "!main")}'
ton_error ton-not-entry '{:main}' ': expected a map of settings, such as {(:main "!main")}'
ton_error ton-qualified '{(m:main "m.w")}' ': expected a map of settings, such as {(:main "!main")}'
ton_error ton-ext '{(:ext "a.so")}' ': :ext takes a list of library paths, such as ["ext/window/window.so"]'
ton_error ton-main-word '{(:main 1)}' ': :main takes a word written as a string, such as "!main" or "app.main"'
ton_error ton-twice '{(:main "m.w") (:main "m.w")}' ': :main is set twice'
ton_error ton-syntax $'{\n(:main !w)}' ':2: expected a pattern'
rm -rf -- "${tdir:?}"

# the language server (two --lsp, editors/README.md): diagnostics, hover,
# definition, symbols and formatting over a session
got=$(timeout 60 python3 test/lsp.py ../examples "$TWO" 2>&1)
want="['definitionProvider', 'documentFormattingProvider', 'documentSymbolProvider', 'hoverProvider', 'textDocumentSync']
warnings: 5 clean: []
hover: \`lists.length\`: every \`(in out)\` it can have \`\`\`two {((?'a . []) ?'b^u32)} \`\`\`
doc hover: doc
pattern hover: [lists:tag .missing-word]
definition: 10
symbols: ['.reverse', '.length', '.at-least-2']
syntax error: [(3, 1, 'unexpected end of input')]
unknown word: [(1, 1, 'unknown word nope in module lists')]
format: .a|{ get 1 }|
other module: json.two True
two.ton root: []
two.ton definition: mod/b.two
shutdown: None"
if [ "$got" == "$want" ]; then
  pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL lsp:"; echo "$got"; fi
# two --fmt reads a pipe, as an editor's format command does
if [ "$(printf '.a   {get   1}\n' | $TWO --fmt /dev/stdin)" == $'.a\n{ get 1 }' ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL fmt from a pipe"; fi

# doc/patterns.md is generated from these runs and must be up to date.
if python3 ../doc/make_patterns.py --two "$TWO" --check; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL doc/patterns.md is stale"; fi

# effects: every recorded answer, and every run in test/cover.txt, is covered
cat test/cover.txt >> "$COVER"
grep -v -E '^(doc|effects|signed|lang|order|declared|vectors|floats|files|bytes|comments)[.!]' "$COVER" > "$COVER.ex"; grep -E '^(doc|effects|signed|lang|order|declared|vectors|floats|files|bytes|comments)[.!]' "$COVER" > "$COVER.t"
got=$( (timeout 120 $TWO --root ../examples ../examples/*.two --effects --cover "$COVER.ex" && timeout 120 $TWO --root test test/doc.two test/signed.two test/lang.two test/order.two test/declared.two test/vectors.two test/floats.two test/files.two test/bytes.two test/comments.two --effects --cover "$COVER.t") 2>&1)
cover_status=$?
rm -f "$COVER.ex" "$COVER.t"
if [ "$cover_status" -eq 0 ] && [ -z "$got" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL effects cover:"; echo "$got"; fi
rm -f "$COVER"

# the seed only orders (doc/two.md §7.4): every recorded run, every word of
# the pattern guide, and test/cover.txt give the same multiset of answers
# under other seeds and without the index. Words that choose with one or
# any are left out: choosing by the seed is their point (tested above).
grep -o '^  \.[a-z0-9-]*' ../examples/patterns.two | sed 's/^  \./patterns./; s/$/ []/' >> "$SEEDS"
cat test/cover.txt >> "$SEEDS"
# compiled programs (doc/two.md §5.8) give the same multiset too
compiled_dir=$(mktemp -d)
CEX=$compiled_dir/examples; CT=$compiled_dir/tests
"$TWOC" -o "$CEX" --root ../examples ../examples/*.two > "$compiled_dir/examples.log" 2>&1 || cat "$compiled_dir/examples.log" >&2
"$TWOC" -o "$CT" --root test test/doc.two test/signed.two test/lang.two test/order.two test/declared.two test/vectors.two test/floats.two test/files.two test/bytes.two test/comments.two > "$compiled_dir/tests.log" 2>&1 || cat "$compiled_dir/tests.log" >&2
diffs=""; cdiffs=""
while IFS= read -r line; do
  w=${line%% *}; i=${line#* }
  case "$w" in patterns.one|patterns.one-pick|patterns.any|patterns.any-fallback) continue;; esac
  mod=${w%%[.!]*}; if [ -f "test/$mod.two" ]; then cbin=$CT; else cbin=$CEX; fi
  cgot=$(o=$(timeout 10 "$cbin" --main "$w" --input "$i" 2>/dev/null) && echo "$o" | sort | md5sum || echo error)
  # a run that stops with an error means "error" (doc/two.md §6): which
  # answers came out before it, and which error, may depend on the seed
  outcome() { local o; o=$($TWOP --timeout 10 --main "$w" --input "$i" "$@" 2>/dev/null) && echo "$o" | sort | md5sum || echo error; }
  base=$(outcome)
  [ "$cgot" != "$base" ] && cdiffs="$cdiffs
  $w $i"
  for opt in "--seed 1" "--seed 2" "--seed 3" "--seed 12345" "--no-index"; do
    got=$(outcome $opt)
    [ "$got" != "$base" ] && diffs="$diffs
  $w $i ($opt)"
  done
done < "$SEEDS"
rm -f "$SEEDS"
if [ -z "$diffs" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL the seed changed the answers of:$diffs"; fi
if [ -x "$CEX" ] && [ -x "$CT" ] && [ -z "$cdiffs" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL compiled and interpreted answers differ for:$cdiffs"; fi
# a compiled program runs its effect words, and takes its arguments
got=$("$CEX" --main 'change!main' -- 31 | sort | tr '\n' ' ')
want=$($TWO ../examples/change.two --main '!main' -- 31 | sort | tr '\n' ' ')
if [ -n "$got" ] && [ "$got" == "$want" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL compiled change: $got"; fi
# words with one answer per step are compiled to plain functions
code=$("$TWO" --compile --root ../examples ../examples/lists.two ../examples/json.two)
if [[ $zig_runtime == yes ]]; then
  length_marker='\.name = "lists.length", \.function ='
  ws_marker='\.name = "json.ws", \.function ='
else
  length_marker='Eval.register "lists.length" (fun'
  ws_marker='Eval.register "json.ws" (fun'
fi
if grep -q "$length_marker" <<<"$code" && grep -q "$ws_marker" <<<"$code"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL lists.length or json.ws was not compiled to a function"; fi
# the whole of json.decode's path is plain functions: its catch-all arms
# are shown not to overlap the others, and its sums are solved
rep=$("$TWO" --compile-report ../examples/json.two)
ok=yes; for w in decode value string number digit negate ws object members array elements escape quote; do
  echo "$rep" | grep -q "^json\.$w  *function" || { ok=no; echo "FAIL json.$w is not a function"; }; done
if [ $ok = yes ] && echo "$rep" | grep -q '^json\.encode  *stream  *arms that can both match'; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL compile report"; fi
# one ( set {x} \. rest ) compiled: a fold is a function, and the seed
# still picks, every element in turn
rep=$("$TWO" --compile-report ../examples/sets.two)
got=$(for s in 1 2 3 4 5 6 7 8 9 10 11 12; do "$CEX" --main patterns.one-pick --seed $s; done | sort -u | wc -l)
if echo "$rep" | grep -q '^sets\.sum-once  *function' && [ "$got" -eq 3 ] && [ "$("$CEX" --main sets.sum-once --input '{1 2 3}')" == "6" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL compiled one over a set: $got"; fi
if [[ $zig_runtime == yes ]]; then
  got=$("$CEX" --main std/io.ok --input '[std/io:error "released"]' --stats 2>&1)
  status=$?
  if [[ $status == 1 ]] && grep -Fxq 'die: released' <<<"$got" && grep -Fxq 'heap.live 0' <<<"$got"; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL compiled std/io.ok exception cleanup: $got"
  fi
fi
rm -rf -- "$compiled_dir"
effects=$(timeout 60 $TWO --root ../examples ../examples/*.two --effects 2>&1)
effect_of() { echo "$effects" | awk -v w="$1" '$0 == w {on=1; next} /^[^ ]/ {on=0} on' | sed 's/^ *//' | tr '\n' ' ' | sed 's/ $//'; }
check_effect() {   # check_effect WORD EXPECTED
  local got; got=$(effect_of "$1")
  if [ "$got" == "$2" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL effect $1"; echo "  want: $2"; echo "  got:  $got"; fi
}
check_effect lists.member  $'{([?\'a (?\'b . [])] ?\'a)}'
check_effect json.decode  $'{((?\'a . "") [json:error ?\'b ?\'c]) ((?\'a . "") [json:ok ?\'b])}'
check_effect json.digits  $'{(?\'a^i7 char(?\'a + 48)) (min(?\'a 10) in(^("" . many(in({"0" "1" "2" "3" "4" "5" "6" "7" "8" "9"})))))}'
check_effect patterns.set-set  $'{(?\'a in(^([] . many([in({1 2})]))))}'
check_effect json.negate  $'{([json:error ?\'a ?\'b] [json:error ?\'a ?\'b]) ([json:ok ?\'a ?\'b] [json:ok ?\'c^i64 ?\'b])}'
check_effect mcp.reply    $'{((?\'a . "") (?\'b . "\\n"))}'
check_effect db.staff     $'{(?\'a ["ada" db:math]) (?\'a ["grace" db:navy])}'
check_effect json.decoded-value $'{((?\'a . "") in(json^value))}'
effects_t=$(timeout 60 $TWO --root test test/vectors.two --effects 2>&1)
got=$(echo "$effects_t" | awk '$0 == "vectors.parts" {on=1; next} /^[^ ]/ {on=0} on' | sed 's/^ *//')
if [ "$got" == "{(<?'a ?'b ?'c> [?'a ?'b ?'c])}" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL effect vectors.parts: $got"; fi
if echo "$effects" | grep -q "did not settle"; then fail=$((fail+1)); echo "FAIL effects did not settle"; else pass=$((pass+1)); fi

# Dynamic loading belongs to Zig. Keep the shared check count the same.
if [[ $(uname -s) == Linux && $zig_runtime == yes ]]; then
  ext_dir=$(dirname "$TWO")/../lib
  ../zig/test/ext.sh "$TWO" "$ext_dir"/libtwo_test_{native,no_entry,wrong_abi,std_clash,bad_word}.so || exit 1
fi

if [[ -n ${TWO_RECORD:-} ]]; then printf '\0' >> "$TWO_RECORD"; fi
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
