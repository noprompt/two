#!/usr/bin/env bash
set -euo pipefail

grammar=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$grammar/../.." && pwd)
two="$repo/interp/_build/default/bin/main.exe"

if [[ ! -x $two ]]; then
  (cd "$repo/interp" && dune build)
fi

scratch=$(mktemp -d "$repo/interp/_build/two-corpus.XXXXXX")
trap 'rm -r -- "$scratch"' EXIT
tree-sitter build "$grammar" -o "$scratch/two.so"
printf '{"parser-directories":["."]}' > "$scratch/config.json"

accepted=()
rejected=0
while IFS= read -r -d '' file; do
  if "$two" --fmt "$file" >/dev/null 2>"$scratch/oracle-error"; then
    accepted+=("$file")
  else
    status=$?
    if [[ $status != 1 ]] || ! grep -q '^line [0-9][0-9]*: ' "$scratch/oracle-error"; then
      cat "$scratch/oracle-error" >&2
      printf 'OCaml formatter failed unexpectedly on %s (exit %s)\n' "$file" "$status" >&2
      exit 1
    fi
    printf 'OCaml rejects %s (%s)\n' "${file#"$repo/"}" "$(cat "$scratch/oracle-error")"
    rejected=$((rejected + 1))
  fi
done < <(find "$repo/examples" "$repo/interp/test" -type f -name '*.two' -print0 | sort -z)

if (( ${#accepted[@]} == 0 )); then
  printf 'Corpus has no OCaml-accepted files\n' >&2
  exit 1
fi

# The CLI exits nonzero for ERROR and MISSING nodes.
tree-sitter parse --config-path "$scratch/config.json" --quiet \
  --lib-path "$scratch/two.so" --lang-name two -- "${accepted[@]}"
printf 'Tree-sitter passed all %s OCaml-accepted files (%s OCaml syntax rejections)\n' \
  "${#accepted[@]}" "$rejected"
