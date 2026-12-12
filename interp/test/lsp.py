# A language-server session (two --lsp): prints what the server answers.
import subprocess, json, sys, os
root = os.path.abspath(sys.argv[1]); two = sys.argv[2]
mode = sys.argv[3] if len(sys.argv) > 3 else ""
p = subprocess.Popen([two, "--lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
def send(m):
    b = json.dumps(m).encode(); p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); p.stdin.flush()
def read():
    n = 0
    while True:
        l = p.stdout.readline().strip()
        if not l: break
        if l.lower().startswith(b"content-length:"): n = int(l.split(b":")[1])
    return json.loads(p.stdout.read(n))
nid = [0]
def req(method, params):
    nid[0] += 1; send({"jsonrpc": "2.0", "id": nid[0], "method": method, "params": params})
    while True:
        m = read()
        if m.get("id") == nid[0]: return m.get("result", m.get("error"))
def note(method, params): send({"jsonrpc": "2.0", "method": method, "params": params})
def diags():
    m = read(); return [(d["range"]["start"]["line"] + 1, d["severity"], d["message"][:50]) for d in m["params"]["diagnostics"]]
def uri(f): return "file://" + os.path.join(root, f)
def text_of(f): return open(os.path.join(root, f)).read()
def open_(f):
    note("textDocument/didOpen", {"textDocument": {"uri": uri(f), "text": text_of(f)}}); return diags()
def change(f, text):
    note("textDocument/didChange", {"textDocument": {"uri": uri(f)}, "contentChanges": [{"text": text}]}); return diags()
def at(f, needle, extra=0):
    ls = text_of(f).split("\n"); ln = [i for i, l in enumerate(ls) if needle in l][0]
    return {"textDocument": {"uri": uri(f)}, "position": {"line": ln, "character": ls[ln].index(needle) + extra}}
capabilities = req("initialize", {"rootUri": "file://" + root})["capabilities"]
if mode == "--without-hover":
    capabilities.pop("hoverProvider", None)
if mode != "--hover-only":
    print(sorted(capabilities))
    print("warnings:", len(open_("patterns.two")), "clean:", open_("lists.two"))
    open_("hello.two")
    dropped = "req std/io\n\n!main\n{  exe std/io!write\n   set [std/io:ok] }\n"
    assert change("hello.two", dropped) == [
        (4, 2, "the [std/io:error why] answer of std/io!write is dropped"[:50])
    ]
    assert change("hello.two", dropped.replace("set [std/io:ok]", "exe std/io.ok")) == []
elif "hoverProvider" in capabilities:
    open_("patterns.two")
    open_("lists.two")
else:
    sys.exit("hover is unavailable")
if mode != "--without-hover":
    print("hover:", req("textDocument/hover", at("lists.two", "exe .length", 5))["contents"]["value"].replace("\n", " "))
if mode == "--hover-only":
    req("shutdown", None)
    note("exit", None)
    sys.exit(p.wait())
# Hover uses the unsaved declaration's docs, with inert names in patterns.
for operand, label in [('"doc"', 'doc hover'), ('[lists:tag .missing-word]', 'pattern hover')]:
    assert not change("lists.two", f"/// {operand}\n.documented {{ /// .missing-word }}\n")
    result = req("textDocument/hover", {
        "textDocument": {"uri": uri("lists.two")},
        "position": {"line": 1, "character": 2},
    })
    print(label + ":", result["contents"]["value"].split("\n\n", 1)[1])
assert not change("lists.two", """/// "kind docs
.ghost"
@keeper { /// [:state]
          new { /// "pass" } }
""")
for line, column, expected in [(2, 1, "kind docs\n.ghost"), (3, 11, "[:state]")]:
    result = req("textDocument/hover", {
        "textDocument": {"uri": uri("lists.two")},
        "position": {"line": line, "character": column},
    })
    assert result["contents"]["value"] == expected, result
assert [s["name"] for s in req("textDocument/documentSymbol", {"textDocument": {"uri": uri("lists.two")}})] == ["@keeper"]
assert not change("lists.two", text_of("lists.two"))
print("definition:", req("textDocument/definition", at("lists.two", "exe .length", 5))["range"]["start"]["line"] + 1)
print("symbols:", [s["name"] for s in req("textDocument/documentSymbol", {"textDocument": {"uri": uri("lists.two")}})][:3])
print("syntax error:", change("lists.two", ".a\n{ get [1 2\n"))
print("unknown word:", change("lists.two", ".a { get 1 }\n.b { exe .nope }\n"))
change("lists.two", ".a   {get   1}\n")
print("format:", req("textDocument/formatting", {"textDocument": {"uri": uri("lists.two")}, "options": {}})[0]["newText"].replace("\n", "|"))
open_("mcp.two")
d = req("textDocument/definition", at("mcp.two", "exe json.", 6))
print("other module:", os.path.basename(d["uri"]), d["range"]["start"]["line"] + 1 > 0)
# A file under a two.ton takes its root from there, not from the client.
ton = os.path.normpath(os.path.join(root, "../interp/test/ton/mod/a.two"))
note("textDocument/didOpen", {"textDocument": {"uri": "file://" + ton, "text": open(ton).read()}})
print("two.ton root:", diags())
ls = open(ton).read().split("\n"); ln = [i for i, l in enumerate(ls) if "exe mod/b.name" in l][0]
d = req("textDocument/definition", {"textDocument": {"uri": "file://" + ton}, "position": {"line": ln, "character": ls[ln].index("mod/b.name") + 6}})
print("two.ton definition:", os.path.relpath(d["uri"][len("file://"):], os.path.dirname(os.path.dirname(ton))))
print("shutdown:", req("shutdown", None)); note("exit", None)
sys.exit(p.wait())
