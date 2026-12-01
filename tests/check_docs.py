#!/usr/bin/env python3
"""Check the documentation: every complete program in it must compile and
behave as shown, and every link between documents must resolve.

    python3 tests/check_docs.py [--magnesium PATH] [--links-only] [FILE.md ...]

Programs. A fenced block tagged ```rust that contains `fn main` is a complete
program: it is compiled with `magnesium build`, run from the project root, and
must exit with status 0. If the next fenced block after it (not counting
```sh blocks, which show the commands) is tagged ```text, that block is the
expected output (stdout and stderr together) and must match exactly. Blocks without `fn main` are fragments and are skipped.

An HTML comment on the line just before the opening fence changes this:

    <!-- check: skip -->                  not compiled at all
    <!-- check: name=geometry.mg -->      saved under that name in the document's
                                          scratch directory, so later programs in
                                          the same document can `import` it (a
                                          block with a name but no `fn main` is
                                          only saved)
    <!-- check: args="a b" -->            command-line arguments for the program;
                                          `{tmp}` stands for a scratch directory
    <!-- check: stdin="one\ntwo\n" -->    text fed to standard input
    <!-- check: exit=3 -->                expected exit status
    <!-- check: error="text" -->          must FAIL to compile, with `text` in
                                          the error message
    <!-- check: nocompare -->             run, but do not compare the output

Several may be combined: <!-- check: args="x" exit=1 -->.

Links. Every relative Markdown link [text](path#anchor) must point at an
existing file, and an anchor must match a heading of that file (GitHub's
heading-id rules). Pages that other contributors are still writing are listed
in PENDING and only produce a warning while they do not exist.
"""
import argparse
import os
import re
import shlex
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

# Reference pages for standard-library modules that are being written in
# parallel; a link to one of them is a warning, not an error, until it exists.
PENDING = set()  # e.g. {os.path.join("docs", "std", "newmodule.md")} while that page is being written

FENCE = re.compile(r"^(\s*)(```+|~~~+)\s*([A-Za-z0-9_+-]*)")
DIRECTIVE = re.compile(r"^\s*<!--\s*check:(.*?)-->\s*$")


def default_files():
    out = []
    for base, _, files in os.walk(os.path.join(ROOT, "docs")):
        out += [os.path.join(base, f) for f in files if f.endswith(".md")]
    for f in ["README.md", "ROADMAP.md", "CONTRIBUTING.md", "CHANGELOG.md", os.path.join("editors", "README.md"),
              os.path.join("editors", "vscode", "README.md")]:
        if os.path.exists(os.path.join(ROOT, f)):
            out.append(os.path.join(ROOT, f))
    return sorted(out)


def parse_blocks(text):
    """Yield (line_number, info, body, directive_text) for every fenced block."""
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        m = FENCE.match(lines[i])
        if not m:
            i += 1
            continue
        fence, info, start = m.group(2), m.group(3), i
        directive = ""
        j = i - 1
        if j >= 0:
            d = DIRECTIVE.match(lines[j])
            if d:
                directive = d.group(1).strip()
        body = []
        i += 1
        while i < len(lines) and not lines[i].strip().startswith(fence[0] * len(fence)):
            body.append(lines[i])
            i += 1
        i += 1
        yield start + 1, info, "\n".join(body), directive


def parse_directive(s):
    opts = {}
    for tok in shlex.split(s):
        k, _, v = tok.partition("=")
        opts[k] = v.encode().decode("unicode_escape") if v else True
    return opts


def check_programs(path, mg, scratch):
    with open(path, encoding="utf-8") as f:
        text = f.read()
    blocks = list(parse_blocks(text))
    rel = os.path.relpath(path, ROOT)
    workdir = os.path.join(scratch, re.sub(r"[^A-Za-z0-9]+", "_", rel))
    os.makedirs(workdir, exist_ok=True)
    checked, failures, count = 0, [], 0
    for idx, (line, info, body, directive) in enumerate(blocks):
        if info != "rust":
            continue
        opts = parse_directive(directive)
        if "skip" in opts:
            continue
        is_program = re.search(r"\bfn\s+main\s*\(", body) is not None
        if "name" in opts:
            with open(os.path.join(workdir, opts["name"]), "w", encoding="utf-8") as f:
                f.write(body + "\n")
        if not is_program:
            continue
        count += 1
        where = "%s:%d" % (rel, line)
        src = os.path.join(workdir, opts.get("name") or "prog%d.mg" % count)
        exe = os.path.join(workdir, "prog%d" % count)
        if "name" not in opts:
            with open(src, "w", encoding="utf-8") as f:
                f.write(body + "\n")
        build = subprocess.run([mg, "build", src, "-o", exe], cwd=ROOT, capture_output=True, text=True)
        if "error" in opts:
            if build.returncode == 0:
                failures.append("%s: compiled, but the document says it is rejected with: %s" % (where, opts["error"]))
            elif opts["error"] not in build.stderr:
                failures.append("%s: expected the error %r, got: %s" % (where, opts["error"], build.stderr.strip()))
            else:
                checked += 1
            continue
        if build.returncode != 0:
            failures.append("%s: does not compile:\n%s" % (where, build.stderr.rstrip()))
            continue
        args = [x.replace("{tmp}", workdir) for x in shlex.split(opts["args"])] if "args" in opts else []
        try:
            run = subprocess.run([exe] + args, cwd=ROOT, input=(opts.get("stdin") or "").encode(),
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
        except subprocess.TimeoutExpired:
            failures.append("%s: timed out" % where)
            continue
        out = run.stdout.decode("utf-8", "replace")
        want_exit = int(opts.get("exit", 0))
        if run.returncode != want_exit:
            failures.append("%s: exit status %d, expected %d\n%s" % (where, run.returncode, want_exit, out))
            continue
        later = [b for b in blocks[idx + 1:] if b[1] != "sh"]
        nxt = later[0] if later else None
        if nxt and nxt[1] == "text" and "nocompare" not in opts:
            want = nxt[2] + "\n"
            if out != want and out.rstrip("\n") != nxt[2].rstrip("\n"):
                failures.append("%s: output differs from the text block at line %d\n--- expected\n%s--- got\n%s"
                                % (where, nxt[0], want, out))
                continue
        checked += 1
    return count, checked, failures


def slug(heading):
    h = re.sub(r"`|\*\*|__|\[|\]\([^)]*\)", "", heading.strip().lower())
    h = re.sub(r"[^\w\- ]", "", h)
    return h.replace(" ", "-")


def anchors_of(path):
    seen, out = {}, set()
    in_code = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            if FENCE.match(line):
                in_code = not in_code
                continue
            m = re.match(r"^#{1,6}\s+(.*?)\s*#*\s*$", line)
            if m and not in_code:
                s = slug(m.group(1))
                n = seen.get(s, 0)
                seen[s] = n + 1
                out.add(s if n == 0 else "%s-%d" % (s, n))
            for a in re.findall(r'<a\s+(?:name|id)="([^"]+)"', line):
                out.add(a)
    return out


LINK = re.compile(r"(?<!\!)\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")


def check_links(path):
    errors, warnings = [], []
    rel = os.path.relpath(path, ROOT)
    in_code = False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()
    for n, line in enumerate(lines, 1):
        if FENCE.match(line):
            in_code = not in_code
            continue
        if in_code:
            continue
        stripped = re.sub(r"`[^`]*`", "", line)
        for target in LINK.findall(stripped):
            if re.match(r"^[a-z]+:", target):
                continue  # http:, https:, mailto:
            file_part, _, anchor = target.partition("#")
            dest = os.path.normpath(os.path.join(os.path.dirname(path), file_part)) if file_part else path
            where = "%s:%d: %s" % (rel, n, target)
            if not os.path.exists(dest):
                if os.path.relpath(dest, ROOT) in PENDING:
                    warnings.append(where + " (page not written yet)")
                else:
                    errors.append(where + " (no such file)")
                continue
            if anchor and dest.endswith(".md") and anchor not in anchors_of(dest):
                errors.append(where + " (no such heading)")
    return errors, warnings


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--magnesium", default=os.path.join(ROOT, "magnesium"))
    ap.add_argument("--links-only", action="store_true")
    ap.add_argument("files", nargs="*")
    a = ap.parse_args()
    files = [os.path.abspath(f) for f in a.files] or default_files()
    mg = os.path.abspath(a.magnesium)
    total = checked = 0
    failures, link_errors, link_warnings = [], [], []
    with tempfile.TemporaryDirectory() as scratch:
        for f in files:
            if not a.links_only:
                c, k, fl = check_programs(f, mg, scratch)
                total += c
                checked += k
                failures += fl
            e, w = check_links(f)
            link_errors += e
            link_warnings += w
    for msg in failures:
        print("FAIL " + msg)
    for msg in link_errors:
        print("FAIL link " + msg)
    for msg in link_warnings:
        print("warn link " + msg)
    if not a.links_only:
        print("%d of %d documented programs behave as shown" % (checked, total))
    print("%d broken links, %d links to pages not written yet" % (len(link_errors), len(link_warnings)))
    return 1 if failures or link_errors else 0


if __name__ == "__main__":
    sys.exit(main())
