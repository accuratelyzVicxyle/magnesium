#!/usr/bin/env python3
"""Checks mglsp, the Magnesium language server, by driving it with scripted LSP sessions.

Usage: check_lsp.py --mglsp PATH --compiler PATH [--fuzz N] [--seed S] [--only GROUP]

Every group starts its own server. Expected answers are exact: positions are worked out
here from the text of the repository files (a needle locates the line, a word the
columns), so the checks survive edits elsewhere in those files. Standard library only.
"""
import argparse, json, os, random, re, shutil, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lspclient import Client, LspError  # noqa: E402

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
ARGS = None
PASSED = 0
FAILED = []


def check(name, ok, detail=""):
    global PASSED
    if ok:
        PASSED += 1
    else:
        FAILED.append(name)
        print("FAIL %s %s" % (name, detail if len(str(detail)) < 3000 else str(detail)[:3000] + "..."))


def eq(name, got, want):
    check(name, got == want, "\n   got:  %s\n   want: %s" % (json.dumps(got), json.dumps(want)))


def uri_of(path):
    return "file://" + path.replace("%", "%25").replace(" ", "%20")


def rel(path):
    return os.path.join(ROOT, path)


def u16len(s):
    return len(s.encode("utf-16-le")) // 2


class Doc:
    """A text and how to find positions in it."""

    def __init__(self, path, text=None, uri=None, utf8=False):
        self.path = path
        self.text = text if text is not None else open(path, encoding="utf-8").read()
        self.uri = uri or uri_of(path)
        self.utf8 = utf8
        self.lines = self.text.split("\n")

    def col(self, line, s):
        prefix = self.lines[line][:s]
        return len(prefix.encode()) if self.utf8 else u16len(prefix)

    def find(self, needle, word=None, k=0, after=0):
        """Line and character range of `word` (default: needle) in the first line containing `needle`."""
        word = word or needle
        for i, l in enumerate(self.lines):
            if needle in l:
                start = l.index(needle)
                # the k-th occurrence of `word` from the needle on; a name only as a whole word
                pat = re.escape(word)
                if re.match(r"^\w+$", word):
                    pat = r"(?<!\w)" + pat + r"(?!\w)"
                hits = [m.start() for m in re.finditer(pat, l[start:])]
                w = start + hits[k]
                return i, w, w + len(word)
        raise KeyError("%r not found in %s" % (needle, self.path))

    def pos(self, needle, word=None, k=0, end=False):
        line, s, e = self.find(needle, word, k)
        return {"line": line, "character": self.col(line, e if end else s)}

    def rng(self, needle, word=None, k=0):
        line, s, e = self.find(needle, word, k)
        return {"start": {"line": line, "character": self.col(line, s)},
                "end": {"line": line, "character": self.col(line, e)}}

    def loc(self, needle, word=None, k=0):
        return {"uri": self.uri, "range": self.rng(needle, word, k)}

    def full_range(self):
        last = len(self.lines) - 1
        return {"start": {"line": 0, "character": 0},
                "end": {"line": last, "character": self.col(last, len(self.lines[last]))}}


class Session:
    def __init__(self, root=ROOT, utf8=False, hierarchical=True, init=True, extra_env=None, opts=None):
        env = dict(os.environ)
        env.update(extra_env or {})
        self.c = Client([ARGS.mglsp], env=env)
        self.utf8 = utf8
        self.next_version = {}
        if init:
            caps = {"textDocument": {"documentSymbol": {"hierarchicalDocumentSymbolSupport": hierarchical}}}
            if utf8:
                caps["general"] = {"positionEncodings": ["utf-8", "utf-16"]}
            o = {"compiler": ARGS.compiler, "libDir": rel("lib")}
            o.update(opts or {})
            self.init_result = self.c.request("initialize", {"processId": os.getpid(), "rootUri": uri_of(root),
                                                             "capabilities": caps, "initializationOptions": o})
            self.c.notify("initialized", {})

    def open(self, path, text=None, uri=None):
        d = Doc(path, text, uri, self.utf8)
        self.c.notify("textDocument/didOpen", {"textDocument": {"uri": d.uri, "languageId": "magnesium",
                                                                "version": 1, "text": d.text}})
        self.next_version[d.uri] = 2
        return d

    def change(self, d, text):
        d.text = text
        d.lines = text.split("\n")
        v = self.next_version[d.uri]
        self.next_version[d.uri] = v + 1
        self.c.notify("textDocument/didChange", {"textDocument": {"uri": d.uri, "version": v},
                                                 "contentChanges": [{"text": text}]})

    def req(self, method, d, pos=None, **extra):
        p = {"textDocument": {"uri": d.uri}}
        if pos is not None:
            p["position"] = pos
        p.update(extra)
        r = self.c.request(method, p)
        if "error" in r:
            return {"error": r["error"]}
        return r["result"]

    def diagnostics(self, d, timeout=30):
        m = self.c.wait_notification("textDocument/publishDiagnostics",
                                     lambda m: m["params"]["uri"] == d.uri, timeout)
        return m["params"]["diagnostics"]

    def end(self):
        r = self.c.request("shutdown")
        self.c.notify("exit")
        status = self.c.close()
        return r, status


def labels(result):
    return [i["label"] for i in result["items"]]


# ---------------------------------------------------------------- groups

def group_parser():
    """mglsp's tolerant parser must read every valid file exactly as mgfmt's parser (which follows the
    compiler's) does: same tokens, same tree, no repairs."""
    files = []
    for top in ["lib", "examples", "apps", "bench", "tests"]:
        for base, dirs, names in os.walk(rel(top)):
            dirs.sort()
            files += [os.path.join(base, n) for n in sorted(names) if n.endswith(".mg")]
    tool = os.path.join(ARGS.work, "parsecmp")
    subprocess.run([ARGS.compiler, "build", rel("tests/lsp/parsecmp.mg"), "-o", tool], check=True)
    out = subprocess.run([tool] + files, capture_output=True, text=True).stdout.split("\n")
    same = [l for l in out if l.endswith(": same")]
    skipped = [l for l in out if l.endswith(": skipped")]
    other = [l for l in out if l and l not in same and l not in skipped]
    eq("parser: files that differ from mgfmt's parse", other, [])
    check("parser: only files with syntax errors are skipped (%d same, %d skipped)" % (len(same), len(skipped)),
          all("/tests/errors/" in l for l in skipped) and len(same) > 200, skipped)


def group_lifecycle():
    s = Session(init=False)
    r = s.c.request("textDocument/hover", {"textDocument": {"uri": "file:///x.mg"}, "position": {"line": 0, "character": 0}})
    eq("lifecycle: request before initialize", r.get("error", {}).get("code"), -32002)
    r = s.c.request("initialize", {"processId": None, "rootUri": None, "capabilities": {},
                                   "initializationOptions": {"compiler": ARGS.compiler}})
    caps = r["result"]["capabilities"]
    eq("lifecycle: capabilities", caps, {
        "positionEncoding": "utf-16",
        "textDocumentSync": {"openClose": True, "change": 1, "save": {"includeText": False}},
        "hoverProvider": True, "definitionProvider": True, "referencesProvider": True,
        "documentSymbolProvider": True, "workspaceSymbolProvider": True, "documentFormattingProvider": True,
        "completionProvider": {"triggerCharacters": [".", "\"", "/"]},
        "signatureHelpProvider": {"triggerCharacters": ["(", ","]},
        "renameProvider": {"prepareProvider": True}})
    eq("lifecycle: serverInfo", r["result"]["serverInfo"]["name"], "mglsp")
    r = s.c.request("textDocument/frobnicate", {})
    eq("lifecycle: unknown method", r.get("error", {}).get("code"), -32601)
    s.c.notify("$/cancelRequest", {"id": 99})
    s.c.notify("workspace/didChangeConfiguration", {"settings": {}})
    # not valid JSON: a parse error with id null
    body = b'{"jsonrpc": "2.0", "id": 5, "method": '
    s.c.send_raw(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    m = s.c.read_message()
    eq("lifecycle: invalid JSON", (m.get("id"), m.get("error", {}).get("code")), (None, -32700))
    # framing: other headers, odd case, two messages in one write, then a message in pieces
    b1 = json.dumps({"jsonrpc": "2.0", "id": "a", "method": "nope"}).encode()
    b2 = json.dumps({"jsonrpc": "2.0", "id": 7, "method": "nope2"}).encode()
    s.c.send_raw(b"content-length: %d\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n" % len(b1) + b1 +
                 b"CONTENT-LENGTH:%d\r\n\r\n" % len(b2) + b2)
    m1 = s.c.read_message()
    m2 = s.c.read_message()
    eq("lifecycle: framing, string id echoed", (m1["id"], m2["id"]), ("a", 7))
    b3 = json.dumps({"jsonrpc": "2.0", "id": 8, "method": "nope3", "params": {"x": "é😀"}}).encode()
    raw = b"Content-Length: %d\r\n\r\n" % len(b3) + b3
    for i in range(0, len(raw), 7):
        s.c.send_raw(raw[i:i + 7])
        time.sleep(0.002)
    eq("lifecycle: message in pieces", s.c.read_message()["id"], 8)
    # an id that is neither a number nor a string
    s.c.send({"jsonrpc": "2.0", "id": {"x": 1}, "method": "shutdown"})
    eq("lifecycle: bad id", s.c.read_message().get("error", {}).get("code"), -32600)
    r, status = s.end()
    eq("lifecycle: shutdown result", r, {"jsonrpc": "2.0", "id": s.c.next_id - 1, "result": None})
    eq("lifecycle: exit status after shutdown", status, 0)

    s = Session()
    s.c.request("shutdown")
    r = s.c.request("textDocument/hover", {"textDocument": {"uri": "file:///x.mg"}, "position": {"line": 0, "character": 0}})
    eq("lifecycle: request after shutdown", r.get("error", {}).get("code"), -32600)
    s.c.notify("exit")
    eq("lifecycle: exit status", s.c.close(), 0)

    s = Session()
    s.c.notify("exit")
    eq("lifecycle: exit without shutdown", s.c.close(), 1)

    s = Session()
    eq("lifecycle: end of input without shutdown", s.c.close(), 1)


def group_symbols():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))
    r = s.req("textDocument/documentSymbol", d)
    got = [(x["name"], x["kind"], x.get("detail"), [(c["name"], c["kind"], c.get("detail")) for c in x.get("children", [])])
           for x in r]
    eq("symbols: shapes.mg outline", got, [
        ("Kind", 10, None, [("Circle", 22, None), ("Rect", 22, None)]),
        ("Shape", 23, None, [("kind", 8, "i32"), ("w", 8, "f64"), ("h", 8, "f64")]),
        ("Shape.circle", 6, "fn Shape.circle(r: f64) Shape", []),
        ("Shape.rect", 6, "fn Shape.rect(w: f64, h: f64) Shape", []),
        ("Shape.area", 6, "fn Shape.area(self: *Shape) f64", []),
        ("Shape.grow", 6, "fn Shape.grow(self: *Shape, factor: f64)", []),
        ("total", 12, "fn total(shapes: *Shape, n: i64, measure: fn(*Shape) f64) f64", []),
        ("main", 12, "fn main()", []),
    ])
    area = r[4]
    eq("symbols: method range", area["range"], {"start": d.pos("fn Shape.area"),
                                                 "end": {"line": d.find("fn Shape.grow")[0] - 2, "character": 1}})
    eq("symbols: method selection range", area["selectionRange"], d.rng("fn Shape.area", "area"))
    eq("symbols: field range", r[1]["children"][1]["range"], d.rng("w: f64, // radius", "w: f64"))
    s.end()

    s = Session(hierarchical=False)
    d = s.open(rel("examples/shapes.mg"))
    r = s.req("textDocument/documentSymbol", d)
    eq("symbols: flat list", [(x["name"], x["kind"], x.get("containerName")) for x in r][:5],
       [("Kind", 10, None), ("Circle", 22, "Kind"), ("Rect", 22, "Kind"), ("Shape", 23, None), ("kind", 8, "Shape")])
    eq("symbols: flat location", r[0]["location"], {"uri": d.uri, "range": {"start": d.pos("enum Kind"),
                                                                           "end": d.pos("enum Kind", "}", end=True)}})

    r = s.c.request("workspace/symbol", {"query": "veci64"})["result"]
    vec = Doc(rel("lib/std/vec.mg"))
    names = sorted(set(x["name"] for x in r))
    check("workspace symbols: VecI64 methods found", "VecI64" in names and "VecI64.push" in names and
          all("veci64" in n.lower() for n in names), names)
    hit = [x for x in r if x["name"] == "VecI64.push" and x["location"]["uri"] == vec.uri]
    eq("workspace symbols: location of VecI64.push", hit[0]["location"]["range"]["start"] if hit else None,
       vec.pos("fn VecI64.push"))
    r = s.c.request("workspace/symbol", {"query": "Point"})["result"]
    check("workspace symbols: no unrelated names", all("point" in x["name"].lower() for x in r), [x["name"] for x in r])
    s.end()


def group_definition():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))
    math = Doc(rel("lib/std/math.mg"))

    def defn(name, pos, want):
        eq("definition: " + name, s.req("textDocument/definition", d, pos), want)

    defn("constant across import (PI)", d.pos("return PI *", "PI"), math.loc("const PI", "PI"))
    defn("field through self", d.pos("return PI * self.w", "w"), d.loc("w: f64, // radius", "w"))
    defn("enum member", d.pos("if self.kind == Kind.Circle", "Circle"), d.loc("enum Kind", "Circle"))
    defn("enum name", d.pos("if self.kind == Kind.Circle", "Kind"), d.loc("enum Kind", "Kind"))
    defn("struct literal name", d.pos("return Shape { kind: Kind.Circle", "Shape"), d.loc("struct Shape", "Shape"))
    defn("struct literal field", d.pos("return Shape { kind: Kind.Circle", "kind"), d.loc("kind: i32,", "kind"))
    defn("method as a value", d.pos('3, Shape.area));', "area"), d.loc("fn Shape.area", "area"))
    defn("static method call", d.pos("var shapes: [3]Shape", "circle"), d.loc("fn Shape.circle", "circle"))
    defn("method call on array element", d.pos("shapes[i].grow(2.0)", "grow"), d.loc("fn Shape.grow", "grow"))
    defn("local variable", d.pos("return sum;", "sum"), d.loc("var sum = 0.0;", "sum"))
    defn("parameter", d.pos("sum += measure(", "measure"), d.loc("fn total(", "measure"))
    defn("loop variable", d.pos("sum += measure(&shapes[i])", "i"), d.loc("for i in 0..n { sum", "i"))
    defn("type in a signature", d.pos("fn total(shapes: *Shape", "Shape"), d.loc("struct Shape", "Shape"))
    defn("the type of a method", d.pos("fn Shape.grow", "Shape"), d.loc("struct Shape", "Shape"))
    defn("a declaration itself", d.pos("fn Shape.grow", "grow"), d.loc("fn Shape.grow", "grow"))
    eq("definition: import string", s.req("textDocument/definition", d, d.pos('import "std/math"', "std")),
       {"uri": math.uri, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 0}}})
    eq("definition: built-in", s.req("textDocument/definition", d, d.pos('println("total', "println")), None)
    eq("definition: primitive type", s.req("textDocument/definition", d, d.pos("w: f64, // radius", "f64")), None)
    eq("definition: keyword", s.req("textDocument/definition", d, d.pos("fn Shape.grow", "fn")), None)
    eq("definition: on a comment", s.req("textDocument/definition", d, d.pos("// radius for", "radius")), None)
    eq("definition: past the end", s.req("textDocument/definition", d, {"line": 9999, "character": 3}), None)

    # `try` and `errdefer`
    t = s.open("/nonexistent-dir/try.mg", "fn get(x: i64) i64 { return x; }\nfn f() i64 {\n    let fd = try get(3);\n"
               "    errdefer get(fd);\n    let q = try get(fd) else -1;\n    return q;\n}\n")
    eq("definition: inside try", s.req("textDocument/definition", t, t.pos("let fd = try get(3)", "get")), t.loc("fn get", "get"))
    eq("definition: inside errdefer", s.req("textDocument/definition", t, t.pos("errdefer get(fd)", "fd")), t.loc("let fd =", "fd"))
    eq("definition: after try ... else", s.req("textDocument/definition", t, t.pos("return q;", "q")), t.loc("let q =", "q"))
    r = s.req("textDocument/hover", t, t.pos("return q;", "q"))
    eq("hover: type through try", r["contents"]["value"] if r else None, "```magnesium\nlet q: i64\n```")
    # mgfmt: methods through fields, members of an imported enum, a function in another file
    p = s.open(rel("apps/mgfmt/parser.mg"))
    lexer = Doc(rel("apps/mgfmt/lexer.mg"))
    ast = Doc(rel("apps/mgfmt/ast.mg"))
    eq("definition: method through a field (p.lx.text_is)",
       s.req("textDocument/definition", p, p.pos('p.lx.text_is(t, "type")', "text_is")), lexer.loc("fn Lexer.text_is", "text_is"))
    eq("definition: field of a field's struct (p.toks[t].kind)",
       s.req("textDocument/definition", p, p.pos("match p.toks[t].kind {", "kind")), lexer.loc("    kind: i32,", "kind"))
    eq("definition: imported enum member", s.req("textDocument/definition", p, p.pos("n = ast_new(AK.TypeName, t);", "TypeName")),
       ast.loc("    TypeName,", "TypeName"))
    eq("definition: imported function", s.req("textDocument/definition", p, p.pos("n = ast_new(AK.TypeName, t);", "ast_new")),
       ast.loc("fn ast_new", "ast_new"))
    eq("definition: std/core function", s.req("textDocument/definition", p, p.pos("p.sig = arena_alloc", "arena_alloc")),
       Doc(rel("apps/mgfmt/support.mg")).loc("fn arena_alloc", "arena_alloc"))
    eq("definition: shadowing let (let x = x)", s.req("textDocument/definition", p, p.pos("let saved = p.no_struct_lit;", "saved")),
       p.loc("let saved = p.no_struct_lit;", "saved"))
    # a part of a program that uses names it does not import (mgdis's elf.mg uses image.mg through mgdis.mg)
    e = s.open(rel("apps/mgdis/elf.mg"))
    img = Doc(rel("apps/mgdis/image.mg"))
    eq("definition: name from the program that includes the file", s.req("textDocument/definition", e,
       e.pos("let link = dimg_u32(sh + 40);", "dimg_u32")), img.loc("fn dimg_u32", "dimg_u32"))
    # std: a method of the library itself, through `self`
    v = s.open(rel("lib/std/vec.mg"))
    eq("definition: std method via self", s.req("textDocument/definition", v, v.pos("if self.count == self.cap { self.reserve(self.count + 1); }", "reserve")),
       v.loc("fn VecI64.reserve", "reserve"))
    eq("definition: std/core from a library module", s.req("textDocument/definition", v, v.pos("self.data = realloc(", "realloc")),
       Doc(rel("lib/std/core.mg")).loc("fn realloc(", "realloc"))
    s.end()


def group_hover():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))

    def hover(name, pos, value, rng=None):
        r = s.req("textDocument/hover", d, pos)
        got = r["contents"] if r else None
        eq("hover: " + name, got, {"kind": "markdown", "value": value} if value is not None else None)
        if r and rng:
            eq("hover range: " + name, r["range"], rng)

    hover("method", d.pos("shapes[i].grow(2.0)", "grow"), "```magnesium\nfn Shape.grow(self: *Shape, factor: f64)\n```",
          d.rng("shapes[i].grow(2.0)", "grow"))
    hover("field with trailing comment", d.pos("return PI * self.w", "w"),
          "```magnesium\n(field) Shape.w: f64\n```\n\nradius for circles")
    hover("struct", d.pos("fn total(shapes: *Shape", "Shape"),
          "```magnesium\nstruct Shape {\n    kind: i32,\n    w: f64, // radius for circles\n    h: f64,\n}\n```")
    hover("enum member value", d.pos("kind: Kind.Rect, w: w", "Rect"), "```magnesium\n(enum member) Kind.Rect = 1\n```")
    hover("inferred local", d.pos("return sum;", "sum"), "```magnesium\nvar sum: f64\n```")
    hover("array local", d.pos("for i in 0..3 { shapes[i]", "shapes"), "```magnesium\nvar shapes: [3]Shape\n```")
    hover("parameter of function type", d.pos("sum += measure(", "measure"),
          "```magnesium\n(parameter) measure: fn(*Shape) f64\n```")
    hover("loop variable", d.pos("for i in 0..3 { shapes[i]", "i"), "```magnesium\n(loop variable) i: i64\n```")
    hover("function with doc comment", d.pos("println(\"total area: \", total(", "total", k=1),
          "```magnesium\nfn total(shapes: *Shape, n: i64, measure: fn(*Shape) f64) f64\n```")
    hover("built-in", d.pos('println("total', "println"),
          "```magnesium\nfn println(args...)\n```\n\nBuilt-in. `print`, then a newline.")
    hover("primitive", d.pos("w: f64, // radius", "f64"), "```magnesium\ntype f64\n```\n\nIEEE 754 double precision, 8 bytes.")
    hover("keyword", d.pos("fn Shape.grow", "fn"), None)
    sl = s.open(rel("examples/slices.mg"))
    r = s.req("textDocument/hover", sl, sl.pos("for i in 0..=text.len {", "len"))
    eq("hover: .len of a slice", r["contents"]["value"] if r else None, "```magnesium\n(field) len: i64\n```")
    math = Doc(rel("lib/std/math.mg"))
    r = s.req("textDocument/hover", d, d.pos("return PI *", "PI"))
    pi_line = math.lines[math.find("const PI")[0]].strip()
    doc_lines = []
    i = math.find("const PI")[0] - 1
    while i >= 0 and math.lines[i].startswith("//"):
        doc_lines.insert(0, re.sub(r"^// ?", "", math.lines[i]))
        i -= 1
    want = "```magnesium\n" + pi_line + "\n```" + ("\n\n" + "\n".join(doc_lines) if doc_lines else "")
    eq("hover: imported constant with its comment", r["contents"]["value"], want)
    r = s.req("textDocument/hover", d, d.pos('import "std/math"', "std"))
    para = []
    for line in math.lines:
        if not line.startswith("//") or line.strip() == "//":
            break
        para.append(re.sub(r"^// ?", "", line))
    eq("hover: import shows the file and its first comment paragraph", r["contents"]["value"] if r else None,
       "```magnesium\nimport %s\n```\n\n`%s`\n\n%s" % (math.path, math.path, "\n".join(para)))
    p = s.open(rel("apps/mgfmt/parser.mg"))
    r = s.req("textDocument/hover", p, p.pos("fn Parser.enter", "enter"))
    eq("hover: method with a two-line comment", r["contents"]["value"],
       "```magnesium\nfn Parser.enter(self: *Parser, tok: i64)\n```\n\nOne level deeper into the grammar (a block, an operand, an `else if`, a\n"
       "type inside a type). `tok` is where to complain if that is too deep.")
    r = s.req("textDocument/hover", p, p.pos("    sig: *i64, // indexes", "sig"))
    eq("hover: field declaration", r["contents"]["value"],
       "```magnesium\n(field) Parser.sig: *i64\n```\n\nindexes of the tokens that are not comments; the last one is EOF")
    r = s.req("textDocument/hover", p, p.pos("let t = self.sig[self.pos];", "t"))
    eq("hover: let inferred through an index", r["contents"]["value"], "```magnesium\nlet t: i64\n```")
    r = s.req("textDocument/hover", p, p.pos("let k1 = p.kind_at(1);", "k1"))
    eq("hover: let inferred through a method call, with the comment above it", r["contents"]["value"],
       "```magnesium\nlet k1: i32\n```\n\n`Name { field: value, ... }` or `Name {}`")
    r = s.req("textDocument/hover", p, p.pos("let param = ast_new(AK.TypeParam, p.peek());", "param"))
    eq("hover: let inferred through a call", r["contents"]["value"], "```magnesium\nlet param: *Ast\n```")
    a = Doc(rel("apps/mgfmt/ast.mg"))
    r = s.req("textDocument/hover", p, p.pos("ast_add(n, p.finish(param));", "ast_add"))
    eq("hover: imported function without comment above", r["contents"]["value"],
       "```magnesium\nfn ast_add(n: *Ast, kid: *Ast)\n```")
    r = s.req("textDocument/hover", p, p.pos("if p.toks[t].kind == TK.IDENT && p.lx", "IDENT"))
    eq("hover: enum member counted from the start", r["contents"]["value"], "```magnesium\n(enum member) TK.IDENT = 1\n```")
    s.end()


def group_completion():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))
    r = s.req("textDocument/completion", d, d.pos("return PI * self.w", "self.", end=True))
    eq("completion: fields and methods after self.", labels(r), ["kind", "w", "h", "circle", "rect", "area", "grow"])
    eq("completion: details", [(i["label"], i["kind"], i.get("detail")) for i in r["items"]][:2],
       [("kind", 5, "(field) Shape.kind: i32"), ("w", 5, "(field) Shape.w: f64")])
    eq("completion: isIncomplete", r["isIncomplete"], False)
    r = s.req("textDocument/completion", d, d.pos("if self.kind == Kind.Circle", "Kind.", end=True))
    eq("completion: enum members after Kind.", labels(r), ["Circle", "Rect"])
    r = s.req("textDocument/completion", d, d.pos("if self.kind == Kind.Circle", "Kind.Ci", end=True))
    eq("completion: enum members with a partial name", labels(r), ["Circle", "Rect"])
    r = s.req("textDocument/completion", d, d.pos("var shapes: [3]Shape = [Shape.", "Shape.", end=True))
    eq("completion: functions after a struct name", sorted(labels(r)), ["area", "circle", "grow", "rect"])
    r = s.req("textDocument/completion", d, d.pos("for i in 0..n { sum +=", "sum", end=True))
    names = labels(r)
    check("completion: names in scope", all(n in names for n in ["sum", "i", "shapes", "n", "measure", "total", "Shape",
                                                                   "Kind", "PI", "println", "i64", "while", "alloc"]), names)
    check("completion: no runtime internals", not any(n.startswith("rt_") or n.startswith("rb_") for n in names))
    check("completion: no methods at top level", "Shape.area" not in names and "area" not in names)
    first = [i for i in r["items"] if i["label"] == "sum"][0]
    eq("completion: local item", (first["kind"], first.get("detail"), first["sortText"]), (6, "var sum: f64", "0sum"))
    r = s.req("textDocument/completion", d, d.pos("fn total(", "total", end=True))
    names = labels(r)
    check("completion: locals of another function are not offered", "sum" not in names and "factor" not in names, names)
    eq("completion: in a comment", labels(s.req("textDocument/completion", d, d.pos("// radius for circles", "radius", end=True))), [])
    eq("completion: in a string", labels(s.req("textDocument/completion", d, d.pos('"total area: "', "total", end=True))), [])
    r = s.req("textDocument/completion", d, d.pos('import "std/math"', "std/", end=True))
    names = labels(r)
    check("completion: module names in an import", "std/vec" in names and "std/math" in names and "std/core" in names, names)
    # slices and arrays: len and ptr; a pointer to a struct; a struct returned by a call
    head = 'import "std/vec";\nstruct P { x: i64, next: *P }\nfn mk() P { return P { x: 1 }; }\n'
    for name, body, want in [("slice", "fn f(s: []u8) {\n    s.\n}\n", ["len", "ptr"]),
                             ("array", "fn f(a: [4]i64) {\n    a.\n}\n", ["len"]),
                             ("pointer to an array", "fn f(a: *[4]i64) {\n    a.\n}\n", ["len"]),
                             ("pointer field chain", "fn f(p: *P) {\n    p.next.\n}\n", ["x", "next"]),
                             ("result of a call", "fn f() {\n    mk().\n}\n", ["x", "next"]),
                             ("before an existing statement", "fn f(p: P) {\n    p.\n    mk();\n}\n", ["x", "next"]),
                             ("cast", "fn f(v: *void) {\n    (v as *P).\n}\n", ["x", "next"]),
                             ("dereference", "fn f(pp: **P) {\n    (*pp).\n}\n", ["x", "next"])]:
        t = s.open("/nonexistent-dir/c_%s.mg" % name.replace(" ", "_"), head + body)
        line = len((head + body).split("\n")) - 3
        while not t.lines[line].rstrip().endswith("."):
            line -= 1
        eq("completion: " + name, labels(s.req("textDocument/completion", t, {"line": line, "character": len(t.lines[line].rstrip())})),
           want)
    t = s.open("/nonexistent-dir/c_vec.mg", head + "fn g() {\n    let v = VecI64.new();\n    v.\n}\n")
    names = labels(s.req("textDocument/completion", t, t.pos("    v.", end=True)))
    check("completion: std struct via VecI64.new()", names[:5] == ["data", "count", "cap", "new", "len"] and "push" in names, names)
    s.end()


def group_signature():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))

    def sig(name, pos, label, params, active, doc=None):
        r = s.req("textDocument/signatureHelp", d, pos)
        want = {"signatures": [dict({"label": label, "parameters": [{"label": p} for p in params]},
                                    **({"documentation": {"kind": "markdown", "value": doc}} if doc else {}))],
                "activeSignature": 0, "activeParameter": active}
        eq("signature help: " + name, r, want)

    sig("second argument", d.pos("Shape.rect(2.0, 3.0)", "3.0"), "fn Shape.rect(w: f64, h: f64) Shape",
        ["w: f64", "h: f64"], 1)
    sig("first argument, right after (", d.pos("Shape.rect(2.0, 3.0)", "(", end=True), "fn Shape.rect(w: f64, h: f64) Shape",
        ["w: f64", "h: f64"], 0)
    sig("method call leaves out self", d.pos("shapes[i].grow(2.0)", "2.0"), "fn Shape.grow(self: *Shape, factor: f64)",
        ["factor: f64"], 0)
    sig("a nested call counts its own commas", d.pos("total(&shapes, 3, Shape.area)", "3"),
        "fn total(shapes: *Shape, n: i64, measure: fn(*Shape) f64) f64", ["shapes: *Shape", "n: i64", "measure: fn(*Shape) f64"], 1)
    sig("through a function value", d.pos("sum += measure(&shapes[i])", "&"), "fn(*Shape) f64", ["*Shape"], 0)
    eq("signature help: outside a call", s.req("textDocument/signatureHelp", d, d.pos("var sum = 0.0;", "sum")), None)
    eq("signature help: after the )", s.req("textDocument/signatureHelp", d, d.pos("shapes[i].grow(2.0);", ";")), None)
    t = s.open("/nonexistent-dir/sig.mg", "// Adds.\nfn add(a: i64, b: i64) i64 { return a + b; }\nfn main() {\n    let x = add(1, \n}\n")
    r = s.req("textDocument/signatureHelp", t, {"line": 3, "character": 19})
    eq("signature help: an unclosed call while typing, with the comment", r,
       {"signatures": [{"label": "fn add(a: i64, b: i64) i64", "documentation": {"kind": "markdown", "value": "Adds."},
                        "parameters": [{"label": "a: i64"}, {"label": "b: i64"}]}], "activeSignature": 0, "activeParameter": 1})
    s.end()


def group_references():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))

    def refs(name, pos, want, decl=True):
        r = s.req("textDocument/references", d, pos, context={"includeDeclaration": decl})
        key = lambda l: (l["uri"], l["range"]["start"]["line"], l["range"]["start"]["character"])
        eq("references: " + name, sorted(r, key=key) if r else r, sorted(want, key=key))

    refs("method", d.pos("fn Shape.grow", "grow"), [d.loc("fn Shape.grow", "grow"), d.loc("shapes[i].grow", "grow")])
    refs("method without declaration", d.pos("fn Shape.grow", "grow"), [d.loc("shapes[i].grow", "grow")], decl=False)
    refs("field", d.pos("w: f64, // radius", "w"), [
        d.loc("w: f64, // radius", "w"), d.loc("Shape { kind: Kind.Circle, w: r }", "w"),
        d.loc("Shape { kind: Kind.Rect, w: w, h: h }", "w"),
        d.loc("return PI * self.w * self.w", "w", 0), d.loc("return PI * self.w * self.w", "w", 1),
        d.loc("return self.w * self.h", "w"), d.loc("self.w *= factor", "w")])
    refs("parameter", d.pos("fn Shape.rect(w: f64", "w"), [d.loc("fn Shape.rect(w: f64", "w"),
                                                          d.loc("Shape { kind: Kind.Rect, w: w, h: h }", "w", 1)])
    refs("loop variable", d.pos("for i in 0..3 { shapes", "i"), [d.loc("for i in 0..3 { shapes", "i"),
                                                                  d.loc("shapes[i].grow", "i")])
    refs("enum member", d.pos("enum Kind", "Circle"), [d.loc("enum Kind", "Circle"), d.loc("kind: Kind.Circle, w: r", "Circle"),
                                                        d.loc("if self.kind == Kind.Circle", "Circle")])
    # across the workspace: every use of a unique name in code (not comments or strings)
    for name, path, needle in [("entry_n", "lib/std/map.mg", "fn MapStr.entry_n"),
                               ("vec_grow_cap", "lib/std/vec.mg", "fn vec_grow_cap"),
                               ("str_cmp", "lib/std/str.mg", "fn str_cmp(")]:
        m = s.open(rel(path))
        r = s.req("textDocument/references", m, m.pos(needle, name), context={"includeDeclaration": True})
        got = sorted((l["uri"], l["range"]["start"]["line"], l["range"]["start"]["character"]) for l in r)
        eq("references: workspace-wide %s" % name, got, oracle_refs(name))
    s.end()


def strip_code(text):
    """Blank out comments, strings and character literals (keeping positions)."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j])); i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(" " * (j - i)); i = j
        else:
            out.append(c); i += 1
    return "".join(out)


def oracle_refs(name):
    found = []
    for base, dirs, files in os.walk(ROOT):
        dirs[:] = sorted(x for x in dirs if not x.startswith(".") and x != "node_modules")
        for fn in files:
            if not fn.endswith(".mg"):
                continue
            p = os.path.join(base, fn)
            try:
                text = open(p, encoding="utf-8").read()
            except Exception:
                continue
            for i, line in enumerate(strip_code(text).split("\n")):
                for m in re.finditer(r"(?<![A-Za-z0-9_])%s(?![A-Za-z0-9_])" % re.escape(name), line):
                    found.append((uri_of(p), i, u16len(text.split("\n")[i][:m.start()])))
    return sorted(found)


def group_rename():
    s = Session()
    d = s.open(rel("examples/shapes.mg"))
    r = s.req("textDocument/prepareRename", d, d.pos("fn Shape.grow", "grow"))
    eq("rename: prepare", r, {"range": d.rng("fn Shape.grow", "grow"), "placeholder": "grow"})
    eq("rename: prepare on a keyword", s.req("textDocument/prepareRename", d, d.pos("fn Shape.grow", "fn")), None)
    eq("rename: prepare on a built-in", s.req("textDocument/prepareRename", d, d.pos('println("total', "println")), None)
    r = s.req("textDocument/rename", d, d.pos("fn Shape.grow", "grow"), newName="scale")
    eq("rename: method", r, {"changes": {d.uri: [
        {"range": d.rng("fn Shape.grow", "grow"), "newText": "scale"},
        {"range": d.rng("shapes[i].grow", "grow"), "newText": "scale"}]}})
    r = s.req("textDocument/rename", d, d.pos("sum += measure(", "measure"), newName="f")
    eq("rename: parameter", r, {"changes": {d.uri: [
        {"range": d.rng("fn total(", "measure"), "newText": "f"},
        {"range": d.rng("sum += measure(", "measure"), "newText": "f"}]}})
    r = s.req("textDocument/rename", d, d.pos("sum += measure(", "measure"), newName="while")
    eq("rename: refuses a keyword", r.get("error", {}).get("code"), -32803)
    r = s.req("textDocument/rename", d, d.pos("sum += measure(", "measure"), newName="2x")
    eq("rename: refuses a non-identifier", r.get("error", {}).get("code"), -32803)
    # apply a rename and check that the compiler still accepts the program
    r = s.req("textDocument/rename", d, d.pos("fn Shape.area", "area"), newName="surface")
    edits = r["changes"][d.uri]
    text = apply_edits(d.text, edits)
    eq("rename: number of edits for Shape.area", len(edits), 3)
    tmp = tempfile.mkdtemp()
    try:
        open(os.path.join(tmp, "shapes.mg"), "w").write(text)
        out = subprocess.run([ARGS.compiler, "run", os.path.join(tmp, "shapes.mg")], capture_output=True, text=True,
                             env=dict(os.environ, MAGNESIUM_LIB=rel("lib")))
        orig = subprocess.run([ARGS.compiler, "run", rel("examples/shapes.mg")], capture_output=True, text=True)
        eq("rename: renamed program runs the same", (out.returncode, out.stdout), (orig.returncode, orig.stdout))
    finally:
        shutil.rmtree(tmp)
    # a variable that names an asm operand implicitly is `{x}` in the asm text, which rename does not edit
    d = s.open(rel("tests/cases/asm_basic.mg"))
    r = s.req("textDocument/rename", d, d.pos("fn popcount(x", "x"), newName="value")
    eq("rename: refuses an implicitly named asm operand", r.get("error", {}).get("code"), -32803)
    # an operand with a name of its own (`result = inout(reg) r`) does not stop the rename
    d = s.open(rel("tests/cases/lowlevel_syntax.mg"))
    r = s.req("textDocument/rename", d, d.pos("var r: i64 = x;", "r"), newName="acc")
    edits = r.get("result", r).get("changes", {}).get(d.uri, []) if isinstance(r, dict) else []
    eq("rename: an explicitly named asm operand's variable", len(edits), 4)  # (declaration, two asm blocks, return)
    tmp = tempfile.mkdtemp()
    try:
        open(os.path.join(tmp, "low.mg"), "w").write(apply_edits(d.text, edits))
        out = subprocess.run([ARGS.compiler, "run", os.path.join(tmp, "low.mg")], capture_output=True, text=True,
                             env=dict(os.environ, MAGNESIUM_LIB=rel("lib")))
        orig = subprocess.run([ARGS.compiler, "run", rel("tests/cases/lowlevel_syntax.mg")], capture_output=True, text=True)
        eq("rename: renamed asm program runs the same", (out.returncode, out.stdout), (orig.returncode, orig.stdout))
    finally:
        shutil.rmtree(tmp)
    s.end()


def apply_edits(text, edits):
    lines = text.split("\n")

    def off(p):
        line = lines[p["line"]]
        prefix_units = p["character"]
        # UTF-16 units to a str index
        k = 0
        units = 0
        while k < len(line) and units < prefix_units:
            units += u16len(line[k])
            k += 1
        return sum(len(l) + 1 for l in lines[:p["line"]]) + k

    for e in sorted(edits, key=lambda e: off(e["range"]["start"]), reverse=True):
        a, b = off(e["range"]["start"]), off(e["range"]["end"])
        text = text[:a] + e["newText"] + text[b:]
    return text


def group_formatting():
    s = Session()
    mgfmt = os.path.join(ARGS.work, "mgfmt")
    d = s.open(rel("examples/shapes.mg"))
    eq("formatting: a formatted file needs no edit", s.req("textDocument/formatting", d,
                                                           options={"tabSize": 4, "insertSpaces": True}), [])
    messy = "fn  main( ) {\nlet x=1+2 ;   // sum\n    if x>2{println( \"big\" ) ;}\n}\n"
    t = s.open("/nonexistent-dir/messy.mg", messy)
    r = s.req("textDocument/formatting", t, options={"tabSize": 4, "insertSpaces": True})
    want = subprocess.run([mgfmt], input=messy, capture_output=True, text=True).stdout
    eq("formatting: same as mgfmt", r, [{"range": t.full_range(), "newText": want}])
    broken = "fn main() {\n    let x = ;\n}\n"
    b = s.open("/nonexistent-dir/broken.mg", broken)
    eq("formatting: syntax error gives null", s.req("textDocument/formatting", b, options={"tabSize": 4, "insertSpaces": True}),
       None)
    u = s.open("/nonexistent-dir/utf.mg", "fn main() {\n    println(\"héllo \U0001F600\");   let y=2;\n}")
    r = s.req("textDocument/formatting", u, options={"tabSize": 4, "insertSpaces": True})
    eq("formatting: range over non-ASCII text", r[0]["range"] if r else None, u.full_range())
    eq("formatting: result", r[0]["newText"] if r else None,
       subprocess.run([mgfmt], input=u.text, capture_output=True, text=True).stdout)
    s.end()


def group_diagnostics():
    tmp = tempfile.mkdtemp()
    try:
        open(os.path.join(tmp, "util.mg"), "w").write("// helpers\nfn twice(x: i64) i64 { return 2 * x; }\n")
        main_text = 'import "util";\n\nfn main() {\n    let n: i64 = twice(3);\n    println(n);\n}\n'
        open(os.path.join(tmp, "main.mg"), "w").write(main_text)
        s = Session(root=tmp)
        d = s.open(os.path.join(tmp, "main.mg"))
        eq("diagnostics: a correct program", s.diagnostics(d), [])
        # an unsaved edit with an error: the editor's text is checked, not the file
        bad = main_text.replace("twice(3)", "twice(true)")
        s.change(d, bad)
        diags = s.diagnostics(d)
        want = compiler_errors(tmp, "main.mg", bad)
        eq("diagnostics: error in the unsaved text", [(x["range"]["start"], x["severity"], x["message"], x["source"]) for x in diags],
           [({"line": l - 1, "character": c - 1}, 1, m, "magnesium") for (l, c, m) in want])
        check("diagnostics: the compiler found an error", len(want) >= 1, want)
        s.change(d, main_text)
        eq("diagnostics: fixed again", s.diagnostics(d), [])
        # several errors at once (when the compiler reports several), with their "did you mean" help
        multi = ('import "util";\n\nfn main() {\n    let count = 1;\n    let x: i64 = cuont;\n    let y: bool = 3;\n'
                 '    z = twice(4);\n}\n')
        s.change(d, multi)
        diags = s.diagnostics(d)
        want = compiler_errors(tmp, "main.mg", multi)
        eq("diagnostics: every error the compiler reports (%d)" % len(want),
           [(x["range"]["start"], x["message"]) for x in diags], [({"line": l - 1, "character": c - 1}, m) for (l, c, m) in want])
        if compiler_has_check():
            check("diagnostics: the compiler reported several errors and a help line",
                  len(want) == 3 and "help: did you mean `count`?" in want[0][2], want)
        s.change(d, main_text)
        eq("diagnostics: fixed again after several", s.diagnostics(d), [])
        # non-ASCII before the error: the column is in UTF-16 units
        text = 'fn main() {\n    let s = "é\U0001F600"; let x: i64 = s;\n}\n'
        s.change(d, text)
        diags = s.diagnostics(d)
        line = text.split("\n")[1]
        eq("diagnostics: UTF-16 column after non-ASCII text", [x["range"] for x in diags],
           [{"start": {"line": 1, "character": u16len(line[:line.index("s;")])},
             "end": {"line": 1, "character": u16len(line[:line.index("s;") + 1])}}])
        # an error in an imported file is shown on the import
        u = s.open(os.path.join(tmp, "util.mg"))
        s.diagnostics(u)
        open(os.path.join(tmp, "util.mg"), "w").write("fn twice(x: i64) i64 { return 2 * y; }\n")
        s.change(d, main_text)
        diags = s.diagnostics(d)
        check("diagnostics: error in an imported file is shown at the import",
              len(diags) == 1 and diags[0]["range"]["start"]["line"] == 0 and "undefined" in diags[0]["message"].lower()
              or (len(diags) == 1 and diags[0]["range"]["start"]["line"] == 0 and "util.mg" in diags[0]["message"]), diags)
        open(os.path.join(tmp, "util.mg"), "w").write("// helpers\nfn twice(x: i64) i64 { return 2 * x; }\n")
        # a library file without main: no complaint about main
        lib = s.open(os.path.join(tmp, "lib.mg"), "fn helper() i64 { return 1; }\n")
        eq("diagnostics: a file without main", s.diagnostics(lib), [])
        # a part of a program that uses names it does not import (the program's main file imports both)
        open(os.path.join(tmp, "app.mg"), "w").write('import "helpers";\nimport "part";\nfn main() { run(); }\n')
        open(os.path.join(tmp, "helpers.mg"), "w").write("fn helper_fn(x: i64) i64 { return x + 1; }\n")
        part_text = "fn run() {\n    let v = helper_fn(1);\n    println(v);\n}\n"
        open(os.path.join(tmp, "part.mg"), "w").write(part_text)
        part = s.open(os.path.join(tmp, "part.mg"))
        probe = subprocess.run([ARGS.compiler, "check", os.path.join(tmp, "app.mg"), "--stdin-for", os.path.join(tmp, "part.mg")],
                               input=part_text, capture_output=True, text=True)
        if probe.returncode == 0:
            eq("diagnostics: a part of a program is checked inside it (check --stdin-for)", s.diagnostics(part), [])
            bad_part = part_text.replace("helper_fn(1)", "helper_fn(1, 2)")
            s.change(part, bad_part)
            out = subprocess.run([ARGS.compiler, "check", os.path.join(tmp, "app.mg"), "--stdin-for",
                                  os.path.join(tmp, "part.mg")], input=bad_part, capture_output=True, text=True)
            want = [(int(m.group(1)), int(m.group(2)), m.group(3)) for m in
                    re.finditer(r"^.*part\.mg:(\d+):(\d+): error: (.*)$", out.stderr + out.stdout, re.M)]
            eq("diagnostics: an error in the unsaved text of a part", [(x["range"]["start"], x["message"]) for x in s.diagnostics(part)],
               [({"line": l - 1, "character": c - 1}, m) for (l, c, m) in want])
            check("diagnostics: the compiler found the wrong number of arguments", len(want) == 1, want)
        else:
            diags = s.diagnostics(part)
            check("diagnostics: a part of a program, checked alone (compiler without --stdin-for)",
                  any("helper_fn" in x["message"] for x in diags), diags)
        # a document that is not a file
        un = s.open("untitled:Untitled-1", "fn main() { let x: u8 = 300; }\n", uri="untitled:Untitled-1")
        diags = s.diagnostics(un)
        want = compiler_errors(tmp, "untitled.mg", "fn main() { let x: u8 = 300; }\n")
        eq("diagnostics: an untitled document", [(x["range"]["start"], x["message"]) for x in diags],
           [({"line": l - 1, "character": c - 1}, m) for (l, c, m) in want])
        # closing clears the diagnostics
        s.c.notify("textDocument/didClose", {"textDocument": {"uri": un.uri}})
        eq("diagnostics: cleared on close", s.diagnostics(un), [])
        s.end()
    finally:
        shutil.rmtree(tmp)


def compiler_has_check():
    if not hasattr(ARGS, "has_check"):
        tmp = tempfile.mkdtemp()
        p = os.path.join(tmp, "x.mg")
        open(p, "w").write("fn f() { }\n")
        out = subprocess.run([ARGS.compiler, "check", p], capture_output=True, text=True)
        ARGS.has_check = out.returncode == 0
        shutil.rmtree(tmp)
    return ARGS.has_check


def compiler_errors(tmp, name, text):
    """What the compiler says about `text` saved as tmp/name: [(line, col, message)], each message
    followed by its `= help:` lines, as mglsp is expected to show them."""
    p = os.path.join(tmp, "_oracle_" + name)
    open(p, "w").write(text)
    if compiler_has_check():
        cmd = [ARGS.compiler, "check", p]
    else:
        cmd = [ARGS.compiler, "build", p, "-o", "/dev/null"]
    out = subprocess.run(cmd, capture_output=True, text=True)
    os.unlink(p)
    errs = []
    for line in (out.stderr + out.stdout).split("\n"):
        m = re.match(r"^(.*):(\d+):(\d+): error: (.*)$", line)
        if m and m.group(1) == p:
            errs.append([int(m.group(2)), int(m.group(3)), m.group(4)])
        h = re.match(r"^ += (help: .*)$", line)
        if h and errs:
            errs[-1][2] += "\n" + h.group(1)
    return [tuple(e) for e in errs]


def group_encoding():
    text = ('// été 中文 \U0001F600\nstruct S { a: i64 }\n'
            'fn main() {\n    let s = "\U0001F600\U0001F600"; var v = S { a: 1 }; let q = v.a;\n}\n')
    for utf8 in (False, True):
        tag = "utf-8" if utf8 else "utf-16"
        s = Session(utf8=utf8)
        eq("encoding %s: negotiated" % tag, s.init_result["result"]["capabilities"]["positionEncoding"], tag)
        d = s.open("/nonexistent-dir/enc.mg", text)
        r = s.req("textDocument/definition", d, d.pos("let q = v.a;", "a"))
        eq("encoding %s: definition target" % tag, r, d.loc("struct S { a: i64 }", "a"))
        r = s.req("textDocument/hover", d, d.pos("let q = v.a;", "v"))
        eq("encoding %s: hover range after emoji" % tag, r["range"] if r else None, d.rng("let q = v.a;", "v"))
        r = s.req("textDocument/references", d, d.pos("v = S {", "v"), context={"includeDeclaration": True})
        eq("encoding %s: references after emoji" % tag, r, [d.loc("v = S {", "v"), d.loc("let q = v.a;", "v")])
        # a position inside a surrogate pair or past the end of a line is clamped, not a crash
        line = d.find("let s =")[0]
        r = s.req("textDocument/hover", d, {"line": line, "character": 14 if not utf8 else 15})
        check("encoding %s: position inside a character" % tag, r is None or "contents" in r, r)
        r = s.req("textDocument/hover", d, {"line": line, "character": 10000})
        check("encoding %s: position past the end of the line" % tag, r is None or "contents" in r, r)
        s.end()


def group_multidoc():
    tmp = tempfile.mkdtemp()
    try:
        a_path = os.path.join(tmp, "a.mg")
        b_path = os.path.join(tmp, "b.mg")
        open(a_path, "w").write("fn helper() i64 { return 1; }\n")
        open(b_path, "w").write('import "a";\nfn main() { let x = helper(); }\n')
        s = Session(root=tmp)
        a = s.open(a_path)
        b = s.open(b_path)
        # edit a.mg in the editor without saving: b.mg sees the new text
        s.change(a, "// moved down\n\nfn helper() i64 { return 1; }\n")
        r = s.req("textDocument/definition", b, b.pos("let x = helper", "helper"))
        eq("multiple documents: unsaved text of an imported document", r, a.loc("fn helper", "helper"))
        s.c.notify("textDocument/didClose", {"textDocument": {"uri": a.uri}})
        r = s.req("textDocument/definition", b, b.pos("let x = helper", "helper"))
        eq("multiple documents: after close, the file on disk", r, Doc(a_path).loc("fn helper", "helper"))
        r = s.req("textDocument/hover", a, {"line": 0, "character": 0})
        eq("multiple documents: request on a closed document", r.get("error", {}).get("code") if r else None, -32602)
        # incremental changes (a range replaced), although the server asks for whole texts
        v = s.next_version[b.uri]
        s.next_version[b.uri] = v + 1
        line = b.find("let x = helper")[0]
        col = b.col(line, b.lines[line].index("helper"))
        s.c.notify("textDocument/didChange", {"textDocument": {"uri": b.uri, "version": v}, "contentChanges": [
            {"range": {"start": {"line": line, "character": col}, "end": {"line": line, "character": col + 6}}, "text": "x_y"},
            {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 0}}, "text": "// \U0001F600\n\n\n"}]})
        b.text = "// \U0001F600\n\n\n" + b.text.replace("helper()", "x_y()")
        b.lines = b.text.split("\n")
        r = s.req("textDocument/hover", b, b.pos("fn main", "main"))
        eq("multiple documents: incremental changes applied", r["range"] if r else None, b.rng("fn main", "main"))
        r = s.req("textDocument/formatting", b, options={"tabSize": 4, "insertSpaces": True})
        eq("multiple documents: text after incremental changes", r,
           [{"range": b.full_range(),
             "newText": subprocess.run([os.path.join(ARGS.work, "mgfmt")], input=b.text, capture_output=True, text=True).stdout}])
        # many documents open at once
        docs = []
        for i in range(30):
            p = os.path.join(tmp, "m%d.mg" % i)
            docs.append(s.open(p, "fn f%d() i64 { return %d; }\nfn main() { let v = f%d(); }\n" % (i, i, i)))
        ok = True
        for i, dd in enumerate(docs):
            r = s.req("textDocument/definition", dd, dd.pos("let v = f%d" % i, "f%d" % i))
            ok = ok and r == dd.loc("fn f%d" % i, "f%d" % i)
        check("multiple documents: 30 documents answer for themselves", ok)
        s.end()
    finally:
        shutil.rmtree(tmp)


def group_recovery():
    s = Session()
    base = open(rel("examples/shapes.mg")).read()
    d = s.open(rel("examples/shapes.mg"))
    # 1. typing a member access in the middle of a function, without `;`
    t = base.replace("    self.h *= factor;\n", "    self.h *= factor;\n    self.\n")
    s.change(d, t)
    r = s.req("textDocument/completion", d, d.pos("    self.\n".rstrip("\n"), "self.", end=True) if False else
              {"line": d.find("    self.h *= factor;")[0] + 1, "character": 9})
    eq("recovery: completion after a dangling `self.`", labels(r), ["kind", "w", "h", "circle", "rect", "area", "grow"])
    r = s.req("textDocument/definition", d, d.pos("shapes[i].grow(2.0)", "grow"))
    eq("recovery: definition after the broken function", r, d.loc("fn Shape.grow", "grow"))
    # 2. an unclosed function body: the next functions are still found
    t = base.replace("    return self.w * self.h;\n}", "    return self.w * self.h;\n", 1)
    s.change(d, t)
    r = s.req("textDocument/documentSymbol", d)
    eq("recovery: outline with a missing `}`", [x["name"] for x in r],
       ["Kind", "Shape", "Shape.circle", "Shape.rect", "Shape.area", "Shape.grow", "total", "main"])
    r = s.req("textDocument/hover", d, d.pos("return sum;", "sum"))
    eq("recovery: hover in a later function", r["contents"]["value"] if r else None, "```magnesium\nvar sum: f64\n```")
    # 3. an unterminated string and an unclosed call
    t = base.replace('println("total area: ", total(&shapes, 3, Shape.area));',
                     'println("total area: , total(&shapes, 3\n    let zz = 1;')
    s.change(d, t)
    r = s.req("textDocument/definition", d, d.pos("shapes[i].grow(2.0)", "grow"))
    eq("recovery: after an unterminated string", r, d.loc("fn Shape.grow", "grow"))
    names = labels(s.req("textDocument/completion", d, d.pos("for i in 0..3 { shapes", "shapes", end=True)))
    check("recovery: completion sees locals after the broken line", "zz" in names and "shapes" in names, names)
    # 4. garbage between declarations, a stray `}`, half a struct
    t = "}\n@@ ###\nstruct Half { a: i64,\nfn after(x: i64) i64 { return x; }\nfn main() { let y = after(1); }\n"
    s.change(d, t)
    r = s.req("textDocument/definition", d, d.pos("let y = after(1)", "after"))
    eq("recovery: declarations after garbage", r, d.loc("fn after", "after"))
    eq("recovery: outline after garbage", [x["name"] for x in s.req("textDocument/documentSymbol", d)], ["Half", "after", "main"])
    # 5. deep nesting and long chains are refused, not a crash
    for name, t in [("parentheses", "fn main() { let x = " + "(" * 5000 + "1" + ")" * 5000 + "; }\n"),
                    ("blocks", "fn main() " + "{" * 5000 + "}" * 5000 + "\n"),
                    ("field chain", "fn main() { let x = a" + ".b" * 20000 + "; }\n"),
                    ("operators", "fn main() { let x = 1" + " + 1" * 20000 + "; }\n"),
                    ("unclosed blocks", "fn main() " + "{ if x " * 3000 + "\n"),
                    ("types", "var g: " + "*" * 5000 + "i64;\n"),
                    ("one long line with 5000 functions", "/* \U0001F600 */ " + " ".join("fn f%d(x: i64) i64 { return x; }" % i
                                                                                  for i in range(5000))),
                    ("empty", ""), ("only a comment", "/* unterminated"), ("NUL bytes", "fn main() {\u0000 let x = 1; }\n")]:
        s.change(d, t)
        t0 = time.time()
        r = s.req("textDocument/documentSymbol", d)
        if "5000" in name:
            check("recovery: outline of one long line in under 5 s (%.2f s)" % (time.time() - t0), time.time() - t0 < 5)
            eq("recovery: outline of one long line, last range", r[-1]["selectionRange"] if r else None,
               {"start": {"line": 0, "character": u16len(t[:t.rindex("f4999")])},
                "end": {"line": 0, "character": u16len(t[:t.rindex("f4999") + 5])}})
        r2 = s.req("textDocument/hover", d, {"line": 0, "character": 15})
        r3 = s.req("textDocument/completion", d, {"line": 0, "character": 20})
        check("recovery: %s" % name, isinstance(r, list) and "error" not in (r2 or {}) and isinstance(r3, dict), (r, r2))
    s.end()


# ---------------------------------------------------------------- fuzzing

TOKENS = ["fn", "let", "var", "{", "}", "(", ")", "[", "]", ";", ",", ".", "..", "=", "==", "+", "*", "&", "if", "else",
          "while", "for", "in", "match", "=>", "struct", "enum", "import", "\"", "'", "/*", "*/", "//", "\n", " ", "x",
          "self", "return", "as", "i64", "*u8", "é", "\U0001F600", "0x", "1.5e", "type", "defer", ":", "\\"]


def fuzz_edit(rng, text, corpus):
    n = len(text)
    op = rng.randrange(6)
    a = rng.randrange(n + 1) if n else 0
    if op == 0:  # delete a span
        b = min(n, a + rng.randrange(1, 40))
        return text[:a] + text[b:]
    if op == 1:  # insert a token
        return text[:a] + rng.choice(TOKENS) + text[a:]
    if op == 2:  # insert a piece of another file
        src = rng.choice(corpus)
        i = rng.randrange(len(src) + 1)
        return text[:a] + src[i:i + rng.randrange(1, 200)] + text[a:]
    if op == 3:  # swap two lines
        lines = text.split("\n")
        if len(lines) > 2:
            i, j = rng.randrange(len(lines)), rng.randrange(len(lines))
            lines[i], lines[j] = lines[j], lines[i]
        return "\n".join(lines)
    if op == 4:  # duplicate a span
        b = min(n, a + rng.randrange(1, 300))
        return text[:b] + text[a:b] + text[b:]
    return text[:a] + chr(rng.choice([0, 9, 13, 127, 0xe9, 0x4e2d, 0x1F600, 0xFFFD])) + text[a:]


def group_fuzz():
    rng = random.Random(ARGS.seed)
    corpus_files = sorted(
        [os.path.join("examples", f) for f in os.listdir(rel("examples")) if f.endswith(".mg")] +
        [os.path.join("lib/std", f) for f in os.listdir(rel("lib/std")) if f.endswith(".mg")] +
        [os.path.join("apps/mgfmt", f) for f in os.listdir(rel("apps/mgfmt")) if f.endswith(".mg")])
    corpus = [open(rel(f), encoding="utf-8").read() for f in corpus_files]
    s = Session()
    start = time.time()
    count = 0
    methods = ["textDocument/hover", "textDocument/definition", "textDocument/completion", "textDocument/documentSymbol",
               "textDocument/references", "textDocument/prepareRename", "textDocument/formatting", "textDocument/rename"]
    docs = []
    for k in range(3):
        f = rng.choice(corpus_files)
        docs.append(s.open(rel(f) if k == 0 else "/nonexistent-dir/fuzz%d.mg" % k, open(rel(f), encoding="utf-8").read()))
    worst = 0.0
    try:
        for i in range(ARGS.fuzz):
            d = rng.choice(docs)
            text = d.text
            for _ in range(rng.randrange(1, 4)):
                text = fuzz_edit(rng, text, corpus)
            if len(text) > 400000:
                text = text[:400000]
            s.change(d, text)
            m = rng.choice(methods)
            lines = d.lines
            line = rng.randrange(len(lines) + 1)
            ch = rng.randrange(len(lines[line]) + 3) if line < len(lines) else 0
            if rng.random() < 0.7 and line < len(lines):  # mostly on a name, or right after a `.`
                spots = [m.start() + rng.randrange(len(m.group()) + 1) for m in re.finditer(r"[A-Za-z_]\w*\.?", lines[line])]
                if spots:
                    ch = u16len(lines[line][:rng.choice(spots)])
            extra = {}
            if m == "textDocument/references":
                extra["context"] = {"includeDeclaration": rng.random() < 0.5}
            if m == "textDocument/rename":
                extra["newName"] = rng.choice(["renamed", "x2", "while", ""])
            if m == "textDocument/formatting":
                extra["options"] = {"tabSize": 4, "insertSpaces": True}
            t0 = time.time()
            r = s.c.request(m, dict({"textDocument": {"uri": d.uri}, "position": {"line": line, "character": ch}}, **extra),
                            timeout=60)
            worst = max(worst, time.time() - t0)
            if "error" in r and r["error"]["code"] != -32803:
                check("fuzz: unexpected error response", False, (m, r))
            count += 1
            if s.c.proc.poll() is not None:
                break
    except LspError as e:
        check("fuzz: server alive", False, "after %d requests: %s; stderr: %s" % (count, e, s.c.proc.stderr.read()[-2000:]))
        return
    check("fuzz: %d random edits answered" % ARGS.fuzz, count == ARGS.fuzz, count)
    rss = rss_mb(s.c.proc.pid)
    check("fuzz: memory stays bounded (%.0f MB resident)" % rss, rss < 400, rss)
    r, status = s.end()
    eq("fuzz: clean exit", status, 0)
    print("fuzz: %d edits+requests in %.1f s, slowest answer %.2f s, %.0f MB resident" %
          (count, time.time() - start, worst, rss))


def rss_mb(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out) / 1024 if out else 0.0


def group_memory():
    """The same work over and over must not make the server grow: no memory leaks per request."""
    s = Session()
    d = s.open(rel("examples/shapes.mg"))
    base = d.text
    broken = base.replace("    return self.w * self.h;\n}", "    return self.w * self.h;\n    \"unterminated\n", 1)

    def round_(i):
        s.change(d, broken if i % 2 else base)
        s.req("textDocument/hover", d, d.pos("shapes[i].grow(2.0)", "grow"))
        s.req("textDocument/completion", d, d.pos("return PI * self.w", "self.", end=True))
        s.req("textDocument/definition", d, d.pos("return PI *", "PI"))
        s.req("textDocument/references", d, d.pos("fn Shape.grow", "grow"), context={"includeDeclaration": True})
        s.req("textDocument/formatting", d, options={"tabSize": 4, "insertSpaces": True})
        s.req("textDocument/documentSymbol", d)
        if i % 10 == 0:
            s.diagnostics(d)  # let the compiler run too

    for i in range(40):
        round_(i)
    first = rss_mb(s.c.proc.pid)
    for i in range(40, 240):
        round_(i)
    last = rss_mb(s.c.proc.pid)
    check("memory: 200 more rounds of requests grow the server by less than 4 MB (%.1f -> %.1f MB)" % (first, last),
          last - first < 4, (first, last))
    s.end()


def group_clos():
    """Tuples and closures: closure parameters, local functions, destructured names, tuple patterns."""
    s = Session()
    src = ("import \"std/option\";\n"
           "fn apply(f: |i64| i64, x: i64) i64 { return f(x); }\n"
           "fn main() {\n"
           "    let k = 10;\n"
           "    let add = |x: i64| x + k;\n"
           "    let (q, (r, _)) = (7, (8, 9));\n"
           "    var total = q + r;\n"
           "    for (a, b) in [(1, 2), (3, 4)] { total += a * b; }\n"
           "    fn walk(i: i64) i64 {\n"
           "        if i == 0 { return k; }\n"
           "        return walk(i - 1);\n"
           "    }\n"
           "    let sq = fn(y: i64) i64 { return y * y; };\n"
           "    match (q, Option.Some(r)) {\n"
           "        (n, Some(m)) => { total += n + m; }\n"
           "        _ => {}\n"
           "    }\n"
           "    println(add(1), apply(|z| z * 2, total), walk(3), sq(4));\n"
           "}\n")
    d = s.open("/nonexistent-dir/clos.mg", src)

    def defn(name, pos, want):
        eq("definition: " + name, s.req("textDocument/definition", d, pos), want)

    defn("closure parameter", d.pos("let add = |x: i64| x + k;", "x", k=1), d.loc("let add = |x: i64|", "x"))
    defn("variable captured by a closure", d.pos("let add = |x: i64| x + k;", "k"), d.loc("let k = 10;", "k"))
    defn("name of a destructuring let", d.pos("var total = q + r;", "q"), d.loc("let (q, (r, _))", "q"))
    defn("nested name of a destructuring let", d.pos("var total = q + r;", "r"), d.loc("let (q, (r, _))", "r"))
    defn("name of a for tuple pattern", d.pos("total += a * b;", "b"), d.loc("for (a, b) in", "b"))
    defn("local function from its own body", d.pos("return walk(i - 1);", "walk"), d.loc("fn walk(i: i64)", "walk"))
    defn("parameter of a local function", d.pos("return walk(i - 1);", "i"), d.loc("fn walk(i: i64)", "i"))
    defn("capture in a local function", d.pos("if i == 0 { return k; }", "k"), d.loc("let k = 10;", "k"))
    defn("local function after it", d.pos("walk(3), sq(4)", "walk"), d.loc("fn walk(i: i64)", "walk"))
    defn("parameter of a fn literal", d.pos("return y * y;", "y"), d.loc("let sq = fn(y: i64)", "y"))
    defn("binding in a tuple pattern", d.pos("total += n + m;", "n"), d.loc("(n, Some(m)) =>", "n"))
    defn("binding in a variant inside a tuple pattern", d.pos("total += n + m;", "m"), d.loc("(n, Some(m)) =>", "m"))
    defn("closure parameter without a type", d.pos("apply(|z| z * 2", "z", k=1), d.loc("apply(|z| z * 2", "z"))
    r = s.req("textDocument/hover", d, d.pos("walk(3), sq(4)", "walk"))
    eq("hover: local function", r["contents"]["value"] if r else None, "```magnesium\nfn walk(i: i64) i64\n```")
    r = s.req("textDocument/hover", d, d.pos("return y * y;", "y"))
    eq("hover: parameter of a fn literal", r["contents"]["value"] if r else None, "```magnesium\n(parameter) y: i64\n```")
    r = s.req("textDocument/completion", d, d.pos("if i == 0 { return k; }", "k", end=True))
    names = [i["label"] for i in r["items"]] if r else []
    check("completion: captures and the local function's parameter", all(n in names for n in ["k", "i", "walk", "q", "r"]), names)
    s.end()


def build_tools(work):
    """mgfmt, for comparing formatting results."""
    subprocess.run([ARGS.compiler, "build", rel("apps/mgfmt/mgfmt.mg"), "-o", os.path.join(work, "mgfmt")], check=True)


GROUPS = [("parser", group_parser), ("lifecycle", group_lifecycle), ("symbols", group_symbols), ("definition", group_definition),
          ("hover", group_hover), ("completion", group_completion), ("signature", group_signature), ("references", group_references),
          ("rename", group_rename), ("formatting", group_formatting), ("diagnostics", group_diagnostics),
          ("encoding", group_encoding), ("multidoc", group_multidoc), ("recovery", group_recovery), ("memory", group_memory),
          ("clos", group_clos), ("fuzz", group_fuzz)]


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--mglsp", required=True)
    ap.add_argument("--compiler", required=True)
    ap.add_argument("--fuzz", type=int, default=300)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--only", default="")
    ARGS = ap.parse_args()
    ARGS.mglsp = os.path.abspath(ARGS.mglsp)
    ARGS.compiler = os.path.abspath(ARGS.compiler)
    ARGS.work = tempfile.mkdtemp()
    try:
        build_tools(ARGS.work)
        for name, fn in GROUPS:
            if ARGS.only and name not in ARGS.only.split(","):
                continue
            before = len(FAILED), PASSED
            t0 = time.time()
            try:
                fn()
            except (LspError, KeyError, TypeError, IndexError, AttributeError) as e:
                check("%s: crashed the test (%s: %s)" % (name, type(e).__name__, e), False)
            print("%-12s %3d passed, %d failed  (%.1f s)" % (name, PASSED - before[1], len(FAILED) - before[0], time.time() - t0))
    finally:
        shutil.rmtree(ARGS.work)
    print("check_lsp: %d passed, %d failed" % (PASSED, len(FAILED)))
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
