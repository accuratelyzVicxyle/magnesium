#!/bin/sh
# Checks mgfmt, the Magnesium formatter (apps/mgfmt), against every .mg file in the repository.
#
# All files under lib/std, examples, bench, tests/cases and apps are copied to a scratch tree
# (nothing in the repository is touched) and formatted there in place. For each file:
#
#   accept      mgfmt takes it without an error
#   stable      formatting the formatted file changes nothing (and one pass was enough)
#   tokens      original and formatted file are the same token for token; checked by a small
#               independent tokenizer (Python), ignoring whitespace, comments and optional commas
#   comments    no comment was lost or altered (compared as multisets)
#
# and for each program (a file with `fn main`), built for macOS and for Linux:
#
#   binary      the formatted program compiles to a byte-identical executable; the scratch tree
#               carries its own formatted copy of lib/std (MAGNESIUM_LIB), so the library modules
#               are covered through the programs that import them. The one thing in an
#               executable that depends on layout is the source line a failed run-time check
#               (index, slice, assert) reports; both builds are made with
#               MAGNESIUM_FIXED_LINES=1, which makes the compiler report line 0 instead
#   grouping    `mgfmt --parens` output (every operator expression parenthesized the way mgfmt's
#               parser grouped it) also compiles to the same executable: mgfmt's parser and the
#               compiler's agree on precedence and associativity
#
# Each file is also torn apart and put back together (again by an independent Python script):
#
#   layout      three re-laid-out copies - one token per line; everything on one line; random
#               line breaks, blanks and extra comments between the tokens - must be accepted,
#               come out as the same tokens and comments, and be stable
#
# Then the parser is compared with the compiler's on bad input (the compiler can report several
# errors; mgfmt reports the first, so the compiler runs with --max-errors 1):
#
#   errors      each tests/errors/*.mg that the compiler rejects for its syntax is rejected by
#               mgfmt with the same diagnostic; the others, which only fail later (types, names,
#               a missing import: mgfmt does not follow imports), are accepted
#   syntax      a list of malformed snippets, one or more for every error the compiler's lexer and
#               parser can report: mgfmt and the compiler print identical diagnostics
#   nesting     the compiler refuses code nested more than 1500 levels deep. For 29 ways of
#               nesting (blocks, else-if chains, parentheses, operators, calls, types, ...) the
#               depth at which the compiler starts to refuse is searched for; mgfmt must format
#               everything below it, stably, and refuse from there on with the same diagnostic
#
# LINUX=1   also cross-compile mgfmt for Linux, run it in a Docker container (alpine) over the
#           same files and require byte-identical output
# KEEP=1    keep the scratch directory and print its path
cd "$(dirname "$0")/.." || exit 1
MAGNESIUM=${MAGNESIUM:-./magnesium}
tmp=$(mktemp -d)
if [ -n "$KEEP" ]; then echo "scratch directory: $tmp"; else trap 'rm -rf "$tmp"' EXIT; fi
fail=0
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

if ! "$MAGNESIUM" build apps/mgfmt/mgfmt.mg -o "$tmp/mgfmt" 2>"$tmp/err"; then
    echo "FAIL mgfmt does not compile"; head -5 "$tmp/err"; exit 1
fi
MGFMT="$tmp/mgfmt"

# ---------------------------------------------------------------- the scratch tree
files=$(find lib/std examples bench tests/cases apps -name '*.mg' | sort)
for f in $files; do
    mkdir -p "$tmp/orig/$(dirname "$f")" "$tmp/tree/$(dirname "$f")"
    cp "$f" "$tmp/orig/$f"
    cp "$f" "$tmp/tree/$f"
done
programs=$(grep -l '^fn main(' $files)
nfiles=$(echo "$files" | wc -l | tr -d ' ')
nprogs=$(echo "$programs" | wc -l | tr -d ' ')

# build every program in the tree for both targets into $tmp/bin/<label>/
build_tree() {
    mkdir -p "$tmp/bin/$1"
    for p in $programs; do
        for t in macos linux; do
            out="$tmp/bin/$1/$t-$(echo "$p" | tr '/' '_')"
            MAGNESIUM_FIXED_LINES=1 MAGNESIUM_LIB="$tmp/tree/lib" "$MAGNESIUM" build --target "$t" "$tmp/tree/$p" -o "$out" 2>"$out.err" || rm -f "$out"
        done
    done
}

build_tree orig

# ---------------------------------------------------------------- accept, stable
accept=0
stable=0
onepass=0
broken=0
: >"$tmp/broken"
for f in $files; do
    if "$MGFMT" -w "$tmp/tree/$f" 2>"$tmp/err"; then accept=$((accept + 1))
    else
        # a file the compiler rejects with the same syntax error is not mgfmt's fault
        "$MAGNESIUM" build --max-errors 1 "$f" -o "$tmp/err.bin" >/dev/null 2>"$tmp/cc.err"
        if [ "$(head -1 "$tmp/err")" = "$(head -1 "$tmp/cc.err" | sed "s|^$f:|$tmp/tree/$f:|")" ]; then
            broken=$((broken + 1))
            echo "$f" >>"$tmp/broken"
            echo "note: $f has a syntax error (the compiler agrees): $(head -1 "$tmp/cc.err")"
        else bad "$f: not accepted" "$(head -3 "$tmp/err")"; fi
        continue
    fi
    if "$MGFMT" --check "$tmp/tree/$f" >/dev/null 2>&1 && "$MGFMT" "$tmp/tree/$f" 2>/dev/null | cmp -s - "$tmp/tree/$f"; then
        stable=$((stable + 1))
    else bad "$f: formatting the formatted file changes it again"; fi
    # one pass only: the formatter's own fixed-point loop must not have been needed
    if "$MGFMT" --once "$tmp/orig/$f" 2>/dev/null | cmp -s - "$tmp/tree/$f"; then onepass=$((onepass + 1))
    else echo "note: $f needed more than one formatting pass to settle"; fi
done
files=$(echo "$files" | grep -vxF -f "$tmp/broken")
programs=$(echo "$programs" | grep -vxF -f "$tmp/broken")
unchanged=0
for f in $files; do cmp -s "$tmp/orig/$f" "$tmp/tree/$f" && unchanged=$((unchanged + 1)); done

# ---------------------------------------------------------------- binary
build_tree fmt
compare_bins() { # label: count programs whose executables match the original ones
    same=0; skipped=0
    for p in $programs; do
        for t in macos linux; do
            name="$t-$(echo "$p" | tr '/' '_')"
            if [ ! -f "$tmp/bin/orig/$name" ]; then
                skipped=$((skipped + 1))
                [ "$1" = fmt ] && echo "note: $p ($t) does not compile as it is: $(head -1 "$tmp/bin/orig/$name.err")"
            elif [ ! -f "$tmp/bin/$1/$name" ]; then
                bad "$p ($t, $1): no longer compiles" "$(head -3 "$tmp/bin/$1/$name.err")"
            elif cmp -s "$tmp/bin/orig/$name" "$tmp/bin/$1/$name"; then same=$((same + 1))
            else bad "$p ($t, $1): the executable differs from the original"; fi
        done
    done
}
compare_bins fmt
bin_same=$same
bin_skipped=$skipped

# ---------------------------------------------------------------- tokens, comments
cat >"$tmp/tokens.py" <<'EOF'
# Independent check: two Magnesium files are the same program with the same comments.
import os, re, sys
from collections import Counter

PUNCT = ["<<=", ">>=", "..=", "..", "=>", "==", "!=", "<=", ">=", "&&", "||", "<<", ">>", "+=", "-=", "*=", "/=",
         "%=", "&=", "|=", "^=", "(", ")", "{", "}", "[", "]", ",", ";", ":", ".", "+", "-", "*", "/", "%", "&",
         "|", "^", "~", "!", "<", ">", "="]
TOKEN = re.compile(r"""
    (?P<ws>\s+)
  | (?P<line>//[^\n]*)
  | (?P<block>/\*.*?\*/)
  | (?P<str>"(?:\\.|[^"\\\n])*")
  | (?P<chr>'(?:\\x[0-9a-fA-F]{2}|\\.|[^\\\n])')
  | (?P<num>0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|[0-9][0-9_]*(?:\.[0-9][0-9_]*)?(?:[eE][+-]?[0-9]+)?)
  | (?P<id>[A-Za-z_][A-Za-z_0-9]*)
  | (?P<punct>%s)
""" % "|".join(re.escape(p) for p in PUNCT), re.S | re.X)

def scan(path):
    src = open(path, "rb").read().decode("latin-1")
    toks, comments, pos = [], [], 0
    while pos < len(src):
        m = TOKEN.match(src, pos)
        if not m:
            raise SystemExit("%s: cannot tokenize at offset %d" % (path, pos))
        pos = m.end()
        if m.lastgroup == "ws":
            continue
        if m.lastgroup in ("line", "block"):
            comments.append(m.group().rstrip())
        else:
            toks.append(m.group())
    return normalize(toks), Counter(comments)

def normalize(toks):
    """Drop the commas the grammar makes optional and read `;` between struct (or union) fields as `,`."""
    out, stack, match_at = [], [], []
    i = 0
    while i < len(toks):
        t = toks[i]
        nxt = toks[i + 1] if i + 1 < len(toks) else ""
        if t == "match":
            match_at.append(len(stack))
        if t == "{":
            if len(out) >= 2 and out[-2] in ("struct", "union"):
                stack.append("struct")
            elif match_at and match_at[-1] == len(stack):
                match_at.pop()
                stack.append("match")
            elif stack and stack[-1] == "match" and out and out[-1] == "=>":
                stack.append("arm")
            else:
                stack.append("{")
        elif t in "([":
            stack.append(t)
        elif t in ")]}":
            kind = stack.pop() if stack else ""
            out.append(t)
            if kind == "arm" and nxt == ",":
                i += 1  # the comma after a match arm
            i += 1
            continue
        if t == ";" and stack and stack[-1] == "struct":
            t = ","
        if t == "," and nxt in (")", "]", "}"):
            i += 1  # a trailing comma
            continue
        out.append(t)
        i += 1
    return out

status = 0
tok_ok = com_ok = 0
for line in open(sys.argv[1] if __name__ == "__main__" else os.devnull):
    name, a, b = line.split()
    ta, ca = scan(a)
    tb, cb = scan(b)
    if ta == tb:
        tok_ok += 1
    else:
        status = 1
        k = next((i for i in range(min(len(ta), len(tb))) if ta[i] != tb[i]), min(len(ta), len(tb)))
        print("FAIL %s: tokens differ at token %d: %s | %s" % (name, k, " ".join(ta[k:k + 6]), " ".join(tb[k:k + 6])))
    if ca == cb:
        com_ok += 1
    else:
        status = 1
        print("FAIL %s: comments differ: lost %s, new %s" % (name, list((ca - cb).elements())[:3], list((cb - ca).elements())[:3]))
if __name__ == "__main__":
    print("RESULT %d %d" % (tok_ok, com_ok))
    sys.exit(status)
EOF
for f in $files; do echo "$f $tmp/orig/$f $tmp/tree/$f"; done >"$tmp/pairs"
python3 "$tmp/tokens.py" "$tmp/pairs" >"$tmp/tokens.out" || fail=$((fail + 1))
grep -v '^RESULT' "$tmp/tokens.out"
tok_ok=$(grep '^RESULT' "$tmp/tokens.out" | cut -d' ' -f2)
com_ok=$(grep '^RESULT' "$tmp/tokens.out" | cut -d' ' -f3)

# ---------------------------------------------------------------- grouping
cp -R "$tmp/tree" "$tmp/formatted"
parens=0
for f in $files; do
    if "$MGFMT" --parens "$tmp/orig/$f" >"$tmp/tree/$f" 2>"$tmp/err"; then parens=$((parens + 1))
    else bad "$f: --parens failed" "$(head -3 "$tmp/err")"; fi
done
build_tree parens
compare_bins parens
par_same=$same

# ---------------------------------------------------------------- layout
cat >"$tmp/relayout.py" <<'EOF'
# Write a copy of each file with the same tokens and comments in a different layout.
import os, random, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tokens import TOKEN

def relayout(src, mode, rng):
    parts, pos, n = [], 0, 0
    while pos < len(src):
        m = TOKEN.match(src, pos)
        pos = m.end()
        if m.lastgroup == "ws":
            continue
        parts.append(m.group())
        n += 1
        r = rng.random()
        if m.lastgroup == "line" or mode == "lines": parts.append("\n")
        elif mode == "one" or r < 0.55: parts.append(" ")
        elif r < 0.70: parts.append("\n")
        elif r < 0.75: parts.append("\n\n\n")
        elif r < 0.80: parts.append("\n        ")
        elif r < 0.84: parts.append(" /* x%d */ " % n)
        elif r < 0.88: parts.append(" // x%d\n" % n)
        elif r < 0.91: parts.append("\n// own%d\n" % n)
        elif r < 0.93: parts.append("\n\n  /* multi%d\n line */\n" % n)
        elif r < 0.95: parts.append("\t")
        elif r < 0.97: parts.append("   // gap%d\n" % n)
        else: parts.append("  ")
    return "".join(parts)

src_root, out_root, mode = sys.argv[1:4]
rng = random.Random(20261127)
for line in sys.stdin:
    f = line.strip()
    out = os.path.join(out_root, f)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    src = open(os.path.join(src_root, f), "rb").read().decode("latin-1")
    open(out, "wb").write(relayout(src, mode, rng).encode("latin-1"))
EOF
layout=0
layout_onepass=0
: >"$tmp/lpairs"
for mode in lines one random; do
    echo "$files" | python3 "$tmp/relayout.py" "$tmp/orig" "$tmp/layout/$mode/in" "$mode"
    for f in $files; do
        mkdir -p "$tmp/layout/$mode/out/$(dirname "$f")"
        if ! "$MGFMT" "$tmp/layout/$mode/in/$f" >"$tmp/layout/$mode/out/$f" 2>"$tmp/err"; then
            bad "$f ($mode layout): not accepted" "$(head -3 "$tmp/err")"
        elif ! "$MGFMT" --check "$tmp/layout/$mode/out/$f" >/dev/null 2>&1; then
            bad "$f ($mode layout): not stable"
        else
            layout=$((layout + 1))
            echo "$f($mode) $tmp/layout/$mode/in/$f $tmp/layout/$mode/out/$f" >>"$tmp/lpairs"
            "$MGFMT" --once "$tmp/layout/$mode/in/$f" 2>/dev/null | cmp -s - "$tmp/layout/$mode/out/$f" && layout_onepass=$((layout_onepass + 1))
        fi
    done
done
python3 "$tmp/tokens.py" "$tmp/lpairs" >"$tmp/ltokens.out" || fail=$((fail + 1))
grep -v '^RESULT' "$tmp/ltokens.out"
layout_tok=$(grep '^RESULT' "$tmp/ltokens.out" | cut -d' ' -f2)
layout_com=$(grep '^RESULT' "$tmp/ltokens.out" | cut -d' ' -f3)

# ---------------------------------------------------------------- errors
syntax_error() { # is this compiler message one of the lexer's or parser's syntax errors?
    case "$1" in
    *"error: expected "*|*"error: unterminated "*|*"error: unknown escape "*|*"error: unexpected character"*) return 0 ;;
    *"error: comparison operators cannot be chained"*|*"is not allowed at top level"*) return 0 ;;
    *"error: global variable needs a type"*|*"error: integer literal is too large"*) return 0 ;;
    *"error: malformed integer literal"*|*"error: invalid suffix"*|*"error: empty character literal"*) return 0 ;;
    *"error: unclosed "*|*"escape needs two hex digits"*) return 0 ;;
    *"error: a struct literal in a condition or loop header"*|*"error: a slice excludes its end"*) return 0 ;;
    *"error: code is nested too deeply"*|*"error: expression is too deep or too long"*) return 0 ;;
    *"is not allowed before \`import\`"*|*"error: expected a struct type before"*) return 0 ;;
    *"error: a \`const\` operand needs a name"*|*"error: \`align\` is given twice"*) return 0 ;;
    *"error: a tuple type has at least two elements"*|*"error: \`()\` is not a type"*) return 0 ;;
    *"error: a tuple has at least two elements"*|*"error: a tuple pattern has at least two elements"*) return 0 ;;
    *"error: a local function cannot be generic"*) return 0 ;;
    *"error: a trait cannot have type "*|*"is not allowed before \`impl\`"*) return 0 ;;
    *"error: an \`impl\` is for a named type"*|*"error: a function in a trait "*|*"error: a function in an \`impl\` "*) return 0 ;;
    esac
    return 1
}
err_syntax=0
err_other=0
for f in tests/errors/*.mg; do
    "$MAGNESIUM" build --max-errors 1 "$f" -o "$tmp/err.bin" >/dev/null 2>"$tmp/cc.err"
    "$MGFMT" "$f" >/dev/null 2>"$tmp/fmt.err"
    rc=$?
    if syntax_error "$(head -1 "$tmp/cc.err")"; then
        if [ "$rc" -ne 0 ] && cmp -s "$tmp/cc.err" "$tmp/fmt.err"; then err_syntax=$((err_syntax + 1))
        else bad "$f: the compiler reports a syntax error, mgfmt does not report the same" "compiler: $(head -1 "$tmp/cc.err")" "mgfmt:    $(head -1 "$tmp/fmt.err")"; fi
    else
        if [ "$rc" -eq 0 ]; then err_other=$((err_other + 1))
        else bad "$f: not a syntax error, but mgfmt rejects it" "$(head -1 "$tmp/fmt.err")"; fi
    fi
done

# ---------------------------------------------------------------- syntax
# One malformed program per line (<NL> stands for a line break, <TAB> for a tab). mgfmt and the
# compiler must print exactly the same diagnostic: position, message, source excerpt and caret.
cat >"$tmp/snippets" <<'EOF'
fn main() { let x = 1 }
fn main() { let x; }
let x = 1;
var g;
fn main() { if 1 < 2 < 3 { } }
fn main() { let b = 1 == 2 != 3; }
fn main() {
fn main() { if true {<NL>    let x = 1;<NL>
fn main() { x = ; }
fn () { }
fn f(a) { }
fn f(1) { }
fn f(a: ) { }
fn f(a: i64 b: i64) { }
fn f() i64 i64 { }
fn T.(x: i64) { }
struct { }
struct S { x }
struct S { x: i64 y: i64 }
struct S { x: i64,
enum E { 1 }
enum E { A B }
const X;
const 1 = 2;
enum { A }
const X: = 1;
import x;
import "std/math"
foo();
1 + 2;
fn main() { let s = "abc; }
fn main() { let c = ''; }
fn main() { let c = 'ab'; }
fn main() { let c = 'a; }
fn main() { let c = '\'; }
fn main() { let s = "\q"; }
fn main() { let s = "\x4"; }
fn main() { let c = '\xg0'; }
fn main() { let x = 99999999999999999999; }
fn main() { let x = 0xffffffffffffffff0; }
fn main() { let x = 0x; }
fn main() { let x = 0b; }
fn main() { let x = 12ab; }
fn main() { let x = 0b12; }
fn main() { let x = 1.5e; }
fn main() { let x = 1_000_; let y = 3x; }
fn main() { let x = 1 @ 2; }
fn main() { let x = 1 # 2; }
fn main() { let x = 1 ? 2 : 3; }
fn main() { let x = `a`; }
/* never closed
fn main() { } /* open<NL>still open
fn main() { for i 0..3 { } }
fn main() { for in 0..3 { } }
fn main() { for i in 0.. { } }
fn main() { match x { 1 { } } }
fn main() { match x 1 => { } }
fn main() { match x { 1, => { } } }
fn main() { match x { 1 => 2 } }
fn main() { let p = P { x 1 }; }
fn main() { let p = P { x: 1 y: 2 }; }
fn main() { let p = P { x: }; }
fn main() { let a = [1, 2; }
fn main() { let a = [1, 2 }
fn main() { f(1, 2; }
fn main() { f(1 2); }
fn main() { let x = a."f"; }
fn main() { let x = a.; }
fn main() { let x = sizeof i64; }
fn main() { let x = sizeof(1); }
fn main() { let x = (1 + 2; }
fn main() { let x = a[1; }
fn main() { let x = 1 +; }
fn main() { let x = * ; }
fn main() { let x = 1 as; }
fn main() { let x = 1 as 2; }
fn main() { x += ; }
fn main() { return 1 }
fn main() { break }
fn main() { continue 1; }
fn main() { defer }
fn main() { if x { } else x }
fn main() { if { } }
fn main() { while { } }
fn main() { loop x; }
fn main() { let x: [3 i64; }
fn main() { let f: fn(i64 i64; }
fn main() { let f: fn i64; }
fn main() { let 1 = 2; }
fn main() { var x: = 2; }
fn main() { let x = 1; } }
fn main() {<NL><TAB>let x = 1<NL>}
fn main() {<NL>    let s = "day";<NL><TAB><TAB>let t = "night<NL>}
fn main() {}<NL><NL><NL>fn g() { let x = é; }
struct P { x: i64 }<NL>fn main() { if P { x: 1 }.x == 1 { } }
struct P { x: i64 }<NL>fn main() { while Point { x: 1, y: 2 }.x == 1 { } }
struct P { x: i64 }<NL>fn main() { for i in 0..P { x: 3 }.x { } }
struct P { x: i64 }<NL>fn main() { match P { x: 3 }.x { 3 => { } } }
struct P { x: i64 }<NL>fn main() { match 3 { P { x: 3 }.x => { } } }
fn main() { if x { y: 1 } }
fn main() { var a: [3]i64; let s = a[0..=1]; }
fn main() { var a: [3]i64; let s = a[..=1]; }
fn main() { var a: [3]i64; let s = a[1..2..3]; }
fn main() { var a: [3]i64; let s = a[1.. ; }
fn main() { var a: [3]i64; let s = a[]; }
fn main() { let s: [] = 1; }
fn main() { for x in { } }
fn main() { for i in 0..=  { } }
fn main() { for i in 0...3 { } }
type Small u8;
type Small = ;
type Small = u8
type = u8;
type 3 = u8;
fn main() { type Local = u8; }
fn f[]() { }
fn f[T() { }
fn f[1](x: i64) { }
struct S[ { }
struct S[T { }
type A[] = i64;
type A[T = i64;
fn S[T].m[](self: *S[T]) { }
fn S[T].[U](self: *S[T]) { }
fn main() { var x: Vec[] = 1; }
fn main() { var x: Vec[i64 = 1; }
fn main() { var x: m.; }
fn main() { var x: m.Vec[i64; }
import "x" as ;
import "x" as 3;
import "x" as m
priv import "x";
fn main() { if Pair[i64] { a: 1 }.a == 1 { } }
fn main() { while m.P[i64] { a: 1 }.a == 1 { } }
fn main() { let p = Pair[1] { a: 1 }; }
fn main() { let p = Pair[i64, 2] { a: 1 }; }
fn main() { let x = f[[]u8..]; }
fn main() { let x = f[i64, ; }
fn main() { let x = f[i64, []; }
fn main() { let x = f[*[4]u8 1]; }
priv priv fn f() { }
priv let x = 1;
fn main() { let p = Pair[-x] { a: 1 }; }
fn main() { let p = Pair[*x, &y] { a: 1 }; }
fn main() { let p = Pair[a.b.c] { a: 1 }; }
fn main() { let p = Pair[a[1..2]] { a: 1 }; }
fn main() { if x is Some(v) == true { } }
fn main() { if x == y is Some(v) { } }
fn main() { if x is Some(v) is None { } }
fn main() { let b = x is; }
fn main() { match x { V { a: } => { } } }
fn main() { match x { V { a, 1 } => { } } }
fn main() { match x { V { a b } => { } } }
fn main() { match x { V(a if => { } } }
fn main() { match x { A if => { } } }
fn main() { match x { Some(V { a: 1 ) => { } } }
fn main() { let s = E[i64].V { a: 1; }
enum E { A(i64 }
enum E { A(,) }
enum E { A { x i64 } }
enum E { A { 1: i64 } }
enum E[ { A }
enum E[T { A(T) }
fn main() { asm x86_64 (input(reg) 1) { "nop" } }
fn main() { asm x86_64 { nop } }
fn main() { asm x86_64 (in reg) 1) { } }
fn main() { asm x86_64 (in(1) x) { } }
fn main() { asm x86_64 (in(reg x) { } }
fn main() { asm x86_64 (const 1) { } }
fn main() { asm x86_64 (k = const) { } }
fn main() { asm x86_64 (clobber(1)) { } }
fn main() { asm x86_64 (clobber rax) { } }
fn main() { asm x86_64 (nomem { } }
fn main() { asm x86_64 () "nop" }
fn main() { asm x86_64 { "nop" "nop"
align(8) align(16) struct S { a: u8 }
align(8) packed fn f() { }
align(8) fn f() { }
packed union { a: u8 }
union U { a: u8, align(4 b: u8 }
struct S { align(4) }
fn main() { align(16) let; }
fn main() { let n = alignof([4]u8 1); }
fn main() { let x: (i64) = 1; }
fn main() { let x: (i64,) = 1; }
fn f() () { }
fn main() { let t = (1,); }
fn main() { let t = (1, 2; }
fn main() { let (a) = t; }
fn main() { let (a, 1) = t; }
fn main() { let (a, b); }
fn main() { var (a, (b, c) = t; }
fn main() { for (a, b in xs { } }
fn main() { for (a) in xs { } }
fn main() { fn f[T](x: T) { } }
fn main() { fn (x: i64) { } }
fn main() { let f: |i64 = 1; }
fn main() { let f = |x i64| x; }
fn main() { let f = |x: i64 x; }
fn main() { let f = |1| x; }
fn main() { let f = || ; }
fn main() { let f = |x| x += ; }
fn main() { let f = fn(x) { }; }
fn main() { let f = fn(x: i64) i64; }
fn main() { let f = fn x() { }; }
fn main() { let x = t.1e5; }
fn main() { let x = t.0.; }
fn main() { let f = |x| { x; }
trait T[X] { fn f(self: *Self); }
trait T { x: i64 }
trait T { fn f(self: *Self) }
trait T { fn T.f(self: *Self); }
trait T { fn f[U](self: *Self); }
trait T { fn f(self: *Self);
trait { fn f(self: *Self); }
impl T P { }
impl T for *P { }
impl T for [4]P { }
impl T[i64] for P { }
impl for P { }
impl T for P { fn f(self: *P); }
impl T for P { fn f(self: *P) { }
impl T for Pair[A: ] { }
impl m. for P { }
priv impl T for P { }
fn f[T: ](x: T) { }
fn f[T: Eq +](x: T) { }
fn f[T: Eq + m.](x: T) { }
fn main() { if T: { } }
fn main() { if T: Eq + { } }
fn main() { var x: *dyn m.; }
EOF
syn=0
nsnip=0
while IFS= read -r line; do
    nsnip=$((nsnip + 1))
    printf '%s\n' "$line" | awk '{ gsub(/<NL>/, "\n"); gsub(/<TAB>/, "\t"); print }' >"$tmp/snip.mg"
    if "$MAGNESIUM" build --max-errors 1 "$tmp/snip.mg" -o "$tmp/err.bin" >/dev/null 2>"$tmp/cc.err"; then
        bad "syntax snippet $nsnip compiles: $line"; continue
    fi
    "$MGFMT" "$tmp/snip.mg" >/dev/null 2>"$tmp/fmt.err"
    rc=$?
    if [ "$rc" -eq 2 ] && cmp -s "$tmp/cc.err" "$tmp/fmt.err"; then syn=$((syn + 1))
    else bad "syntax snippet $nsnip: $line" "compiler: $(head -1 "$tmp/cc.err")" "mgfmt:    $(head -1 "$tmp/fmt.err") (exit status $rc)"; fi
done <"$tmp/snippets"

# ---------------------------------------------------------------- nesting
cat >"$tmp/nesting.py" <<'EOF'
# The compiler refuses code that is nested too deeply. For each way of nesting, find the depth at
# which it starts to refuse; mgfmt must format everything below that depth (and be stable), and
# must refuse from that depth on with the very same diagnostic - without running out of stack.
import os, subprocess, sys
MG, FMT, tmp = sys.argv[1:4]
GEN = {
    "blocks": lambda n: "fn main() { " + "{ " * n + "} " * n + "}\n",
    "while loops": lambda n: "fn main() { " + "while true { " * n + "} " * n + "}\n",
    "nested if": lambda n: "fn main() { let x = 1; " + "if x == 1 { " * n + "} " * n + "}\n",
    "else-if chain": lambda n: "fn main() { let x = 1; if x == 0 { }" + "".join(" else if x == %d { }" % i for i in range(n)) + " }\n",
    "else-if chain with else": lambda n: "fn main() { let x = 1; if x == 0 { }" + "".join(" else if x == %d { }" % i for i in range(n)) + " else { } }\n",
    "match in match": lambda n: "fn main() { let x = 1; " + "match x { 1 => { " * n + "} } " * n + "}\n",
    "parentheses": lambda n: "fn main() { let x = " + "(" * n + "1" + ")" * n + "; }\n",
    "unary minus": lambda n: "fn main() { let x = " + "-" * n + "1; }\n",
    "mixed unary": lambda n: "fn main() { let x = " + "!~" * n + "1; }\n",
    "&& as address-of": lambda n: "fn main() { var y = 1; let x = " + "&&" * n + "y; }\n",
    "& and &&": lambda n: "fn main() { var y = 1; let x = &" + "&&" * n + "y; }\n",
    "long sum": lambda n: "fn main() { let x = 1; let y = x" + " + x" * n + "; }\n",
    "right-nested sum": lambda n: "fn main() { let x = 1; let y = " + "x + (" * n + "x" + ")" * n + "; }\n",
    "mixed precedence": lambda n: "fn main() { let x = 1; let y = " + "x + x * (" * n + "x" + ")" * n + "; }\n",
    "field chain": lambda n: "fn main() { let y = x" + ".f" * n + "; }\n",
    "call chain": lambda n: "fn main() { let y = f" + "()" * n + "; }\n",
    "index chain": lambda n: "fn main() { let y = a" + "[0]" * n + "; }\n",
    "slice chain": lambda n: "fn main() { let y = a" + "[1..]" * n + "; }\n",
    "cast chain": lambda n: "fn main() { let y = 1" + " as i64" * n + "; }\n",
    "nested calls": lambda n: "fn main() { let y = " + "f(" * n + "1" + ")" * n + "; }\n",
    "nested indexes": lambda n: "fn main() { let y = " + "a[" * n + "0" + "]" * n + "; }\n",
    "nested array literals": lambda n: "fn main() { let y = " + "[" * n + "1" + "]" * n + "; }\n",
    "nested struct literals": lambda n: "fn main() { let y = " + "P { p: " * n + "1" + " }" * n + "; }\n",
    "pointer type": lambda n: "fn main() { let y: " + "*" * n + "i64 = null; }\n",
    "pointer type in a cast": lambda n: "fn main() { let y = 1 as " + "*" * n + "i64; }\n",
    "slice type": lambda n: "var g: " + "[]" * n + "i64;\nfn main() { }\n",
    "array type": lambda n: "var g: " + "[1]" * n + "i64;\nfn main() { }\n",
    "function type parameters": lambda n: "var g: " + "fn(" * n + "i64" + ")" * n + ";\nfn main() { }\n",
    "function type results": lambda n: "var g: " + "fn() " * n + "i64;\nfn main() { }\n",
    "nested tuples": lambda n: "fn main() { let t = " + "(1, " * n + "1" + ")" * n + "; }\n",
    "tuple types": lambda n: "var g: " + "(i64, " * n + "i64" + ")" * n + ";\nfn main() { }\n",
    "tuple patterns": lambda n: "fn main() { let " + "(a, " * n + "b" + ")" * n + " = t; }\n",
    "nested closures": lambda n: "fn main() { let f = " + "|x| " * n + "1; }\n",
    "closure types": lambda n: "var g: " + "|| " * n + "i64;\nfn main() { }\n",
    "local functions": lambda n: "fn main() { " + "fn f() { " * n + "} " * n + "}\n",
    "element chain": lambda n: "fn main() { let y = t" + ".0" * n + "; }\n",
}
LIMIT = ("error: code is nested too deeply", "error: expression is too deep or too long")
src, out = os.path.join(tmp, "nest.mg"), os.path.join(tmp, "nest.out.mg")

def compiler(gen, n):
    open(src, "w").write(gen(n))
    cc = subprocess.run([MG, "build", "--max-errors", "1", src, "-o", os.path.join(tmp, "nest.bin")], capture_output=True)
    first = cc.stderr.decode("latin-1").split("\n")[0]
    return any(m in first for m in LIMIT), cc.stderr

good = 0
for name, gen in GEN.items():
    lo, hi = 1, 4096  # the compiler's parser takes depth lo and refuses depth hi
    if compiler(gen, lo)[0] or not compiler(gen, hi)[0]:
        print("FAIL nesting, %s: no limit found between depth %d and %d" % (name, lo, hi))
        continue
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if compiler(gen, mid)[0]: hi = mid
        else: lo = mid
    problems = []
    for n in (lo - 1, lo, hi, hi + 1, 50000):
        refused, cc_err = compiler(gen, n)
        fm = subprocess.run([FMT, src], capture_output=True)
        if refused:
            if fm.returncode != 2 or fm.stderr != cc_err:
                problems.append("depth %d: mgfmt (exit status %d) says: %s" % (n, fm.returncode, fm.stderr.decode("latin-1").split("\n")[0][-100:]))
        else:
            open(out, "wb").write(fm.stdout)
            if fm.returncode != 0:
                problems.append("depth %d: the compiler's parser takes it, mgfmt (exit status %d) says: %s" % (n, fm.returncode, fm.stderr.decode("latin-1").split("\n")[0][-100:]))
            elif subprocess.run([FMT, "--check", out], capture_output=True).returncode != 0:
                problems.append("depth %d: formatted, but not stable" % n)
    if problems:
        print("FAIL nesting, %s (the compiler refuses it from depth %d):" % (name, hi))
        for line in problems: print("     " + line)
    else:
        good += 1
print("RESULT %d %d" % (good, len(GEN)))
EOF
python3 "$tmp/nesting.py" "$MAGNESIUM" "$MGFMT" "$tmp" >"$tmp/nesting.out" 2>&1
grep -v '^RESULT' "$tmp/nesting.out"
nest_ok=$(grep '^RESULT' "$tmp/nesting.out" | cut -d' ' -f2)
nest_all=$(grep '^RESULT' "$tmp/nesting.out" | cut -d' ' -f3)
[ -n "$nest_ok" ] && [ "$nest_ok" = "$nest_all" ] || fail=$((fail + 1))

# ---------------------------------------------------------------- Linux
linux_same=
if [ -n "$LINUX" ]; then
    if ! "$MAGNESIUM" build --target linux apps/mgfmt/mgfmt.mg -o "$tmp/mgfmt-linux" 2>"$tmp/err"; then
        bad "mgfmt does not compile for Linux" "$(head -3 "$tmp/err")"
    else
        # In the container: format every original; the output must be what the macOS build produced.
        cat >"$tmp/linux.sh" <<'EOF'
cd /t || exit 1
same=0
for f in $(cat files); do
    if ./mgfmt-linux "orig/$f" 2>/dev/null | cmp -s - "formatted/$f" && ./mgfmt-linux --check "formatted/$f" >/dev/null; then
        same=$((same + 1))
    else echo "FAIL $f: the Linux build of mgfmt formats it differently"; fi
done
cp orig/tests/cases/basics.mg w.mg && ./mgfmt-linux -w w.mg && cmp -s w.mg formatted/tests/cases/basics.mg || echo "FAIL -w on Linux"
printf 'fn main() { let x = 1 }\n' >bad.mg
./mgfmt-linux bad.mg 2>&1 | head -1 | grep -q '^bad.mg:1:23: error: expected `;`, found `}`$' || echo "FAIL syntax error on Linux"
echo "RESULT $same"
EOF
        echo "$files" >"$tmp/files"
        docker run --rm -v "$tmp":/t alpine:latest sh /t/linux.sh >"$tmp/linux.out" 2>&1
        grep -v '^RESULT' "$tmp/linux.out"
        grep -q '^FAIL' "$tmp/linux.out" && fail=$((fail + 1))
        linux_same=$(grep '^RESULT' "$tmp/linux.out" | cut -d' ' -f2)
        [ -n "$linux_same" ] || bad "the Linux run did not finish" "$(head -3 "$tmp/linux.out")"
    fi
fi

# ---------------------------------------------------------------- summary
nbin=$((nprogs * 2 - bin_skipped))
nerr=$(ls tests/errors/*.mg | wc -l | tr -d ' ')
nfiles=$((nfiles - broken))
nprogs=$(echo "$programs" | wc -l | tr -d ' ')
echo "mgfmt: $nfiles files ($nprogs programs), $unchanged already in mgfmt style"
[ "$broken" -gt 0 ] && echo "  ($broken more files have syntax errors of their own and were left out)"
echo "  accept    $accept/$nfiles"
echo "  stable    $stable/$nfiles  (settled in one pass: $onepass/$nfiles)"
echo "  tokens    $tok_ok/$nfiles"
echo "  comments  $com_ok/$nfiles"
echo "  binary    $bin_same/$nbin executables byte-identical after formatting (macOS + Linux targets)"
echo "  grouping  $par_same/$nbin executables byte-identical after --parens ($parens/$nfiles files)"
nlay=$((nfiles * 3))
echo "  layout    $layout/$nlay re-laid-out copies accepted and stable (one pass was enough for $layout_onepass)"
echo "            tokens $layout_tok/$nlay, comments $layout_com/$nlay"
echo "  errors    $err_syntax syntax errors reported like the compiler, $err_other other error tests accepted, of $nerr"
echo "  syntax    $syn/$nsnip malformed snippets: diagnostics identical to the compiler's"
echo "  nesting   $nest_ok/$nest_all kinds of deep nesting: formatted up to the compiler's limit, refused beyond it like the compiler"
[ -n "$LINUX" ] && echo "  linux     $linux_same/$nfiles files formatted identically by the Linux build (in Docker)"
if [ "$fail" -eq 0 ]; then echo "all mgfmt checks passed"; else echo "$fail FAILED"; fi
[ "$fail" -eq 0 ]
