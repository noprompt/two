#!/usr/bin/env python3
"""Replay the same full-text editor session against the OCaml and Zig servers."""
import argparse
import io
import json
from pathlib import Path
import re
import subprocess

repo = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--include-hover", action="store_true", help=argparse.SUPPRESS)
parser.parse_args()
root = repo / "examples"
ref = repo / "interp/_build/default/bin/main.exe"
zig = repo / "zig/zig-out/bin/two"
wire = bytearray()
labels = []
next_id = 0
word = re.compile(r"[/a-zA-Z0-9_-]*[.!][a-zA-Z0-9_-]+")
prefix = "textDocument/"


def send(method, params, *, request=False, diagnostics=False, label=""):
    global next_id
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if request:
        next_id += 1
        message["id"] = next_id
    if request or diagnostics:
        labels.append((method, label))
    body = json.dumps(message).encode()
    wire.extend(b"Content-Length: %d\r\n\r\n" % len(body) + body)


send("initialize", {"rootUri": root.as_uri()}, request=True)
send("initialized", {})

for file in sorted(root.rglob("*.two")):
    label = str(file.relative_to(root))
    text = file.read_text()
    doc = {"uri": file.as_uri()}
    params = {"textDocument": doc}
    send(prefix + "didOpen", {"textDocument": {**doc, "text": text}}, diagnostics=True, label=label)
    send(prefix + "documentSymbol", params, request=True, label=label)
    send(prefix + "formatting", params, request=True, label=label)
    # Match names in declarations and calls. The server itself decides
    # which positions resolve to words, including lookalikes in comments.
    for line, row in enumerate(text.split("\n")):
        for token in word.finditer(row):
            location = {**params, "position": {"line": line, "character": token.start()}}
            where = f"{label}:{line + 1}:{token.start() + 1} {token.group()}"
            send(prefix + "definition", location, request=True, label=where)
            send(prefix + "hover", location, request=True, label=where)
    for edit in (".broken { get [\n", ".edited   {get   1}\n", ".kind { get mod/a@!k'v }\n", text):
        send(prefix + "didChange", {**params, "contentChanges": [{"text": edit}]}, diagnostics=True, label=label)
        send(prefix + "formatting", params, request=True, label=label)
    send(prefix + "didClose", params)

# Exercise the exception diagnostic and its removal in an unsaved edit.
exception_doc = {"uri": (root / "exception-check.two").as_uri()}
dropped = "req std/io\n\n!main\n{  exe std/io!write\n   set [std/io:ok] }\n"
send(prefix + "didOpen", {"textDocument": {**exception_doc, "text": dropped}},
     diagnostics=True, label="dropped exception")
send(prefix + "didChange", {"textDocument": exception_doc, "contentChanges": [
    {"text": dropped.replace("set [std/io:ok]", "exe std/io.ok")}]},
    diagnostics=True, label="handled exception")
send(prefix + "didClose", {"textDocument": exception_doc})

# Changing an open dependency should affect a different document's next
# diagnostic pass, even though the dependency's disk contents are intact.
dependency = root / "json.two"
client = {"textDocument": {"uri": (root / "mcp.two").as_uri()}}
send(prefix + "didOpen", {"textDocument": {"uri": dependency.as_uri(), "text": ".edited { get [] }\n"}},
     diagnostics=True, label="unsaved json.two")
send(prefix + "didOpen", {"textDocument": {**client["textDocument"], "text": (root / "mcp.two").read_text()}},
     diagnostics=True, label="mcp.two with unsaved dependency")
send(prefix + "didClose", {"textDocument": {"uri": dependency.as_uri()}})
send(prefix + "didSave", client, diagnostics=True, label="mcp.two after closing dependency")
# A file under a two.ton takes its root from there, not from the client.
ton = repo / "interp/test/ton/mod/a.two"
ton_doc = {"uri": ton.as_uri()}
ton_text = ton.read_text()
send(prefix + "didOpen", {"textDocument": {**ton_doc, "text": ton_text}}, diagnostics=True, label="two.ton root")
for line, row in enumerate(ton_text.split("\n")):
    for token in word.finditer(row):
        location = {"textDocument": ton_doc, "position": {"line": line, "character": token.start()}}
        send(prefix + "definition", location, request=True, label=f"two.ton {line + 1} {token.group()}")
send(prefix + "didClose", {"textDocument": ton_doc})
send("shutdown", None, request=True)
send("exit", None)


def replay(binary):
    process = subprocess.run([binary, "--lsp"], input=wire, capture_output=True, timeout=180)
    process.check_returncode()
    if process.stderr:
        raise RuntimeError(f"{binary} wrote to stderr: {process.stderr!r}")
    stream = io.BytesIO(process.stdout)
    answers = []
    while True:
        header = stream.readline()
        if not header:
            return answers
        key, _, length = header.partition(b":")
        if key.lower() != b"content-length" or stream.readline() != b"\r\n":
            raise ValueError(f"Invalid LSP frame from {binary}: {header!r}")
        answers.append(json.loads(stream.read(int(length))))


expected, actual = replay(ref), replay(zig)
if len(expected) != len(labels) or len(actual) != len(labels):
    raise SystemExit(f"Wanted {len(labels)} messages, got {len(expected)} from OCaml and {len(actual)} from Zig.")
bad = 0
for (method, label), left, right in zip(labels, expected, actual, strict=True):
    if left != right:
        bad += 1
        if bad <= 20:
            print(f"FAIL {method} {label}\n  OCaml {left!r}\n  Zig   {right!r}")
print(f"LSP comparison: {len(labels) - bad}/{len(labels)} responses and notifications matched")
raise SystemExit(bool(bad))
