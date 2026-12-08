"""Measure one process at a time with Linux wait4 peak RSS."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile

ROOT = Path.cwd()
ZIG = ROOT / "zig"
OCAML = ROOT / "interp"
WORK = ZIG / "bench/work.two"
EXAMPLES = ROOT / "examples"


def inputs(directory, scratch):
    def write(name, text):
        path = directory / name
        temporary = scratch / name
        temporary.write_text(text, encoding="utf-8")
        temporary.replace(path)
        return str(path)

    def obj(name, text):
        return ["--input-file", write(name, text)]

    def listed(n, left="[", right="]"):
        return left + " ".join(str(i) for i in range(n)) + right

    data = list(range(250))
    return [
        ("startup", WORK, ".startup", [], None),
        ("literal", WORK, ".startup", obj("literal", "[0 " + "1 " * 99999 + "]"), None),
        ("json-decode", EXAMPLES / "json.two", ".decode",
         obj("json.input", json.dumps(json.dumps(data))), None),
        ("json-encode", EXAMPLES / "json.two", ".encode",
         obj("json.value", listed(len(data))), None),
        ("lists", EXAMPLES / "lists.two", ".reverse", obj("list", listed(500)), None),
        ("sets", EXAMPLES / "sets.two", ".permutations",
         ["--input", listed(6, "{", "}")], None),
        ("partition", EXAMPLES / "sets.two", ".powerset",
         ["--input", listed(13, "{", "}")], None),
        ("grep-lines", EXAMPLES / "grep.two", "!main", ["--input", '"hit"'],
         write("grep.input", "a hit\na miss\n" * 2000)),
        ("guide-many", EXAMPLES / "patterns.two", ".many-period", [], None),
        ("guide-float", EXAMPLES / "patterns.two", ".flt-linear", [], None),
        ("guide-fold", EXAMPLES / "patterns.two", ".fold", [], None),
        ("tail", WORK, ".tail", obj("tail", "[0 " + "1 " * 2000 + "]"), None),
        ("deep", WORK, ".depth", obj("deep", "[0 " + "1 " * 1000 + "]"), None),
        ("wide-first", WORK, ".wide", ["--input", "1000000000000", "--first", "1000"], None),
        ("arithmetic", WORK, ".arithmetic", ["--input", "[2000 0]"], None),
        ("jobs", ZIG / "bench/mail.two", "!main", ["--input", "10000"], None),
    ]


def run(timer, command, stdin, output=os.devnull):
    with open(stdin or os.devnull, "rb") as source:
        sample = subprocess.check_output([timer, output, *command], stdin=source)
    elapsed, peak = map(float, sample.split())
    return elapsed, peak / 1024


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--build", choices=["all", "none"], default="all")
    parser.add_argument("--directory", type=Path, default=ZIG / ".zig-cache/bench/current")
    parser.add_argument("--backend", nargs="+", choices=["oi", "zi", "oc", "zc"],
                        default=["oi", "zi", "oc", "zc"])
    parser.add_argument("--case", nargs="+")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    directory = args.directory.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="measure-", dir=directory) as scratch:
        measure(parser, args, directory, Path(scratch))


def measure(parser, args, directory, scratch):
    timer = scratch / "time"
    subprocess.run(["cc", "-O2", ZIG / "bench/time.c", "-o", timer], check=True)
    oi = os.environ.get("OCAML_TWO", str(OCAML / "_build/default/bin/main.exe"))
    zi = os.environ.get("ZIG_TWO", str(directory / "bin/two"))
    if args.build == "all":
        if not os.environ.get("OCAML_TWO") and any(b.startswith("o") for b in args.backend):
            subprocess.run(["dune", "build"], cwd=OCAML, check=True, stdout=2)
        if not os.environ.get("ZIG_TWO") and any(b.startswith("z") for b in args.backend):
            subprocess.run(["zig", "build", "-Doptimize=ReleaseFast", "--prefix", directory],
                           cwd=ZIG, check=True, stdout=2)
    cases = [case for case in inputs(directory, scratch) if not args.case or case[0] in args.case]
    if args.case and set(args.case) - {case[0] for case in cases}:
        parser.error("unknown benchmark case")
    projects = {
        "examples": sorted({file for _, file, _, _, _ in cases if file.parent == EXAMPLES}),
        "workloads": sorted({file for _, file, _, _, _ in cases if file.parent != EXAMPLES}),
    }
    executables = {}
    for backend, compiler, binary in (
        ("oc", os.environ.get("OCAML_TWOC", str(OCAML / "twoc")), oi),
        ("zc", os.environ.get("ZIG_TWOC", str(ZIG / "twoc")), zi),
    ):
        if backend not in args.backend:
            continue
        for project, files in projects.items():
            if not files:
                continue
            executable = directory / f"bench_{backend}_{project}"
            if args.build == "all":
                subprocess.run([compiler, "-o", executable, *files], check=True, stdout=2,
                               env=dict(os.environ, TWO=binary, TWO_OPTIMIZE="ReleaseFast"))
            executables[backend, project] = str(executable)

    print("case\tbackend\twall_ms\tpeak_mib", flush=True)
    for name, file, entry, options, stdin in cases:
        source = [str(file), "--main", entry]
        commands = {"oi": [oi, *source], "zi": [zi, *source]}
        project = "examples" if file.parent == EXAMPLES else "workloads"
        for backend in ("oc", "zc"):
            if backend in args.backend:
                commands[backend] = [executables[backend, project], "--main", file.stem + entry]
        expected = None
        for backend in args.backend:
            command = commands[backend] + options
            output = scratch / "answers"
            run(timer, command, stdin, output)
            answers = output.read_bytes().splitlines()
            if name == "wide-first":
                # A cut-off search can choose different members of the same
                # answer set. Check the equation and cardinality of the prefix.
                pairs = [tuple(map(int, line.strip(b"[]").split())) for line in answers]
                if (len(pairs) != 1000 or len(set(pairs)) != 1000
                        or any(min(a, b) < 0 or a + b != 10**12 for a, b in pairs)):
                    raise SystemExit(f"{name}: invalid prefix from {backend}")
                answers = len(pairs)
            elif entry.startswith("."):
                answers.sort()
            if expected is None:
                expected = answers
            elif answers != expected:
                raise SystemExit(f"{name}: {backend} disagrees with {args.backend[0]}")
            samples = [run(timer, command, stdin) for _ in range(args.runs)]
            wall = statistics.median(sample[0] for sample in samples)
            rss = max(sample[1] for sample in samples)
            print(f"{name}\t{backend}\t{wall:.2f}\t{rss:.2f}", flush=True)


if __name__ == "__main__":
    main()
