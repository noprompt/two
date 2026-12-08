# SDL3 window extension

Build on Linux with a C compiler, Make, pkg-config and SDL3 development
files (Arch Linux package `sdl3`). From the repository root:

```sh
(cd zig && zig build)
make -C ext/window
zig/zig-out/bin/two --ext ext/window/zig-out/lib/libtwo_window.so \
    examples/graphics/window.two --main '!main'
```

Close the window using the window manager. The example polls from the
running Two job and sleeps between frames.

Use `req gfx/window`. The extension supports one open window at a time.

| Word | Input | Answer |
|---|---|---|
| `gfx/window!open` | `[width height]`, positive integers | Window handle |
| `gfx/window!clear` | `[handle red green blue]`, channels from 0 through 255 | `gfx/window:ok` |
| `gfx/window!present` | Window handle | `gfx/window:ok` |
| `gfx/window!poll` | Window handle | `gfx/window:open` or `gfx/window:close-requested` |
| `gfx/window!close` | Window handle | `gfx/window:ok` |

Invalid input fails. SDL failures and attempts to open a second window
give `[gfx/window:error "reason"]`. A close request stays pending until
the window closes. Explicit close is idempotent, and releasing the last
reference also closes the window.

`make -C ext/window check` uses SDL's dummy video driver to open, clear,
present, poll and close a window without a display. It also sends the
example a signal that SDL translates into a quit event. To exercise the
same smoke test under X11, run
`xvfb-run -a env WINDOW_TEST_DRIVER=x11 make -C ext/window check`.
