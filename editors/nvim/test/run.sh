#!/usr/bin/env bash
set -euo pipefail

plugin=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$plugin/../.." && pwd)
# Use the runtime on PATH when supplied. Otherwise use the checkout's oracle.
two=$(type -P two || true)
if [[ -z $two ]]; then
  two="$repo/interp/_build/default/bin/main.exe"
  if [[ ! -x $two ]]; then
    (cd "$repo/interp" && dune build)
  fi
fi
two=$(realpath "$two")

scratch=$(mktemp -d "$repo/interp/_build/two-nvim.XXXXXX")
trap 'rm -r -- "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/runtime/parser"
ln -s "$two" "$scratch/bin/two"
grammar="$repo/editors/tree-sitter-two"
"${CC:-cc}" -O2 -fPIC -shared -I "$grammar/src" \
  "$grammar/src/parser.c" -o "$scratch/runtime/parser/two.so"

export PATH="$scratch/bin:$PATH"
export XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data"
export XDG_STATE_HOME="$scratch/state" XDG_CACHE_HOME="$scratch/cache"
export XDG_CONFIG_DIRS="$scratch/config-dirs" XDG_DATA_DIRS="$scratch/data-dirs"
export NVIM_LOG_FILE="$scratch/nvim.log"
export TWO_TEST_REPO="$repo" TWO_TEST_TMP="$scratch"

cd "$repo"
"${NVIM:-/usr/bin/nvim}" --headless -u NONE -i NONE -l "$plugin/test/fallback.lua"
"${NVIM:-/usr/bin/nvim}" --headless -u NONE -i NONE -l "$plugin/test/integration.lua"
