#!/usr/bin/env bash
# Build the replay projects and compare compiled pure runs with OCaml.
set -euo pipefail
exec "$(dirname "$0")/eval.sh" --compiled "$@"
