#!/usr/bin/env bash
# Compare pure evaluation with OCaml, preserving answer multiplicities.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
compiled=no
if [[ ${1:-} == --compiled ]]; then compiled=yes; shift; fi
case "${1:-}" in
    "") (cd interp && dune build); (cd zig && zig build) ;;
    --no-build) ;;
    *) echo "usage: $0 [--no-build]" >&2; exit 2 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
# The replay manifest contains the actual command arguments.
TWO="$root/interp/_build/default/bin/main.exe" TWO_RECORD="$tmp/runs" TWO_RECORD_ONLY=1 \
    interp/test/run.sh --no-build >"$tmp/suite.log" 2>&1 || { cat "$tmp/suite.log" >&2; exit 1; }
if [[ ! -s "$tmp/runs" ]]; then
    cat "$tmp/suite.log" >&2
    exit 1
fi
python3 - "$root" "$tmp/runs" "$compiled" <<'PY'
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import runpy
import shlex
import shutil
import subprocess
import sys

root, manifest = map(Path, sys.argv[1:3])
compiled = sys.argv[3] == "yes"
interp = root / "interp"
ref = interp / "_build/default/bin/main.exe"
zig = root / "zig/zig-out/bin/two"
records = manifest.read_bytes()
if not records.endswith(b"\0\0"):
    sys.exit("The shared suite did not finish recording its pure runs")
fields = iter(records[:-2].decode().split("\0"))
groups = {"run.sh": [], "cover.txt": [], "pattern guide": []}
for label in fields:
    count = int(next(fields))
    groups["run.sh"].append((label, [next(fields) for _ in range(count)]))
skipped = []
for line in (interp / "test/cover.txt").read_text().splitlines():
    word, _, argument = line.partition(" ")
    if not word or word.startswith("#"):
        continue
    if "!" in word:
        skipped.append(word)
    else:
        groups["cover.txt"].append((word, ["--main", word, "--input", argument]))
guide = runpy.run_path(str(root / "doc/make_patterns.py"))
for _, _, words in guide["SECTIONS"]:
    for word in words:
        groups["pattern guide"].append((word, [str(guide["SRC"]), "--main", "patterns." + word]))


def run(binary, args):
    try:
        result = subprocess.run([binary, *args], cwd=interp, capture_output=True, timeout=15)
    except subprocess.TimeoutExpired:
        return "timeout", Counter(), b""
    return result.returncode, Counter(result.stdout.splitlines()), result.stderr


projects = {}
if compiled:
    accepted = rejected = unavailable = 0
    example_root = root / "examples"
    test_root = interp / "test"
    module_root = test_root / "modules"
    for project in (example_root, test_root, module_root):
        paths = []
        for source in sorted(project.rglob("*.two")):
            if project == test_root and source.is_relative_to(module_root):
                continue
            options = ["--compile-report", "--root", str(project), str(source)]
            reference = subprocess.run([ref, *options], cwd=interp, capture_output=True)
            candidate = subprocess.run([zig, *options], cwd=interp, capture_output=True)
            if (reference.returncode == 0) != (candidate.returncode == 0):
                sys.exit(f"Compile acceptance differs for {source}: "
                         f"OCaml {reference.stderr!r}, Zig {candidate.stderr!r}")
            if reference.returncode == 0:
                if project == example_root and reference.stdout != candidate.stdout:
                    sys.exit(f"Compile report differs for {source}:\n"
                             f"OCaml:\n{reference.stdout.decode()}Zig:\n{candidate.stdout.decode()}")
                paths.append(source)
                accepted += 1
            elif source.relative_to(root).as_posix() != "examples/graphics/window.two":
                rejected += 1
        executable = manifest.parent / f"compiled-{project.name}"
        subprocess.run([root / "zig/twoc", "-o", executable, "--root", project, *paths],
                       cwd=interp, env={**os.environ, "TWO": str(zig)}, check=True)
        projects[project.resolve()] = executable

    # Cross the direct tail-call budget, exercising both outcomes of the
    # saved soft cut, duplicate answers, and a destructured list call.
    recursion = root / "zig/test/compile-recursion.two"
    executable = manifest.parent / "compiled-recursion"
    subprocess.run([root / "zig/twoc", "-o", executable, recursion],
                   cwd=interp, env={**os.environ, "TWO": str(zig)}, check=True)
    long_prefix = "[1 " + "1 " * 89
    for word, arg in (
        ("walk", long_prefix + "7 0]"),
        ("walk", long_prefix + "2]"),
        ("duplicates", long_prefix + "7 0]"),
        ("fused", "7"),
        ("fused", "8"),
        ("scope", "8"),
    ):
        options = ["--main", f"compile-recursion.{word}", "--input", arg]
        ref_status, ref_answers, ref_err = run(ref, [recursion, *options])
        status, answers, err = run(executable, [*options, "--stats"])
        if ref_status or status or answers != ref_answers or b"heap.live 0" not in err.splitlines():
            sys.exit(f"Compiled recursion check failed for {word} on {arg}: "
                     f"OCaml {(ref_status, ref_answers, ref_err)!r}, Zig {(status, answers, err)!r}")
    print("Compiled recursion checks matched OCaml and released all values.")

    # The graphics example has no OCaml implementation of its extension.
    # Build it separately when the SDL3 development files are available.
    if (sys.platform == "linux" and shutil.which("pkg-config") and shutil.which("cc")
            and subprocess.run(["pkg-config", "--exists", "sdl3"]).returncode == 0):
        window = root / "ext/window/window.c"
        library = manifest.parent / "window.so"
        flags = shlex.split(subprocess.check_output(
            ["pkg-config", "--cflags", "--libs", "sdl3"], text=True))
        subprocess.run(["cc", "-shared", "-fPIC", "-I", root / "zig/include",
                        "-o", library, window, *flags], check=True)
        executable = manifest.parent / "compiled-window"
        subprocess.run([root / "zig/twoc", "-o", executable, "--root", example_root,
                        example_root / "graphics/window.two", "--ext", library,
                        "--main", "graphics/window!main"],
                       cwd=interp, env={**os.environ, "TWO": str(zig)}, check=True)
        result = subprocess.run(
            ["timeout", "--preserve-status", "--kill-after=5", "1", executable,
             "--ext", library, "--stats"], capture_output=True,
            env={**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_NO_SIGNAL_HANDLERS": "0"},
        )
        if result.returncode or b"heap.live 0" not in result.stderr.splitlines():
            sys.exit(f"Compiled SDL window cleanup failed: {result.returncode}, {result.stderr!r}")
        print("Compiled SDL window handled quit and released its handles.")
        accepted += 1
    else:
        unavailable += 1
    print(f"Source compilation: {accepted} built, {rejected} rejected by both, "
          f"{unavailable} requires the window extension")


def compiled_run(args):
    # The project is embedded. Forward run options, qualifying relative
    # entry names by the first source if the original command named one.
    project = None
    main = None
    files = []
    options = []
    operands = {"--root", "--main", "--input", "--input-file", "--seed", "--first", "--ext"}
    iterator = iter(args)
    for arg in iterator:
        if arg == "--":
            options.extend([arg, *iterator])
            break
        if arg in operands:
            operand = next(iterator)
            if arg == "--root":
                project = (interp / operand).resolve()
            elif arg == "--main":
                main = operand
            else:
                options.extend([arg, operand])
        elif arg.startswith("-"):
            options.append(arg)
        else:
            files.append((interp / arg).resolve())
    if project not in projects:
        sys.exit(f"No compiled executable for {project} ({args})")
    if main.startswith((".", "!")):
        module = files[0].relative_to(project).with_suffix("").as_posix()
        main = module + main
    return run(projects[project], ["--main", main, *options])


def compare(item):
    label, args = item
    if "--root" not in args:
        word = args[args.index("--main") + 1]
        module = word.split(".", 1)[0]
        project = interp / "test" if (interp / "test" / (module + ".two")).is_file() else root / "examples"
        args = ["--root", str(project), *args]
    expected = run(ref, args)
    actual = compiled_run(args) if compiled else run(zig, args)
    if expected == actual and isinstance(expected[0], int) and expected[0] >= 0:
        return None
    missing = list((expected[1] - actual[1]).items())[:3]
    extra = list((actual[1] - expected[1]).items())[:3]
    return (f"{label} (OCaml status {expected[0]}, Zig status {actual[0]})\n"
            f"  missing {missing}, extra {extra}\n"
            f"  OCaml stderr {expected[2][:200]!r}, Zig stderr {actual[2][:200]!r}")


print("Outside comparison: effect entries, jobs, networking, diagnostics tools, and guide freshness.")
if compiled:
    print("Comparing compiled Zig executables against the OCaml interpreter.")
if skipped:
    print("Effect entries skipped from cover.txt:", ", ".join(skipped))
total = failures = 0
with ThreadPoolExecutor(max_workers=4) as pool:
    for group, items in groups.items():
        mismatches = 0
        for failure in pool.map(compare, items):
            if failure:
                print(f"FAIL {group}: {failure}")
                mismatches += 1
        print(f"{group}: {len(items) - mismatches}/{len(items)} matched")
        total += len(items)
        failures += mismatches
mode = "Compiled program" if compiled else "Pure evaluation"
print(f"{mode} comparison: {total - failures}/{total} matched, {failures} mismatches")
sys.exit(bool(failures))
PY
