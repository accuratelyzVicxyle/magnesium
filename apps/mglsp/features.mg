// mglsp/features - the answers to the editor's questions: document and
// workspace symbols, go to definition, hover, completion, references and
// rename. Each function writes its result value into ls_w (mglsp/server).
//
// Names: ls_*.
import "std/os";
import "std/fs";
import "../mgfmt/support";
import "../mgfmt/lexer";
import "../mgfmt/ast";
import "json";
import "sema";
import "server";

// ---------------------------------------------------------------- LSP enumerations

// SymbolKind
const LS_SYM_FILE = 1;
const LS_SYM_METHOD = 6;
const LS_SYM_FIELD = 8;
const LS_SYM_ENUM = 10;
const LS_SYM_FUNCTION = 12;
const LS_SYM_VARIABLE = 13;
const LS_SYM_CONSTANT = 14;
const LS_SYM_ENUM_MEMBER = 22;
const LS_SYM_STRUCT = 23;
const LS_SYM_TYPE_PARAMETER = 26;

// CompletionItemKind
const LS_CI_METHOD = 2;
const LS_CI_FUNCTION = 3;
const LS_CI_FIELD = 5;
const LS_CI_VARIABLE = 6;
const LS_CI_MODULE = 9;
const LS_CI_ENUM = 13;
const LS_CI_KEYWORD = 14;
const LS_CI_ENUM_MEMBER = 20;
const LS_CI_CONSTANT = 21;
const LS_CI_STRUCT = 22;
const LS_CI_TYPE_PARAMETER = 25;

fn ls_symbol_kind(k: i32) i64 {
    match k {
        SK.Fn => { return LS_SYM_FUNCTION; }
        SK.Method => { return LS_SYM_METHOD; }
        SK.Struct => { return LS_SYM_STRUCT; }
        SK.Enum => { return LS_SYM_ENUM; }
        SK.Alias => { return LS_SYM_TYPE_PARAMETER; }
        SK.Const => { return LS_SYM_CONSTANT; }
        SK.Field => { return LS_SYM_FIELD; }
        SK.Member => { return LS_SYM_ENUM_MEMBER; }
        SK.File => { return LS_SYM_FILE; }
    }
    return LS_SYM_VARIABLE;
}

fn ls_completion_kind(k: i32) i64 {
    match k {
        SK.Fn, SK.Builtin => { return LS_CI_FUNCTION; }
        SK.Method => { return LS_CI_METHOD; }
        SK.Struct => { return LS_CI_STRUCT; }
        SK.Enum => { return LS_CI_ENUM; }
        SK.Alias, SK.Prim => { return LS_CI_TYPE_PARAMETER; }
        SK.Const => { return LS_CI_CONSTANT; }
        SK.Field => { return LS_CI_FIELD; }
        SK.Member => { return LS_CI_ENUM_MEMBER; }
        SK.File => { return LS_CI_MODULE; }
    }
    return LS_CI_VARIABLE;
}

// The kind of symbol a top-level declaration makes.
fn ls_decl_kind(d: *Ast) i32 {
    match d.kind {
        AK.Fn => {
            if d.flags & AF_METHOD != 0 { return SK.Method; }
            return SK.Fn;
        }
        AK.Struct => { return SK.Struct; }
        AK.Enum => { return SK.Enum; }
        AK.TypeAlias => { return SK.Alias; }
        AK.Const => { return SK.Const; }
        AK.GlobalVar => { return SK.Global; }
        AK.Trait => { return SK.Struct; } // trait
    }
    return SK.None;
}

// The name a top-level declaration declares ("Type.method" for a method), or null.
fn ls_decl_name(f: *LsFile, d: *Ast) *u8 {
    if d.name < 0 { return null; }
    if d.kind == AK.Fn && d.flags & AF_METHOD != 0 {
        if d.c == null || d.c.name < 0 { return null; }
        return ls_cat3(f.tok_text(d.name), ".", f.tok_text(d.c.name));
    }
    if ls_decl_kind(d) == SK.None { return null; }
    return f.tok_text(d.name);
}

// The token that names a top-level declaration (the method name for a method).
fn ls_decl_name_tok(d: *Ast) i64 {
    if d.kind == AK.Fn && d.flags & AF_METHOD != 0 && d.c != null { return d.c.name; }
    return d.name;
}

// ---------------------------------------------------------------- text helpers

fn ls_lower_c(c: u8) u8 {
    if c >= 'A' && c <= 'Z' { return c + 32; }
    return c;
}

// Case-insensitive: does `s` contain `q`?
fn ls_icontains(s: *u8, q: *u8) bool {
    let n = strlen(s);
    let m = strlen(q);
    if m == 0 { return true; }
    var i = 0;
    while i + m <= n {
        var j = 0;
        while j < m && ls_lower_c(s[i + j]) == ls_lower_c(q[j]) { j += 1; }
        if j == m { return true; }
        i += 1;
    }
    return false;
}

fn ls_starts_with(s: *u8, prefix: *u8, n: i64) bool {
    for i in 0..n {
        if s[i] != prefix[i] { return false; }
        if s[i] == 0 { return false; }
    }
    return true;
}

// The value of an integer literal token (any base, `_` allowed); false if it is not one.
fn ls_int_value(f: *LsFile, tok: i64, out: *i64) bool {
    let t = &f.lx.toks[tok];
    if t.kind != TK.INT && t.kind != TK.CHAR { return false; }
    if t.kind == TK.CHAR {
        *out = t.ival as i64;
        let s = f.src + t.start;
        if t.len == 3 { *out = s[1] as i64; return true; }
        return false;
    }
    let s = f.src + t.start;
    var base: u64 = 10;
    var i = 0;
    if t.len > 2 && s[0] == '0' {
        if s[1] == 'x' || s[1] == 'X' { base = 16; }
        if s[1] == 'b' || s[1] == 'B' { base = 2; }
        if s[1] == 'o' || s[1] == 'O' { base = 8; }
        if base != 10 { i = 2; }
    }
    var v: u64 = 0;
    while i < t.len {
        let c = s[i];
        i += 1;
        if c == '_' { continue; }
        let d = ls_hexval(c);
        if d < 0 || d as u64 >= base { return false; }
        v = v * base + d as u64;
    }
    *out = v as i64;
    return true;
}

// The value of a constant integer expression made of a literal and an optional minus.
fn ls_const_int(f: *LsFile, e: *Ast, out: *i64) bool {
    if e == null { return false; }
    if e.kind == AK.Int || e.kind == AK.Char { return ls_int_value(f, e.tok, out); }
    if e.kind == AK.Paren { return ls_const_int(f, e.a, out); }
    if e.kind == AK.Unary && f.lx.toks[e.name].kind == TK.MINUS {
        var v = 0;
        if !ls_const_int(f, e.a, &v) { return false; }
        *out = -v;
        return true;
    }
    return false;
}

// The comment text written just above a declaration (`//` lines or a block
// comment with no blank line before the declaration), plus a comment that
// follows it on its own line. Empty if there is none.
fn ls_doc_comment(f: *LsFile, d: *Ast) *u8 {
    var b: ByteBuf;
    let toks = f.lx.toks;
    var first = d.tok;
    var i = d.tok - 1;
    while i >= 0 && lex_is_comment(toks[i].kind) && toks[i + 1].nl_before <= 1 && (toks[i].nl_before >= 1 || i == 0) {
        first = i;
        i -= 1;
    }
    for k in first..d.tok { ls_comment_text(f, k, &b); }
    // a comment on the same line, after the declaration and its comma
    var j = d.end + 1;
    if j < f.lx.ntoks && (toks[j].kind == TK.COMMA || toks[j].kind == TK.SEMI) && toks[j].nl_before == 0 { j += 1; }
    if j < f.lx.ntoks && toks[j].kind == TK.LINE_COMMENT && toks[j].nl_before == 0 && j > d.end {
        ls_comment_text(f, j, &b);
    }
    while b.len > 0 && (b.data[b.len - 1] == '\n' || b.data[b.len - 1] == ' ') { b.len -= 1; }
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

// Append comment token `k` without its markers, one line per line.
fn ls_comment_text(f: *LsFile, k: i64, b: *ByteBuf) {
    let t = &f.lx.toks[k];
    var p = f.src + t.start;
    var n = t.len;
    if t.kind == TK.LINE_COMMENT {
        p += 2;
        n -= 2;
        if n > 0 && p[0] == '/' { // `///`
            p += 1;
            n -= 1;
        }
        if n > 0 && p[0] == ' ' {
            p += 1;
            n -= 1;
        }
        b.write(p, n);
        b.put('\n');
        return;
    }
    p += 2;
    n -= 2;
    if n >= 2 && p[n - 2] == '*' && p[n - 1] == '/' { n -= 2; }
    // each line without its leading blanks and `*`
    var i = 0;
    while i < n {
        while i < n && (p[i] == ' ' || p[i] == '\t') { i += 1; }
        if i < n && p[i] == '*' {
            i += 1;
            if i < n && p[i] == ' ' { i += 1; }
        }
        let start = i;
        while i < n && p[i] != '\n' { i += 1; }
        var end = i;
        while end > start && (p[end - 1] == ' ' || p[end - 1] == '\r') { end -= 1; }
        b.write(p + start, end - start);
        b.put('\n');
        i += 1;
    }
}

// The verbatim source of a declaration, at most `max_lines` lines (then `...`).
fn ls_decl_source(f: *LsFile, d: *Ast, max_lines: i64) *u8 {
    let start = f.node_start(d);
    let end = f.node_end(d);
    var b: ByteBuf;
    var lines = 1;
    for i in start..end {
        if f.src[i] == '\n' {
            lines += 1;
            if lines > max_lines {
                b.puts("\n    ...");
                break;
            }
        }
        b.put(f.src[i]);
    }
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

// A function's signature: its source up to the body, on one line.
fn ls_fn_signature(f: *LsFile, d: *Ast) *u8 {
    var end = f.node_end(d);
    if d.b != null && d.b.end >= d.b.tok { end = f.node_start(d.b); }
    return f.span_text(f.node_start(d), end);
}

// What `sym` is, in one line of Magnesium-like text (for hover and completion details).
fn ls_sym_signature(prog: *LsProg, s: *LsSym) *u8 {
    let d = s.decl;
    let f = s.file;
    match s.kind {
        SK.Fn, SK.Method => { return ls_fn_signature(f, d); }
        SK.Struct, SK.Enum => {
            return ls_cat3(f.tok_text(d.tok), " ", s.name); // "struct Name"
        }
        SK.Alias, SK.Const => {
            var text = f.node_text(d);
            if strlen(text) > 200 { text = ls_cat(ls_dup_n(text, 200), "..."); }
            return text;
        }
        SK.Global => { return ls_cat3("var ", s.name, ls_ty_suffix(prog, s)); }
        SK.Local => {
            if d.kind == AK.LocalFn { return ls_fn_signature(f, d); } // a local function
            var kw = "let ";
            if d.flags & AF_MUT != 0 { kw = "var "; }
            return ls_cat3(kw, s.name, ls_ty_suffix(prog, s));
        }
        SK.Param => { return ls_cat3("(parameter) ", s.name, ls_ty_suffix(prog, s)); }
        SK.LoopVar => { return ls_cat3("(loop variable) ", s.name, ls_ty_suffix(prog, s)); }
        SK.Field => {
            return ls_cat3(ls_cat3("(field) ", f.tok_text(s.owner.name), "."), s.name, ls_ty_suffix(prog, s));
        }
        SK.Member => {
            var text = ls_cat3(f.tok_text(s.owner.name), ".", s.name);
            let v = ls_member_value(f, s.owner, d);
            if v != null { text = ls_cat3(text, " = ", v); }
            return ls_cat("(enum member) ", text);
        }
        SK.File => { return ls_cat("import ", s.name); }
        SK.Builtin => {
            let i = ls_builtin_index(s.name, strlen(s.name));
            if i >= 0 { return ls_builtin_sigs[i]; }
        }
        SK.Prim => { return ls_cat("type ", s.name); }
    }
    return s.name;
}

// ": T" for a symbol whose type is known, else "".
fn ls_ty_suffix(prog: *LsProg, s: *LsSym) *u8 {
    let t = ls_sym_type(prog, s);
    if t == null { return ""; }
    if t.kind == TY.Null { return ""; }
    return ls_cat(": ", ls_ty_text(t));
}

// The value of enum member `m`: counted like the compiler counts, as long as
// the explicit values before it are plain numbers; else its own expression.
fn ls_member_value(f: *LsFile, e: *Ast, m: *Ast) *u8 {
    var cur = 0;
    var known = true;
    for i in 0..e.nkids {
        let k = e.kids[i];
        if k.a != null {
            var v = 0;
            if ls_const_int(f, k.a, &v) {
                cur = v;
                known = true;
            } else {
                known = false;
            }
        }
        if k == m {
            if known {
                var b: ByteBuf;
                b.put_int(cur);
                let s = ls_dup_n(b.data, b.len);
                b.release();
                return s;
            }
            if k.a != null { return f.node_text(k.a); }
            return null;
        }
        cur += 1;
    }
    return null;
}

fn ls_prim_doc(name: *u8) *u8 {
    if str_eq(name, "bool") { return "`true` or `false`, one byte."; }
    if str_eq(name, "void") { return "No value; `*void` is the untyped pointer."; }
    if str_eq(name, "f32") { return "IEEE 754 single precision, 4 bytes."; }
    if str_eq(name, "f64") { return "IEEE 754 double precision, 8 bytes."; }
    if str_eq(name, "isize") { return "Another name for `i64`."; }
    if str_eq(name, "usize") { return "Another name for `u64`."; }
    if name[0] == 'i' { return "Signed two's complement integer."; }
    return "Unsigned integer.";
}

// ---------------------------------------------------------------- document symbols

fn ls_w_doc_symbol_header(f: *LsFile, name: *u8, kind: i64, detail: *u8, n: *Ast, name_tok: i64) {
    ls_w.kstr("name", name);
    if detail != null { ls_w.kstr("detail", detail); }
    ls_w.kint("kind", kind);
    ls_w.key("range");
    ls_w_range(f, f.node_start(n), f.node_end(n));
    ls_w.key("selectionRange");
    ls_w_tok_range(f, name_tok);
}

// textDocument/documentSymbol: the declarations of the file, with the fields
// of structs and the members of enums under them (or a flat list of
// SymbolInformation when the client cannot show a tree).
fn ls_document_symbols(f: *LsFile, hierarchical: bool) {
    ls_w.arr();
    let root = f.root;
    for i in 0..root.nkids {
        let d = root.kids[i];
        let name = ls_decl_name(f, d);
        if name == null { continue; }
        let kind = ls_symbol_kind(ls_decl_kind(d));
        let name_tok = ls_decl_name_tok(d);
        var detail: *u8 = null;
        if d.kind == AK.Fn { detail = ls_fn_signature(f, d); }
        if hierarchical {
            ls_w.obj();
            ls_w_doc_symbol_header(f, name, kind, detail, d, name_tok);
            if d.kind == AK.Struct || d.kind == AK.Enum {
                ls_w.key("children");
                ls_w.arr();
                for k in 0..d.nkids {
                    let m = d.kids[k];
                    if m.name < 0 { continue; }
                    ls_w.obj();
                    var mkind = LS_SYM_FIELD;
                    var mdetail: *u8 = null;
                    if d.kind == AK.Enum { mkind = LS_SYM_ENUM_MEMBER; }
                    else if m.a != null { mdetail = f.node_text(m.a); }
                    ls_w_doc_symbol_header(f, f.tok_text(m.name), mkind, mdetail, m, m.name);
                    ls_w.end();
                }
                ls_w.end_arr();
            }
            ls_w.end();
        } else {
            ls_w_symbol_info(f, name, kind, d, null);
            if d.kind == AK.Struct || d.kind == AK.Enum {
                for k in 0..d.nkids {
                    let m = d.kids[k];
                    if m.name < 0 { continue; }
                    var mkind = LS_SYM_FIELD;
                    if d.kind == AK.Enum { mkind = LS_SYM_ENUM_MEMBER; }
                    ls_w_symbol_info(f, f.tok_text(m.name), mkind, m, name);
                }
            }
        }
    }
    ls_w.end_arr();
}

fn ls_w_symbol_info(f: *LsFile, name: *u8, kind: i64, n: *Ast, container: *u8) {
    ls_w.obj();
    ls_w.kstr("name", name);
    ls_w.kint("kind", kind);
    ls_w.key("location");
    ls_w_location(f, f.node_start(n), f.node_end(n));
    if container != null { ls_w.kstr("containerName", container); }
    ls_w.end();
}

// ---------------------------------------------------------------- workspace files

var ls_roots: **u8; // workspace folders (heap)
var ls_nroots: i64;

const LS_MAX_WORKSPACE_FILES = 5000;

struct LsPathList {
    items: **u8,
    n: i64,
    cap: i64,
}

fn LsPathList.add(self: *LsPathList, p: *u8) {
    for i in 0..self.n {
        if str_eq(self.items[i], p) { return; }
    }
    if self.n == self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 64; }
        let grown: **u8 = arena_alloc(cap * sizeof(*u8));
        if self.n > 0 { mem_copy(grown as *u8, self.items as *u8, self.n * sizeof(*u8)); }
        self.items = grown;
        self.cap = cap;
    }
    self.items[self.n] = p;
    self.n += 1;
}

fn ls_ends_with_mg(name: *u8) bool {
    let n = strlen(name);
    return n > 3 && name[n - 3] == '.' && name[n - 2] == 'm' && name[n - 1] == 'g';
}

const LS_MAX_WORKSPACE_DIRS = 20000;

var ls_walked_dirs: i64; // directories visited by the current walk

fn ls_walk_dir(dir: *u8, out: *LsPathList, depth: i64) {
    if depth > 12 || out.n >= LS_MAX_WORKSPACE_FILES || ls_walked_dirs >= LS_MAX_WORKSPACE_DIRS { return; }
    ls_walked_dirs += 1;
    var d: OsDir;
    if os_dir_open(&d, dir) < 0 { return; }
    var e: OsDirEntry;
    var subdirs: LsPathList;
    while os_dir_next(&d, &e) > 0 && out.n < LS_MAX_WORKSPACE_FILES {
        let name = e.name;
        if name[0] == '.' { continue; } // ".", "..", hidden directories and files
        if str_eq(name, "node_modules") { continue; }
        let full = ls_join(dir, name);
        var kind = e.kind;
        if kind == OS_DT_UNKNOWN || kind == OS_DT_LNK {
            var st: OsStat;
            if os_stat(full, &st) == 0 {
                if os_mode_is_dir(st.mode) { kind = OS_DT_DIR; } else if os_mode_is_file(st.mode) { kind = OS_DT_REG; }
            }
            if e.kind == OS_DT_LNK && kind == OS_DT_DIR { continue; } // links to directories could loop
        }
        if kind == OS_DT_DIR { subdirs.add(full); }
        else if kind == OS_DT_REG && ls_ends_with_mg(name) { out.add(full); }
    }
    os_dir_close(&d);
    for i in 0..subdirs.n { ls_walk_dir(subdirs.items[i], out, depth + 1); }
}

// Every .mg file of the workspace folders, plus the open documents.
fn ls_workspace_files() *LsPathList {
    let out: *LsPathList = arena_alloc(sizeof(LsPathList));
    for i in 0..ls_ndocs {
        if ls_docs[i].path != null { out.add(ls_dup(ls_docs[i].path)); }
    }
    ls_walked_dirs = 0;
    for i in 0..ls_nroots { ls_walk_dir(ls_roots[i], out, 0); }
    return out;
}

// ---------------------------------------------------------------- workspace symbols

const LS_MAX_SYMBOLS = 1000;

// workspace/symbol: top-level declarations (and fields and members) of every
// workspace file whose name contains `query`, ignoring case.
fn ls_workspace_symbols(query: *u8) {
    let files = ls_workspace_files();
    var count = 0;
    ls_w.arr();
    for i in 0..files.n {
        if count >= LS_MAX_SYMBOLS { break; }
        let f = ls_load(files.items[i]);
        if f == null { continue; }
        let root = f.root;
        for k in 0..root.nkids {
            let d = root.kids[k];
            let name = ls_decl_name(f, d);
            if name == null { continue; }
            if ls_icontains(name, query) && count < LS_MAX_SYMBOLS {
                ls_w_symbol_info(f, name, ls_symbol_kind(ls_decl_kind(d)), d, null);
                count += 1;
            }
            if d.kind == AK.Struct || d.kind == AK.Enum {
                for m in 0..d.nkids {
                    let mem = d.kids[m];
                    if mem.name < 0 { continue; }
                    let mname = f.tok_text(mem.name);
                    if ls_icontains(mname, query) && count < LS_MAX_SYMBOLS {
                        var kind = LS_SYM_FIELD;
                        if d.kind == AK.Enum { kind = LS_SYM_ENUM_MEMBER; }
                        ls_w_symbol_info(f, mname, kind, mem, name);
                        count += 1;
                    }
                }
            }
        }
    }
    ls_w.end_arr();
}

// ---------------------------------------------------------------- definition and hover

fn ls_w_sym_location(s: *LsSym) {
    if s.kind == SK.File {
        if s.target == null {
            ls_w.nul();
            return;
        }
        ls_w_location(s.target, 0, 0);
        return;
    }
    ls_w_location(s.file, s.file.lx.toks[s.tok].start, s.file.lx.toks[s.tok].start + s.file.lx.toks[s.tok].len);
}

// textDocument/definition
fn ls_definition(prog: *LsProg, f: *LsFile, off: i64) {
    let tok = f.token_at(off);
    let s = ls_resolve(prog, f, tok);
    if s == null || s.kind == SK.Builtin || s.kind == SK.Prim || (s.kind != SK.File && s.file == null) {
        ls_w.nul();
        return;
    }
    ls_w_sym_location(s);
}

// textDocument/hover: the signature in a code block, then the comment that documents it.
fn ls_hover(prog: *LsProg, f: *LsFile, off: i64) {
    let tok = f.token_at(off);
    let s = ls_resolve(prog, f, tok);
    if s == null {
        ls_w.nul();
        return;
    }
    var b: ByteBuf;
    b.puts("```magnesium\n");
    if s.kind == SK.Struct || s.kind == SK.Enum {
        b.puts(ls_decl_source(s.file, s.decl, 40));
    } else {
        b.puts(ls_sym_signature(prog, s));
    }
    b.puts("\n```");
    var doc: *u8 = "";
    if s.kind == SK.Builtin {
        let i = ls_builtin_index(s.name, strlen(s.name));
        if i >= 0 { doc = ls_builtin_docs[i]; }
    } else if s.kind == SK.Prim {
        doc = ls_prim_doc(s.name);
    } else if s.kind == SK.File {
        doc = ls_cat3("`", s.name, "`");
        if s.target != null {
            // the first paragraph of the file's opening comment describes it
            let lx = s.target.lx;
            if lx.ntoks > 0 && lex_is_comment(lx.toks[0].kind) {
                var cb: ByteBuf;
                var k = 0;
                while k < lx.ntoks && lex_is_comment(lx.toks[k].kind) && (k == 0 || lx.toks[k].nl_before <= 1) &&
                      k < 40 {
                    let before = cb.len;
                    ls_comment_text(s.target, k, &cb);
                    if cb.len - before <= 1 && k > 0 { // an empty `//` line ends the paragraph
                        cb.len = before;
                        break;
                    }
                    k += 1;
                }
                while cb.len > 0 && cb.data[cb.len - 1] == '\n' { cb.len -= 1; }
                doc = ls_cat3(doc, "\n\n", ls_dup_n(cb.data, cb.len));
                cb.release();
            }
        }
    } else if s.file != null {
        doc = ls_doc_comment(s.file, s.decl);
        if s.kind == SK.Param || s.kind == SK.LoopVar { doc = ""; }
    }
    if doc[0] != 0 {
        b.puts("\n\n");
        b.puts(doc);
    }
    ls_w.obj();
    ls_w.key("contents");
    ls_w.obj();
    ls_w.kstr("kind", "markdown");
    ls_w.key("value");
    ls_w.str_n(b.data, b.len);
    ls_w.end();
    ls_w.key("range");
    ls_w_tok_range(f, tok);
    ls_w.end();
    b.release();
}

// ---------------------------------------------------------------- completion

const LS_NKEYWORDS = 27;

var ls_keywords: [LS_NKEYWORDS]*u8 = [
    "as", "break", "const", "continue", "defer", "else", "enum", "errdefer", "false", "fn", "for", "if", "import", "in",
    "let", "loop", "match", "null", "return", "sizeof", "struct", "true", "try", "type", "undefined", "var", "while",
];

fn ls_w_item(label: *u8, kind: i64, detail: *u8, sort: *u8) {
    ls_w.obj();
    ls_w.kstr("label", label);
    ls_w.kint("kind", kind);
    if detail != null && detail[0] != 0 { ls_w.kstr("detail", detail); }
    ls_w.key("sortText");
    ls_w.str(ls_cat(sort, label));
    ls_w.end();
}

fn ls_w_sym_item(prog: *LsProg, label: *u8, s: *LsSym, sort: *u8) {
    ls_w_item(label, ls_completion_kind(s.kind), ls_sym_signature(prog, s), sort);
}

// Is `name` from std/core and reserved for the runtime (not worth offering)?
fn ls_internal_name(name: *u8) bool {
    return (name[0] == 'r' && (name[1] == 't' || name[1] == 'b') && name[2] == '_') ||
           (name[0] == 'R' &&
           ((name[1] == 'b' && name[2] >= 'A' && name[2] <= 'Z') || (name[1] == 'B' && name[2] == '_') ||
           (name[1] == 'T' && name[2] == '_')));
}

// The members offered after `x.`: fields and methods of x's struct, members
// of enum x, functions `x.name` of struct x, `len`/`ptr` of slices and arrays.
fn ls_complete_members(prog: *LsProg, f: *LsFile, fnode: *Ast, field: *Ast) {
    let base = field.a;
    var decl: *LsSym = null;
    var static_ = false;
    if base.kind == AK.Ident && base.name >= 0 {
        let s = ls_lookup_name(prog, f, fnode, base.name);
        if s != null && (s.kind == SK.Struct || s.kind == SK.Enum || s.kind == SK.Alias) {
            decl = ls_ty_decl(prog, ls_ty_named(s.name), false);
            static_ = true;
        }
    }
    var bt: *LsTy = null;
    if !static_ {
        bt = ls_ty_unalias(prog, ls_type_of(prog, f, fnode, base));
        decl = ls_ty_decl(prog, bt, true);
    }
    if decl != null && (decl.kind == SK.Enum || !static_) {
        for i in 0..decl.decl.nkids {
            let m = decl.decl.kids[i];
            if m.name < 0 { continue; }
            var kind = SK.Field;
            if decl.kind == SK.Enum { kind = SK.Member; }
            let s = ls_sym(kind, decl.file, m, m.name, decl.file.tok_text(m.name));
            s.owner = decl.decl;
            ls_w_sym_item(prog, s.name, s, "0");
        }
    }
    if decl != null && decl.kind == SK.Struct {
        // methods: every `fn Name.x` of the program, in the order they are declared
        for fi in 0..prog.nfiles {
            let file = prog.files[fi];
            for di in 0..file.root.nkids {
                let m = file.root.kids[di];
                if m.kind != AK.Fn || m.flags & AF_METHOD == 0 || m.name < 0 || m.c == null || m.c.name < 0 {
                    continue;
                }
                if !str_eq(file.tok_text(m.name), decl.name) { continue; }
                let s = prog.get(ls_cat3(decl.name, ".", file.tok_text(m.c.name)));
                if s == null || s.decl != m { continue; } // a duplicate
                ls_w_sym_item(prog, file.tok_text(m.c.name), s, "1");
            }
        }
    }
    if bt != null {
        var b = bt;
        if b.kind == TY.Ptr { b = ls_ty_unalias(prog, b.elem); }
        if b != null && (b.kind == TY.Slice || b.kind == TY.Array) {
            ls_w_item("len", LS_CI_FIELD, "len: i64", "0");
            if b.kind == TY.Slice { ls_w_item("ptr", LS_CI_FIELD, ls_cat("ptr: *", ls_ty_text(b.elem)), "0"); }
        }
    }
}

// Names offered inside `import "..."`: the std modules and the .mg files next to `f`.
fn ls_complete_imports(f: *LsFile) {
    if ls_lib_dir != null {
        let std = ls_join(ls_lib_dir, "std");
        var d: OsDir;
        if os_dir_open(&d, std) == 0 {
            var e: OsDirEntry;
            while os_dir_next(&d, &e) > 0 {
                if ls_ends_with_mg(e.name) && e.name[0] != '.' {
                    let n = strlen(e.name);
                    ls_w_item(ls_cat("std/", ls_dup_n(e.name, n - 3)), LS_CI_MODULE, null, "0");
                }
            }
            os_dir_close(&d);
        }
    }
    if path_is_absolute(f.path) {
        var d: OsDir;
        if os_dir_open(&d, ls_dirname(f.path)) == 0 {
            var e: OsDirEntry;
            while os_dir_next(&d, &e) > 0 {
                if ls_ends_with_mg(e.name) && e.name[0] != '.' {
                    let n = strlen(e.name);
                    ls_w_item(ls_dup_n(e.name, n - 3), LS_CI_MODULE, null, "1");
                }
            }
            os_dir_close(&d);
        }
    }
}

// textDocument/completion
fn ls_completion(prog: *LsProg, f: *LsFile, off: i64) {
    ls_w.obj();
    ls_w.kbool("isIncomplete", false);
    ls_w.key("items");
    ls_w.arr();
    defer {
        ls_w.end_arr();
        ls_w.end();
    }
    let toks = f.lx.toks;
    // nothing inside comments, strings and characters (but module names inside `import "`)
    var i = 0;
    while i < f.lx.ntoks && toks[i].start < off {
        let t = &toks[i];
        if t.start < off && off < t.start + t.len && t.kind != TK.IDENT {
            if t.kind == TK.STR && i > 0 && toks[i - 1].kind == TK.IMPORT { ls_complete_imports(f); }
            if lex_is_comment(t.kind) || t.kind == TK.STR || t.kind == TK.CHAR || t.kind == TK.INT ||
               t.kind == TK.FLOAT {
                return;
            }
        }
        if t.kind == TK.LINE_COMMENT && t.start < off && off <= t.start + t.len { return; }
        if t.kind == TK.STR && off == t.start + t.len && t.len >= 1 &&
           (t.len == 1 || f.src[t.start + t.len - 1] != '"') {
            return; // an unterminated string runs to the end of the line
        }
        i += 1;
    }
    var t = f.token_before(off);
    // a partly typed name: complete it from what comes before it
    if t >= 0 && toks[t].kind == TK.IDENT && toks[t].start + toks[t].len >= off {
        var p = t - 1;
        while p >= 0 && lex_is_comment(toks[p].kind) { p -= 1; }
        if p >= 0 && toks[p].kind == TK.DOT {
            t = p;
        } else {
            t = t; // complete a plain name
        }
    }
    var scope_tok = t;
    if scope_tok < 0 { scope_tok = 0; }
    let path = ls_path_to(f, scope_tok);
    let fnode = path.func();
    if t >= 0 && toks[t].kind == TK.DOT {
        let leaf = path.leaf();
        if leaf.kind == AK.Field { ls_complete_members(prog, f, fnode, leaf); }
        return;
    }
    // locals, innermost first; then the program's names, built-ins and keywords
    let sc = ls_scope(f, fnode, scope_tok + 1);
    var k = sc.n - 1;
    while k >= 0 {
        let s = sc.syms[k];
        var shadowed = false;
        for j in k + 1..sc.n {
            if str_eq(sc.syms[j].name, s.name) { shadowed = true; }
        }
        if !shadowed { ls_w_sym_item(prog, s.name, s, "0"); }
        k -= 1;
    }
    for fi in 0..prog.nfiles {
        let table = ls_file_table(prog.files[fi]);
        for j in 0..table.cap {
            let key = table.keys[j];
            if key == null { continue; }
            let s = table.vals[j];
            if s.kind == SK.Method { continue; } // reached as Type.name
            if ls_internal_name(key) { continue; }
            if fi > 0 && prog.get(key) != s { continue; } // declared twice: the first one counts
            ls_w_sym_item(prog, key, s, "1");
        }
    }
    for j in 0..LS_NBUILTINS {
        let s = ls_sym(SK.Builtin, null, null, -1, ls_builtin_names[j]);
        ls_w_sym_item(prog, s.name, s, "2");
    }
    for j in 0..14 { ls_w_item(ls_prims[j], LS_CI_TYPE_PARAMETER, null, "2"); }
    for j in 0..LS_NKEYWORDS { ls_w_item(ls_keywords[j], LS_CI_KEYWORD, null, "3"); }
}

// ---------------------------------------------------------------- references and rename

struct LsRef {
    file: *LsFile,
    tok: i64,
}

struct LsRefs {
    items: *LsRef,
    n: i64,
    cap: i64,
}

fn LsRefs.add(self: *LsRefs, f: *LsFile, tok: i64) {
    for i in 0..self.n {
        if self.items[i].tok == tok && str_eq(self.items[i].file.path, f.path) { return; }
    }
    if self.n == self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 64; }
        let grown: *LsRef = arena_alloc(cap * sizeof(LsRef));
        if self.n > 0 { mem_copy(grown as *u8, self.items as *u8, self.n * sizeof(LsRef)); }
        self.items = grown;
        self.cap = cap;
    }
    self.items[self.n] = LsRef { file: f, tok: tok };
    self.n += 1;
}

// Does the text of `f` contain the name of `n` bytes at `p` as a whole word?
fn ls_text_has(f: *LsFile, p: *u8, n: i64) bool { return ls_bytes_have_word(f.src, f.len, p, n); }

fn ls_bytes_have_word(src: *u8, len: i64, p: *u8, n: i64) bool {
    var i = 0;
    while i + n <= len {
        if src[i] == p[0] && mem_eq(src + i, p, n) && (i == 0 || !lex_is_alnum(src[i - 1])) &&
           !lex_is_alnum(src[i + n]) {
            return true;
        }
        i += 1;
    }
    return false;
}

// The same test on a file that has not been parsed (its editor text if it is open).
fn ls_path_has_word(path: *u8, p: *u8, n: i64) bool {
    var st: OsStat;
    var dev: i64 = 0;
    var ino: u64 = 0;
    if os_stat(path, &st) == 0 {
        dev = st.dev;
        ino = st.ino;
    }
    var len = 0;
    let text = ls_doc_text_for(path, dev, ino, &len);
    if text != null { return ls_bytes_have_word(text, len, p, n); }
    let heap = read_file(path, &len);
    if heap == null { return false; }
    let found = ls_bytes_have_word(heap, len, p, n);
    free(heap);
    return found;
}

// Every token in tokens first..last of `f` (inside program `prog`) that refers to `target`.
fn ls_refs_in(prog: *LsProg, f: *LsFile, first: i64, last: i64, target: *LsSym, out: *LsRefs) {
    let name = target.name;
    var n = strlen(name);
    var p = name;
    if target.kind == SK.Method { // "Type.name": the occurrences are of "name"
        var dot = 0;
        while name[dot] != 0 && name[dot] != '.' { dot += 1; }
        p = name + dot + 1;
        n = strlen(p);
    }
    for t in first..last + 1 {
        if t >= f.lx.ntoks { break; }
        let k = &f.lx.toks[t];
        if k.kind != TK.IDENT || k.len != n || !mem_eq(f.src + k.start, p, n) { continue; }
        let s = ls_resolve(prog, f, t);
        if ls_sym_same(s, target) { out.add(f, t); }
    }
}

// All references to `target` (declaration included). Locals are searched in
// their function; everything else in the current program and in every
// workspace file, each file inside the program it makes on its own.
fn ls_find_refs(prog: *LsProg, target: *LsSym) *LsRefs {
    let out: *LsRefs = arena_alloc(sizeof(LsRefs));
    if target.kind == SK.Param || target.kind == SK.Local || target.kind == SK.LoopVar {
        let fnode = target.owner;
        if fnode != null { ls_refs_in(prog, target.file, fnode.tok, fnode.end, target, out); }
        return out;
    }
    var p = target.name;
    if target.kind == SK.Method {
        var dot = 0;
        while p[dot] != 0 && p[dot] != '.' { dot += 1; }
        p = p + dot + 1;
    }
    let n = strlen(p);
    for i in 0..prog.nfiles {
        let f = prog.files[i];
        if ls_text_has(f, p, n) { ls_refs_in(prog, f, 0, f.lx.ntoks - 1, target, out); }
    }
    let files = ls_workspace_files();
    for i in 0..files.n {
        if !ls_path_has_word(files.items[i], p, n) { continue; }
        let f = ls_load(files.items[i]);
        if f == null || prog.has(f) || !ls_text_has(f, p, n) { continue; }
        let other = ls_program(f);
        if !other.has(target.file) { continue; } // the declaration is not part of that program
        ls_refs_in(other, f, 0, f.lx.ntoks - 1, target, out);
    }
    return out;
}

// textDocument/references
fn ls_references(prog: *LsProg, f: *LsFile, off: i64, include_decl: bool) {
    let target = ls_resolve(prog, f, f.token_at(off));
    if target == null || target.file == null || target.kind == SK.File {
        ls_w.nul();
        return;
    }
    let refs = ls_find_refs(prog, target);
    ls_w.arr();
    for i in 0..refs.n {
        let r = refs.items[i];
        if !include_decl && r.tok == target.tok && str_eq(r.file.path, target.file.path) { continue; }
        let t = &r.file.lx.toks[r.tok];
        ls_w_location(r.file, t.start, t.start + t.len);
    }
    ls_w.end_arr();
}

// The symbol at `off` if it can be renamed (declared in source, not a built-in), else null.
fn ls_rename_target(prog: *LsProg, f: *LsFile, off: i64) *LsSym {
    let tok = f.token_at(off);
    if tok < 0 || f.lx.toks[tok].kind != TK.IDENT { return null; }
    let s = ls_resolve(prog, f, tok);
    if s == null || s.file == null || s.kind == SK.File || s.kind == SK.Builtin || s.kind == SK.Prim { return null; }
    return s;
}

// textDocument/prepareRename
fn ls_prepare_rename(prog: *LsProg, f: *LsFile, off: i64) {
    let s = ls_rename_target(prog, f, off);
    if s == null {
        ls_w.nul();
        return;
    }
    let tok = f.token_at(off);
    ls_w.obj();
    ls_w.key("range");
    ls_w_tok_range(f, tok);
    ls_w.kstr("placeholder", f.tok_text(tok));
    ls_w.end();
}

fn ls_valid_name(s: *u8) bool {
    if s == null || !lex_is_alpha(s[0]) { return false; }
    var i = 0;
    while s[i] != 0 {
        if !lex_is_alnum(s[i]) { return false; }
        i += 1;
    }
    return lex_keyword(s, i) == TK.IDENT;
}

// Does token `tok` of `f` name an asm operand implicitly, as the `x` of `in(reg) x`? The operand is
// then called `x` in the assembly text (`{x}`), which a rename does not see.
fn ls_implicit_asm_operand(f: *LsFile, tok: i64) bool {
    let path = ls_path_to(f, tok);
    for up in 0..path.n {
        let n = path.parent(up);
        if n == null { return false; }
        if n.kind == AK.AsmOperand { return n.name < 0 && n.a != null && n.a.kind == AK.Ident && n.a.tok == tok; }
        if n.kind == AK.Fn { return false; }
    }
    return false;
}

// textDocument/rename: a WorkspaceEdit, or an error message (returned) when the rename is refused.
fn ls_rename(prog: *LsProg, f: *LsFile, off: i64, new_name: *u8) *u8 {
    if !ls_valid_name(new_name) { return "the new name is not a valid identifier"; }
    let s = ls_rename_target(prog, f, off);
    if s == null { return "there is nothing to rename here"; }
    let refs = ls_find_refs(prog, s);
    for i in 0..refs.n {
        if ls_implicit_asm_operand(refs.items[i].file, refs.items[i].tok) {
            return "it is an asm operand that the assembly text refers to by this name; name the operand (`x = in(reg) x`) first";
        }
    }
    ls_w.obj();
    ls_w.key("changes");
    ls_w.obj();
    var done: *bool = arena_alloc(refs.n + 1);
    for i in 0..refs.n {
        if done[i] { continue; }
        let file = refs.items[i].file;
        ls_w.key(ls_file_uri(file));
        ls_w.arr();
        for j in i..refs.n {
            if done[j] || !str_eq(refs.items[j].file.path, file.path) { continue; }
            done[j] = true;
            ls_w.obj();
            ls_w.key("range");
            ls_w_tok_range(refs.items[j].file, refs.items[j].tok);
            ls_w.kstr("newText", new_name);
            ls_w.end();
        }
        ls_w.end_arr();
    }
    ls_w.end();
    ls_w.end();
    return null;
}

// ---------------------------------------------------------------- signature help

// textDocument/signatureHelp: inside the parentheses of a call, the called
// function's signature and which parameter the cursor is at. For a method
// called as `v.m(...)`, the receiver parameter is left out.
fn ls_signature_help(prog: *LsProg, f: *LsFile, off: i64) {
    let t = f.token_before(off);
    if t < 0 {
        ls_w.nul();
        return;
    }
    let path = ls_path_to(f, t);
    let fnode = path.func();
    let toks = f.lx.toks;
    var call: *Ast = null;
    var open = -1;
    var up = 0;
    while up < path.n && call == null {
        let n = path.parent(up);
        up += 1;
        if n.kind != AK.Call || n.a == null { continue; }
        var p = n.a.end + 1; // the `(` after the callee
        while p < f.lx.ntoks && lex_is_comment(toks[p].kind) { p += 1; }
        if p >= f.lx.ntoks || toks[p].kind != TK.LPAREN || toks[p].start >= off { continue; }
        let last = &toks[n.end];
        if last.kind == TK.RPAREN && n.end != p && last.start < off { continue; } // after the `)`
        call = n;
        open = p;
    }
    if call == null {
        ls_w.nul();
        return;
    }
    // the function, and whether its first parameter is filled by `v.` (a method call)
    var decl: *LsSym = null;
    let callee = call.a;
    if callee.kind == AK.Ident && callee.name >= 0 { decl = ls_lookup_name(prog, f, fnode, callee.name); }
    if callee.kind == AK.Field { decl = ls_resolve_field(prog, f, fnode, callee); }
    var skip = 0;
    if decl != null && decl.kind == SK.Method && callee.kind == AK.Field && callee.a != null {
        var is_type = false;
        if callee.a.kind == AK.Ident && callee.a.name >= 0 {
            let b = ls_lookup_name(prog, f, fnode, callee.a.name);
            is_type = b != null && (b.kind == SK.Struct || b.kind == SK.Alias || b.kind == SK.Enum);
        }
        if !is_type { skip = 1; }
    }
    var fn_file: *LsFile = null;
    var fn_node: *Ast = null;
    if decl != null && (decl.kind == SK.Fn || decl.kind == SK.Method) {
        fn_file = decl.file;
        fn_node = decl.decl;
    } else {
        let ty = ls_ty_unalias(prog, ls_type_of(prog, f, fnode, callee)); // a value of function type
        if ty != null && ty.kind == TY.Fn {
            fn_file = ty.file;
            fn_node = ty.node;
        }
    }
    if fn_node == null {
        ls_w.nul();
        return;
    }
    // which argument: commas at the call's own nesting level before the cursor
    var active = 0;
    var depth = 0;
    var k = open + 1;
    while k < f.lx.ntoks && toks[k].start < off {
        let kind = toks[k].kind;
        if kind == TK.LPAREN || kind == TK.LBRACK || kind == TK.LBRACE { depth += 1; }
        if kind == TK.RPAREN || kind == TK.RBRACK || kind == TK.RBRACE { depth -= 1; }
        if kind == TK.COMMA && depth == 0 { active += 1; }
        if depth < 0 { break; }
        k += 1;
    }
    var label: *u8 = null;
    if fn_node.kind == AK.Fn { label = ls_fn_signature(fn_file, fn_node); } else { label = fn_file.node_text(fn_node); }
    ls_w.obj();
    ls_w.key("signatures");
    ls_w.arr();
    ls_w.obj();
    ls_w.kstr("label", label);
    if fn_node.kind == AK.Fn {
        let doc = ls_doc_comment(fn_file, fn_node);
        if doc[0] != 0 {
            ls_w.key("documentation");
            ls_w.obj();
            ls_w.kstr("kind", "markdown");
            ls_w.kstr("value", doc);
            ls_w.end();
        }
    }
    ls_w.key("parameters");
    ls_w.arr();
    for i in skip..fn_node.nkids {
        let prm = fn_node.kids[i];
        ls_w.obj();
        ls_w.kstr("label", fn_file.node_text(prm));
        ls_w.end();
    }
    ls_w.end_arr();
    ls_w.end();
    ls_w.end_arr();
    ls_w.kint("activeSignature", 0);
    ls_w.kint("activeParameter", active);
    ls_w.end();
}
