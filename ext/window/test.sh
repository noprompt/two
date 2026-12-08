#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
two=${TWO:-../../zig/zig-out/bin/two}
library="$PWD/zig-out/lib/libtwo_window.so"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

cat >"$tmp/smoke.two" <<'TWO'
req gfx/window
req std/io

!main
{  get [32 24]
   exe gfx/window!open
   (  set [gfx/window:error ?/why] die ?/why
   ;  set ?/win
      get [?/win 34 105 185]
      exe gfx/window!clear
      set gfx/window:ok
      get ?/win
      exe gfx/window!present
      set gfx/window:ok
      get ?/win
      exe gfx/window!poll
      set gfx/window:open
      get ?/win
      exe gfx/window!close
      set gfx/window:ok
      get ?/win
      exe gfx/window!close
      set gfx/window:ok
      get "window smoke passed"
      exe std/io!print ) }
TWO

if ! SDL_VIDEODRIVER="${WINDOW_TEST_DRIVER:-dummy}" timeout 15 "$two" --ext "$library" \
    "$tmp/smoke.two" --main '!main' --stats >"$tmp/out" 2>"$tmp/err"; then
    cat "$tmp/out" "$tmp/err" >&2
    exit 1
fi
grep -Fx '"window smoke passed"' "$tmp/out"
grep -Fx 'heap.live 0' "$tmp/err"

# SDL turns SIGTERM into a quit event. Reaching normal teardown verifies
# the example's close-request loop even with the dummy video driver.
SDL_VIDEODRIVER="${WINDOW_TEST_DRIVER:-dummy}" SDL_NO_SIGNAL_HANDLERS=0 \
    timeout --preserve-status --kill-after=5 1 "$two" --ext "$library" \
    ../../examples/graphics/window.two --main '!main' --stats 2>"$tmp/err" ||
    { cat "$tmp/err" >&2; exit 1; }
grep -Fxq 'heap.live 0' "$tmp/err"
echo 'Window example handled the SDL quit event'
