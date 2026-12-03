// mglsp/sema - what the names in a Magnesium program refer to.
//
// A "program" is what the compiler would see when it builds a file: std/core,
// the file itself and everything it imports, transitively. Each file is read
// (from the editor's buffer if it is open there, else from disk), parsed with
// the tolerant parser (mglsp/syntax), and its top-level declarations go into
// one table, as they do in the compiler's single global namespace.
//
// Everything here lives in the arena and is rebuilt for each request; files
// are cached for the duration of one request only.
//
// On top of the table:
//   ls_path_to / ls_find_path   the chain of syntax nodes that contain a token
//   ls_scope                    the locals visible at a token (parameters, `let`/`var`, loop variables)
//   ls_resolve                  what an identifier token refers to
//   ls_type_of                  a simple type inference for expressions (enough for `x.` completion)
//
// Names: LsFile, LsProg, LsSym (SK kinds), LsTy (TY kinds), ls_*.
import "std/os";
import "std/fs";
import "std/path";
import "../mgfmt/support";
import "../mgfmt/lexer";
import "../mgfmt/ast";
import "syntax";

const LS_PATH_MAX = 4096;

// ---------------------------------------------------------------- configuration (set by the server)

var ls_lib_dir: *u8; // where `import "std/x"` is found; null if unknown
var ls_text_lookup: fn(*u8, i64, u64, *i64) *u8; // the editor's text of a file, if it is open there

// ---------------------------------------------------------------- strings in the arena

fn ls_dup_n(p: *u8, n: i64) *u8 {
    let s: *u8 = arena_alloc(n + 1);
    if n > 0 { mem_copy(s, p, n); }
    return s;
}

fn ls_dup(s: *u8) *u8 { return ls_dup_n(s, strlen(s)); }

fn ls_cat(a: *u8, b: *u8) *u8 {
    let na = strlen(a);
    let nb = strlen(b);
    let s: *u8 = arena_alloc(na + nb + 1);
    mem_copy(s, a, na);
    mem_copy(s + na, b, nb);
    return s;
}

fn ls_cat3(a: *u8, b: *u8, c: *u8) *u8 { return ls_cat(ls_cat(a, b), c); }

fn ls_streq_n(p: *u8, n: i64, s: *u8) bool { return strlen(s) == n && mem_eq(p, s, n); }

fn ls_hash(p: *u8, n: i64) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..n {
        h ^= p[i] as u64;
        h *= 0x100000001b3;
    }
    return h;
}

// ---------------------------------------------------------------- files

struct LsFile {
    path: *u8, // absolute and cleaned (or the document's URI when it has no path)
    dev: i64,
    ino: u64,
    src: *u8, // NUL-terminated
    len: i64,
    lx: *Lexer,
    root: *Ast,
    lines: *i64, // byte offset of the start of each line, computed on demand
    nlines: i64,
    next: *LsFile,
    table: *LsTable, // its top-level names, made on demand
    ck_line: i64, // a long line with checkpoints for ls_position: (offset, units) pairs every 256 bytes
    ck: *i64,
    nck: i64,
}

var ls_files: *LsFile; // this request's cache; cleared by ls_sema_reset

fn ls_sema_reset() { ls_files = null; }

// The cleaned absolute form of `path`, in the arena.
fn ls_abs_path(path: *u8) *u8 {
    var joined: [4096]u8 = undefined;
    var clean: [4096]u8 = undefined;
    if path_is_absolute(path) {
        if path_clean(path, &clean[0], LS_PATH_MAX) < 0 { return ls_dup(path); }
        return ls_dup(&clean[0]);
    }
    var cwd: [4096]u8 = undefined;
    if os_getcwd(&cwd[0], LS_PATH_MAX) < 0 { return ls_dup(path); }
    if path_join(&cwd[0], path, &joined[0], LS_PATH_MAX) < 0 { return ls_dup(path); }
    if path_clean(&joined[0], &clean[0], LS_PATH_MAX) < 0 { return ls_dup(&joined[0]); }
    return ls_dup(&clean[0]);
}

fn ls_dirname(path: *u8) *u8 {
    var out: [4096]u8 = undefined;
    if path_dirname(path, &out[0], LS_PATH_MAX) < 0 { return ls_dup("."); }
    return ls_dup(&out[0]);
}

fn ls_join(a: *u8, b: *u8) *u8 {
    var out: [4096]u8 = undefined;
    var clean: [4096]u8 = undefined;
    if path_join(a, b, &out[0], LS_PATH_MAX) < 0 { return ls_cat3(a, "/", b); }
    if path_clean(&out[0], &clean[0], LS_PATH_MAX) < 0 { return ls_dup(&out[0]); }
    return ls_dup(&clean[0]);
}

fn ls_is_file(path: *u8) bool {
    var st: OsStat;
    return os_stat(path, &st) == 0 && os_mode_is_file(st.mode);
}

fn ls_is_dir(path: *u8) bool {
    var st: OsStat;
    return os_stat(path, &st) == 0 && os_mode_is_dir(st.mode);
}

// Parse `src` (NUL-terminated, `len` bytes) as the file `path`.
fn ls_file_from_text(path: *u8, src: *u8, len: i64) *LsFile {
    let f: *LsFile = arena_alloc(sizeof(LsFile));
    f.path = path;
    f.src = src;
    f.len = len;
    f.lx = syn_lex(path, src, len);
    f.root = syn_parse(f.lx, null);
    return f;
}

// The file at `path` (absolute), parsed; from the editor if it is open there.
// Null if it cannot be read. Files are cached for the rest of the request.
fn ls_load(path: *u8) *LsFile {
    var st: OsStat;
    var dev: i64 = 0;
    var ino: u64 = 0;
    if os_stat(path, &st) == 0 {
        dev = st.dev;
        ino = st.ino;
    }
    var f = ls_files;
    while f != null {
        if str_eq(f.path, path) || (ino != 0 && f.ino == ino && f.dev == dev) { return f; }
        f = f.next;
    }
    var len = 0;
    var src: *u8 = null;
    if ls_text_lookup != null { src = ls_text_lookup(path, dev, ino, &len); }
    if src == null {
        if ino == 0 || !os_mode_is_file(st.mode) { return null; }
        let heap = read_file(path, &len);
        if heap == null { return null; }
        src = ls_dup_n(heap, len);
        free(heap);
    }
    let nf = ls_file_from_text(path, src, len);
    nf.dev = dev;
    nf.ino = ino;
    nf.next = ls_files;
    ls_files = nf;
    return nf;
}

// A file whose text comes from the editor and that may have no path on disk.
fn ls_load_text(path: *u8, src: *u8, len: i64) *LsFile {
    var f = ls_files;
    while f != null {
        if str_eq(f.path, path) { return f; }
        f = f.next;
    }
    let nf = ls_file_from_text(path, src, len);
    var st: OsStat;
    if os_stat(path, &st) == 0 {
        nf.dev = st.dev;
        nf.ino = st.ino;
    }
    nf.next = ls_files;
    ls_files = nf;
    return nf;
}

fn LsFile.compute_lines(self: *LsFile) {
    if self.lines != null { return; }
    var n = 1;
    for i in 0..self.len {
        if self.src[i] == '\n' { n += 1; }
    }
    self.lines = arena_alloc(n * sizeof(i64));
    self.nlines = n;
    var k = 1;
    for i in 0..self.len {
        if self.src[i] == '\n' {
            self.lines[k] = i + 1;
            k += 1;
        }
    }
}

// Start and end (before the newline) of 0-based line `line`.
fn LsFile.line_span(self: *LsFile, line: i64, start: *i64, end: *i64) {
    self.compute_lines();
    var l = line;
    if l < 0 { l = 0; }
    if l >= self.nlines {
        *start = self.len;
        *end = self.len;
        return;
    }
    *start = self.lines[l];
    var e = self.len;
    if l + 1 < self.nlines { e = self.lines[l + 1] - 1; }
    *end = e;
}

// The 0-based line that byte `off` is on.
fn LsFile.line_of(self: *LsFile, off: i64) i64 {
    self.compute_lines();
    var lo = 0;
    var hi = self.nlines - 1;
    while lo < hi {
        let mid = (lo + hi + 1) / 2;
        if self.lines[mid] <= off { lo = mid; } else { hi = mid - 1; }
    }
    return lo;
}

fn LsFile.tok_text(self: *LsFile, t: i64) *u8 {
    if t < 0 || t >= self.lx.ntoks { return ls_dup(""); }
    let k = &self.lx.toks[t];
    return ls_dup_n(self.src + k.start, k.len);
}

fn LsFile.tok_is(self: *LsFile, t: i64, s: *u8) bool {
    if t < 0 || t >= self.lx.ntoks { return false; }
    let k = &self.lx.toks[t];
    return ls_streq_n(self.src + k.start, k.len, s);
}

fn LsFile.tok_same(self: *LsFile, t: i64, p: *u8, n: i64) bool {
    if t < 0 || t >= self.lx.ntoks { return false; }
    let k = &self.lx.toks[t];
    return k.len == n && mem_eq(self.src + k.start, p, n);
}

// Byte offsets of a node: from its first token to the end of its last one.
fn LsFile.node_start(self: *LsFile, n: *Ast) i64 { return self.lx.toks[n.tok].start; }

fn LsFile.node_end(self: *LsFile, n: *Ast) i64 {
    var e = n.end;
    if e < n.tok { e = n.tok; }
    let k = &self.lx.toks[e];
    return k.start + k.len;
}

// The source text of a node, with every run of white space (and line breaks)
// squeezed to one space.
fn LsFile.node_text(self: *LsFile, n: *Ast) *u8 { return self.span_text(self.node_start(n), self.node_end(n)); }

fn LsFile.span_text(self: *LsFile, start: i64, end: i64) *u8 {
    var b: ByteBuf;
    var space = false;
    for i in start..end {
        let c = self.src[i];
        if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
            space = true;
            continue;
        }
        if space && b.len > 0 {
            let prev = b.data[b.len - 1];
            if prev != '(' && prev != '[' && c != ')' && c != ',' && c != ']' { b.put(' '); }
        }
        space = false;
        b.put(c);
    }
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

// The token at byte `off`: the one that contains it, or else an identifier
// (or string) that ends right there, which is where a cursor sits after typing
// a name. -1 if there is none.
fn LsFile.token_at(self: *LsFile, off: i64) i64 {
    let toks = self.lx.toks;
    var lo = 0;
    var hi = self.lx.ntoks - 1;
    while lo < hi { // the last token that starts at or before `off`
        let mid = (lo + hi + 1) / 2;
        if toks[mid].start <= off { lo = mid; } else { hi = mid - 1; }
    }
    let t = &toks[lo];
    if t.kind == TK.EOF { // right after the last token
        if lo > 0 && toks[lo - 1].start + toks[lo - 1].len == off && ls_tok_is_name(toks[lo - 1].kind) {
            return lo - 1;
        }
        return -1;
    }
    if t.start <= off && off < t.start + t.len {
        if !ls_tok_is_name(t.kind) && t.start == off && lo > 0 && toks[lo - 1].start + toks[lo - 1].len == off &&
           ls_tok_is_name(toks[lo - 1].kind) {
            return lo - 1; // `name|.`: the name, not the punctuation after it
        }
        return lo;
    }
    if t.start + t.len == off && ls_tok_is_name(t.kind) { return lo; }
    return -1;
}

// The last token that starts before byte `off` (-1 if none), skipping comments.
fn LsFile.token_before(self: *LsFile, off: i64) i64 {
    var i = self.lx.ntoks - 1;
    while i >= 0 && (self.lx.toks[i].start >= off || lex_is_comment(self.lx.toks[i].kind)) { i -= 1; }
    return i;
}

fn ls_tok_is_name(kind: i32) bool { return kind == TK.IDENT || kind == TK.STR; }

// ---------------------------------------------------------------- symbols

enum SK {
    None,
    Fn,
    Method,
    Struct,
    Enum,
    Alias,
    Const,
    Global,
    Field,
    Member,
    Param,
    Local,
    LoopVar,
    File, // an imported file (the import's string)
    Builtin, // print, assert, OS_MACOS, ...
    Prim, // i64, bool, ...
}

struct LsSym {
    kind: i32,
    file: *LsFile, // where it is declared (null for built-ins)
    decl: *Ast, // its declaration node
    tok: i64, // its name token in `file`; -1 for built-ins and files
    owner: *Ast, // Field, Member: the struct or enum; locals: the function
    name: *u8,
    target: *LsFile, // File: the imported file
}

fn ls_sym(kind: i32, file: *LsFile, decl: *Ast, tok: i64, name: *u8) *LsSym {
    let s: *LsSym = arena_alloc(sizeof(LsSym));
    s.kind = kind;
    s.file = file;
    s.decl = decl;
    s.tok = tok;
    s.name = name;
    return s;
}

// Two symbols are the same declaration.
fn ls_sym_same(a: *LsSym, b: *LsSym) bool {
    if a == null || b == null || a.kind != b.kind { return false; }
    if a.file == null || b.file == null { return str_eq(a.name, b.name); }
    return a.tok == b.tok && (a.file == b.file || str_eq(a.file.path, b.file.path));
}

// A hash table from names to symbols, in the arena.
struct LsTable {
    keys: **u8,
    vals: **LsSym,
    cap: i64,
    n: i64,
}

fn LsTable.find(self: *LsTable, p: *u8, n: i64) i64 {
    if self.cap == 0 { return -1; }
    var i = (ls_hash(p, n) as i64) & (self.cap - 1);
    loop {
        let k = self.keys[i];
        if k == null { return -1 - i; }
        if ls_streq_n(p, n, k) { return i; }
        i = (i + 1) & (self.cap - 1);
    }
    return -1;
}

fn LsTable.get_n(self: *LsTable, p: *u8, n: i64) *LsSym {
    let i = self.find(p, n);
    if i < 0 { return null; }
    return self.vals[i];
}

fn LsTable.get(self: *LsTable, name: *u8) *LsSym { return self.get_n(name, strlen(name)); }

// Add `name` unless it is there already (the first declaration wins, as the
// compiler reports the second one as a redefinition).
fn LsTable.put(self: *LsTable, name: *u8, sym: *LsSym) {
    if (self.n + 1) * 2 > self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 512; }
        let keys: **u8 = arena_alloc(cap * sizeof(*u8));
        let vals: **LsSym = arena_alloc(cap * sizeof(*LsSym));
        let old_keys = self.keys;
        let old_vals = self.vals;
        let old_cap = self.cap;
        self.keys = keys;
        self.vals = vals;
        self.cap = cap;
        self.n = 0;
        for i in 0..old_cap {
            if old_keys[i] != null { self.put(old_keys[i], old_vals[i]); }
        }
    }
    let n = strlen(name);
    let i = self.find(name, n);
    if i >= 0 { return; }
    let slot = -1 - i;
    self.keys[slot] = name;
    self.vals[slot] = sym;
    self.n += 1;
}

// ---------------------------------------------------------------- programs

struct LsProg {
    files: **LsFile, // std/core first, then the file the program is made for, then the imports
    nfiles: i64,
    cap: i64,
}

// The declaration of a top-level name; the first one wins, as the compiler
// reports a second one as a redefinition.
fn LsProg.get_n(self: *LsProg, p: *u8, n: i64) *LsSym {
    for i in 0..self.nfiles {
        let s = ls_file_table(self.files[i]).get_n(p, n);
        if s != null { return s; }
    }
    return null;
}

fn LsProg.get(self: *LsProg, name: *u8) *LsSym { return self.get_n(name, strlen(name)); }

fn LsProg.has(self: *LsProg, f: *LsFile) bool {
    for i in 0..self.nfiles {
        if self.files[i] == f { return true; }
    }
    return false;
}

fn LsProg.add_file(self: *LsProg, f: *LsFile) {
    if self.nfiles == self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 16; }
        let grown: **LsFile = arena_alloc(cap * sizeof(*LsFile));
        if self.nfiles > 0 { mem_copy(grown as *u8, self.files as *u8, self.nfiles * sizeof(*LsFile)); }
        self.files = grown;
        self.cap = cap;
    }
    self.files[self.nfiles] = f;
    self.nfiles += 1;
}

// The file an `import "name";` in file `from` refers to, found the way the
// compiler's resolve_import() does: name, name.mg (next to the importing
// file), then LIB/name.mg and LIB/name. Null if there is none.
fn ls_resolve_import(from: *LsFile, name: *u8) *u8 {
    if name == null || name[0] == 0 { return null; }
    var cands: [4]*u8;
    var n = 0;
    if path_is_absolute(from.path) { // `dir/name` even when name starts with `/`, as the compiler does
        let dir = ls_dirname(from.path);
        cands[0] = ls_abs_path(ls_cat3(dir, "/", name));
        cands[1] = ls_abs_path(ls_cat3(dir, "/", ls_cat(name, ".mg")));
        n = 2;
    }
    if ls_lib_dir != null {
        cands[n] = ls_abs_path(ls_cat3(ls_lib_dir, "/", ls_cat(name, ".mg")));
        cands[n + 1] = ls_abs_path(ls_cat3(ls_lib_dir, "/", name));
        n += 2;
    }
    for i in 0..n {
        if ls_is_file(cands[i]) { return cands[i]; }
    }
    return null;
}

// The decoded text of an import's string token.
fn ls_import_name(f: *LsFile, d: *Ast) *u8 {
    if d.name < 0 { return null; }
    var b: ByteBuf;
    f.lx.string_value(d.name, &b);
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

// The table of the top-level names declared in `f` (methods as "Type.name").
fn ls_file_table(f: *LsFile) *LsTable {
    if f.table != null { return f.table; }
    f.table = arena_alloc(sizeof(LsTable));
    let root = f.root;
    for i in 0..root.nkids {
        let d = root.kids[i];
        if d.kind == AK.Impl && d.a != null && d.a.name >= 0 && d.a.flags & AF_QUALIFIED == 0 { // trait: its functions are methods
            for k in 0..d.nkids {
                let m = d.kids[k];
                if m.name < 0 { continue; }
                let full = ls_cat3(f.tok_text(d.a.name), ".", f.tok_text(m.name));
                f.table.put(full, ls_sym(SK.Method, f, m, m.name, full));
            }
            continue;
        }
        if d.name < 0 { continue; }
        var kind = SK.None;
        match d.kind {
            AK.Fn => {
                if d.flags & AF_METHOD != 0 {
                    if d.c == null || d.c.name < 0 { continue; }
                    let full = ls_cat3(f.tok_text(d.name), ".", f.tok_text(d.c.name));
                    f.table.put(full, ls_sym(SK.Method, f, d, d.c.name, full));
                    continue;
                }
                kind = SK.Fn;
            }
            AK.Struct => { kind = SK.Struct; }
            AK.Enum => { kind = SK.Enum; }
            AK.TypeAlias => { kind = SK.Alias; }
            AK.Const => { kind = SK.Const; }
            AK.GlobalVar => { kind = SK.Global; }
            AK.Trait => { kind = SK.Struct; } // trait: shown as `trait Name`
        }
        if kind == SK.None { continue; }
        let name = f.tok_text(d.name);
        f.table.put(name, ls_sym(kind, f, d, d.name, name));
    }
    return f.table;
}

// The program `f` belongs to when it is compiled on its own: std/core, `f`,
// and every file they import.
fn ls_program(f: *LsFile) *LsProg {
    let prog: *LsProg = arena_alloc(sizeof(LsProg));
    if ls_lib_dir != null {
        let core = ls_load(ls_join(ls_lib_dir, "std/core.mg"));
        if core != null && core != f && !str_eq(core.path, f.path) { prog.add_file(core); }
    }
    prog.add_file(f);
    var i = 0;
    while i < prog.nfiles && i < 4096 {
        let g = prog.files[i];
        i += 1;
        for k in 0..g.root.nkids {
            let d = g.root.kids[k];
            if d.kind != AK.Import { continue; }
            let path = ls_resolve_import(g, ls_import_name(g, d));
            if path == null { continue; }
            let h = ls_load(path);
            if h != null && !prog.has(h) { prog.add_file(h); }
        }
    }
    return prog;
}

// Does `f` declare `fn main`?
fn ls_has_main(f: *LsFile) bool {
    for i in 0..f.root.nkids {
        let d = f.root.kids[i];
        if d.kind == AK.Fn && d.flags & AF_METHOD == 0 && f.tok_is(d.name, "main") { return true; }
    }
    return false;
}

// The program to look names up in for file `f`. A file with `fn main` is a
// program of its own. A file without one may be a part of a program that
// uses names it does not import itself (apps/mgdis/elf.mg calls functions of
// image.mg, which mgdis.mg imports): if a file with `main` in the same
// directory includes `f`, its program is used.
fn ls_program_for(f: *LsFile) *LsProg {
    var root: *LsFile = null;
    return ls_program_root(f, &root);
}

// ls_program_for, also giving the file with `main` whose program it is
// (null when `f` is a program of its own).
fn ls_program_root(f: *LsFile, root: **LsFile) *LsProg {
    *root = null;
    let own = ls_program(f);
    if ls_has_main(f) || !path_is_absolute(f.path) { return own; }
    let dir = ls_dirname(f.path);
    var d: OsDir;
    if os_dir_open(&d, dir) < 0 { return own; }
    var names: [64]*u8;
    var n = 0;
    var e: OsDirEntry;
    while os_dir_next(&d, &e) > 0 && n < 64 {
        let name = e.name;
        let len = strlen(name);
        if name[0] != '.' && len > 3 && ls_streq_n(name + len - 3, 3, ".mg") {
            names[n] = ls_join(dir, name);
            n += 1;
        }
    }
    os_dir_close(&d);
    for i in 0..n {
        if str_eq(names[i], f.path) || !ls_path_has_word(names[i], "main", 4) { continue; } // cheap test first
        let g = ls_load(names[i]);
        if g == null || g == f || !ls_has_main(g) { continue; }
        let prog = ls_program(g);
        if prog.has(f) {
            *root = g;
            return prog;
        }
    }
    return own;
}

// ---------------------------------------------------------------- built-ins

var ls_prims: [14]*u8 = ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "isize", "usize", "f32", "f64", "bool",
                         "void"];

const LS_NBUILTINS = 16;

var ls_builtin_names: [LS_NBUILTINS]*u8 = [
    "print", "println", "printf", "printfln", "eprintf", "eprintfln", "format", "assert", "syscall", "sqrt", "mem_copy",
    "mem_fill", "OS_MACOS", "OS_LINUX", "ARCH_X86_64", "ARCH_AARCH64",
];

var ls_builtin_sigs: [LS_NBUILTINS]*u8 = [
    "fn print(args...)", "fn println(args...)", "fn printf(fmt, args...)", "fn printfln(fmt, args...)",
    "fn eprintf(fmt, args...)", "fn eprintfln(fmt, args...)", "fn format(dest, fmt, args...) i64",
    "fn assert(cond: bool)", "fn syscall(n: i64, args...) i64", "fn sqrt(x: f64) f64",
    "fn mem_copy(dst: *void, src: *void, n: i64)", "fn mem_fill(dst: *void, byte: u8, n: i64)", "const OS_MACOS: bool",
    "const OS_LINUX: bool", "const ARCH_X86_64: bool", "const ARCH_AARCH64: bool",
];

var ls_builtin_docs: [LS_NBUILTINS]*u8 = [
    "Built-in. Prints each argument in turn, with no separator: strings (`*u8`, `[]u8`), integers, `bool`, floats; other pointers in hexadecimal.",
    "Built-in. `print`, then a newline.",
    "Built-in. Formatted output to stdout. `fmt` is a string literal with `{}` for the next argument and `{:SPEC}`, SPEC = `[[fill]align][+][#][0][width][.precision][type]` (types `d x X b o c`); `{{` and `}}` are braces. Checked at compile time.",
    "Built-in. `printf`, then a newline.", "Built-in. `printf` to stderr (stdout is flushed first).",
    "Built-in. `eprintf`, then a newline.",
    "Built-in. Formats like `printf` into `dest`: a `[]u8` or `*[N]u8` buffer (cut to fit, NUL-terminated; returns the length of the whole text), a `*StrBuf` (appended; returns the bytes added) or a `*FmtOut` sink.",
    "Built-in. Does nothing when `cond` is true; otherwise prints `panic: assertion failed at file.mg:LINE` and exits with status 1. Never removed.",
    "Built-in. Executes the `syscall` instruction with number `n` and up to six arguments; returns the kernel's result (errors as `-errno`).",
    "Built-in. Square root of an `f32` or `f64` (one instruction).",
    "Built-in. Copies `n` bytes from `src` to `dst` (the regions should not overlap).",
    "Built-in. Sets `n` bytes at `dst` to `byte`.",
    "Built-in compile-time constant: true when compiling for macOS (`--target`).",
    "Built-in compile-time constant: true when compiling for Linux (`--target`).",
    "Built-in compile-time constant: true when compiling for x86-64.",
    "Built-in compile-time constant: true when compiling for AArch64.",
];

fn ls_builtin_index(p: *u8, n: i64) i64 {
    for i in 0..LS_NBUILTINS {
        if ls_streq_n(p, n, ls_builtin_names[i]) { return i; }
    }
    return -1;
}

fn ls_is_prim(p: *u8, n: i64) bool {
    for i in 0..14 {
        if ls_streq_n(p, n, ls_prims[i]) { return true; }
    }
    return false;
}

// ---------------------------------------------------------------- node paths

const LS_MAX_PATH = 8192;

struct LsPath {
    nodes: **Ast,
    n: i64,
}

fn ls_contains(n: *Ast, tok: i64) bool { return n != null && n.tok <= tok && tok <= n.end; }

// The child of `n` that contains `tok`, or null.
fn ls_child_at(n: *Ast, tok: i64) *Ast {
    if ls_contains(n.a, tok) { return n.a; }
    if ls_contains(n.b, tok) { return n.b; }
    if ls_contains(n.c, tok) { return n.c; }
    // kids are in source order: binary search would do, but lists are short
    for i in 0..n.nkids {
        let k = n.kids[i];
        if ls_contains(k, tok) { return k; }
        if k.tok > tok { break; }
    }
    return null;
}

// The chain of nodes from the file down to the innermost one containing `tok`.
fn ls_path_to(f: *LsFile, tok: i64) *LsPath {
    let p: *LsPath = arena_alloc(sizeof(LsPath));
    var cap = 32;
    p.nodes = arena_alloc(cap * sizeof(*Ast));
    var n = f.root;
    while n != null && p.n < LS_MAX_PATH {
        if p.n == cap {
            let grown: **Ast = arena_alloc(cap * 2 * sizeof(*Ast));
            mem_copy(grown as *u8, p.nodes as *u8, cap * sizeof(*Ast));
            p.nodes = grown;
            cap *= 2;
        }
        p.nodes[p.n] = n;
        p.n += 1;
        n = ls_child_at(n, tok);
    }
    return p;
}

fn LsPath.leaf(self: *LsPath) *Ast { return self.nodes[self.n - 1]; }

fn LsPath.parent(self: *LsPath, up: i64) *Ast {
    if self.n - 1 - up < 0 { return null; }
    return self.nodes[self.n - 1 - up];
}

// The function declaration on the path, or null.
fn LsPath.func(self: *LsPath) *Ast {
    if self.n >= 2 && self.nodes[1].kind == AK.Fn { return self.nodes[1]; }
    if self.n >= 3 && (self.nodes[1].kind == AK.Impl || self.nodes[1].kind == AK.Trait) && self.nodes[2].kind == AK.Fn {
        return self.nodes[2]; // trait: a function of a trait or an impl
    }
    return null;
}

// ---------------------------------------------------------------- scopes

struct LsScope {
    syms: **LsSym,
    n: i64,
    cap: i64,
}

fn LsScope.add(self: *LsScope, s: *LsSym) {
    if self.n == self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 32; }
        let grown: **LsSym = arena_alloc(cap * sizeof(*LsSym));
        if self.n > 0 { mem_copy(grown as *u8, self.syms as *u8, self.n * sizeof(*LsSym)); }
        self.syms = grown;
        self.cap = cap;
    }
    self.syms[self.n] = s;
    self.n += 1;
}

// The names that pattern `p` binds: a name inside a variant's payload (`Some(x)`), a field
// named alone in a field pattern (`Rect { w, h: _ }`). (The compiler also reads a name there
// as a variant when the payload is an enum that has one of that name; that is not known here.)
fn ls_pattern_binds(f: *LsFile, fnode: *Ast, p: *Ast, top: bool, out: *LsScope, depth: i64) {
    if p == null || depth > 200 { return; }
    if p.kind == AK.Ident && !top && p.name >= 0 && !f.tok_is(p.name, "_") {
        let s = ls_sym(SK.Local, f, p, p.name, f.tok_text(p.name));
        s.owner = fnode;
        out.add(s);
    } else if p.kind == AK.Call {
        for i in 0..p.nkids { ls_pattern_binds(f, fnode, p.kids[i], false, out, depth + 1); }
    } else if p.kind == AK.FieldPat {
        for i in 0..p.nkids {
            let k = p.kids[i];
            if k.a == null && k.name >= 0 {
                let s = ls_sym(SK.Local, f, k, k.name, f.tok_text(k.name));
                s.owner = fnode;
                out.add(s);
            } else {
                ls_pattern_binds(f, fnode, k.a, false, out, depth + 1);
            }
        }
    } else if p.kind == AK.Paren {
        ls_pattern_binds(f, fnode, p.a, top, out, depth + 1);
    } else if p.kind == AK.Tuple { // (a, Some(b))
        for i in 0..p.nkids { ls_pattern_binds(f, fnode, p.kids[i], false, out, depth + 1); }
    }
}

// The names of the tuple pattern `p` of `let (a, (b, _)) = ...` and `for (k, v) in ...`.
fn ls_tuple_binds(f: *LsFile, fnode: *Ast, p: *Ast, kind: i32, out: *LsScope, depth: i64) {
    if p == null || depth > 200 { return; }
    for i in 0..p.nkids {
        let k = p.kids[i];
        if k.kind == AK.Tuple {
            ls_tuple_binds(f, fnode, k, kind, out, depth + 1);
        } else if k.kind == AK.Ident && k.name >= 0 && !f.tok_is(k.name, "_") {
            let s = ls_sym(kind, f, k, k.name, f.tok_text(k.name));
            s.owner = fnode;
            out.add(s);
        }
    }
}

// The parameters of a closure, function literal or local function `n` (inside its body).
fn ls_closure_binds(f: *LsFile, fnode: *Ast, n: *Ast, out: *LsScope) {
    if n.kind == AK.LocalFn && n.name >= 0 { // it can call itself
        let s = ls_sym(SK.Local, f, n, n.name, f.tok_text(n.name));
        s.owner = fnode;
        out.add(s);
    }
    for i in 0..n.nkids {
        let p = n.kids[i];
        if p.kind == AK.Param && p.name >= 0 && !f.tok_is(p.name, "_") {
            let s = ls_sym(SK.Param, f, p, p.name, f.tok_text(p.name));
            s.owner = fnode;
            out.add(s);
        }
    }
}

// The names bound by the `x is P` in condition `c` (also joined by `&&`) that end before `tok`.
fn ls_is_binds(f: *LsFile, fnode: *Ast, c: *Ast, tok: i64, out: *LsScope, depth: i64) {
    if c == null || depth > 200 { return; }
    if c.kind == AK.Is && c.end < tok { ls_pattern_binds(f, fnode, c.b, true, out, depth + 1); }
    if c.kind == AK.Paren { ls_is_binds(f, fnode, c.a, tok, out, depth + 1); }
    if c.kind == AK.Binary && f.lx.toks[c.name].kind == TK.ANDAND {
        ls_is_binds(f, fnode, c.a, tok, out, depth + 1);
        ls_is_binds(f, fnode, c.b, tok, out, depth + 1);
    }
}

fn ls_scope_walk(f: *LsFile, fnode: *Ast, n: *Ast, tok: i64, out: *LsScope, depth: i64) {
    if n == null || depth > 4000 { return; }
    // clos: closure parameters in its body; the names of a tuple pattern where they are written
    if n.kind == AK.Closure && ls_contains(n.a, tok) { ls_closure_binds(f, fnode, n, out); }
    if (n.kind == AK.FnLit || n.kind == AK.LocalFn) && ls_contains(n.b, tok) { ls_closure_binds(f, fnode, n, out); }
    if n.kind == AK.LetTuple && n.nkids > 0 && ls_contains(n.kids[0], tok) {
        ls_tuple_binds(f, fnode, n.kids[0], SK.Local, out, 0);
    }
    if n.kind == AK.For && n.name < 0 && n.nkids > 0 && (ls_contains(n.c, tok) || ls_contains(n.kids[0], tok)) {
        ls_tuple_binds(f, fnode, n.kids[0], SK.LoopVar, out, 0);
    }
    if n.kind == AK.Arm && (ls_contains(n.a, tok) || ls_contains(n.b, tok)) { // a match arm's bindings
        for i in 0..n.nkids { ls_pattern_binds(f, fnode, n.kids[i], true, out, 0); }
    }
    if (n.kind == AK.If || n.kind == AK.While) && (ls_contains(n.a, tok) || ls_contains(n.b, tok)) {
        ls_is_binds(f, fnode, n.a, tok, out, 0); // `if x is V(a)`: a in the body (and later in the condition)
    }
    if n.kind == AK.Block {
        for i in 0..n.nkids {
            let k = n.kids[i];
            if k.tok > tok { return; }
            if ls_contains(k, tok) {
                ls_scope_walk(f, fnode, k, tok, out, depth + 1);
                return;
            }
            if k.kind == AK.Let && k.name >= 0 && k.end < tok {
                let s = ls_sym(SK.Local, f, k, k.name, f.tok_text(k.name));
                s.owner = fnode;
                out.add(s);
            }
            if k.kind == AK.LetTuple && k.nkids > 0 && k.end < tok { ls_tuple_binds(f, fnode, k.kids[0], SK.Local, out, 0); }
            if k.kind == AK.LocalFn && k.name >= 0 && k.end < tok {
                let s = ls_sym(SK.Local, f, k, k.name, f.tok_text(k.name));
                s.owner = fnode;
                out.add(s);
            }
        }
        return;
    }
    if n.kind == AK.For && ls_contains(n.c, tok) && n.name >= 0 {
        let s = ls_sym(SK.LoopVar, f, n, n.name, f.tok_text(n.name));
        s.owner = fnode;
        out.add(s);
    }
    let c = ls_child_at(n, tok);
    if c != null { ls_scope_walk(f, fnode, c, tok, out, depth + 1); }
}

// The local names visible at token `tok` of function `fnode`, outermost first
// (so a later entry shadows an earlier one of the same name).
fn ls_scope(f: *LsFile, fnode: *Ast, tok: i64) *LsScope {
    let out: *LsScope = arena_alloc(sizeof(LsScope));
    if fnode == null { return out; }
    for i in 0..fnode.nkids {
        let p = fnode.kids[i];
        if p.kind == AK.Param && p.name >= 0 {
            let s = ls_sym(SK.Param, f, p, p.name, f.tok_text(p.name));
            s.owner = fnode;
            out.add(s);
        }
    }
    if ls_contains(fnode.b, tok) { ls_scope_walk(f, fnode, fnode.b, tok, out, 0); }
    return out;
}

// What the plain name at token `tok` (inside function `fnode`, or null) means.
fn ls_lookup_name(prog: *LsProg, f: *LsFile, fnode: *Ast, tok: i64) *LsSym {
    let t = &f.lx.toks[tok];
    let p = f.src + t.start;
    let sc = ls_scope(f, fnode, tok);
    var i = sc.n - 1;
    while i >= 0 {
        if ls_streq_n(p, t.len, sc.syms[i].name) { return sc.syms[i]; }
        i -= 1;
    }
    let g = prog.get_n(p, t.len);
    if g != null { return g; }
    let b = ls_builtin_index(p, t.len);
    if b >= 0 { return ls_sym(SK.Builtin, null, null, -1, ls_builtin_names[b]); }
    if ls_is_prim(p, t.len) { return ls_sym(SK.Prim, null, null, -1, ls_dup_n(p, t.len)); }
    return null;
}

// A field of a struct declaration (or a member of an enum) called like token `tok` of `f`.
fn ls_member_of(decl_file: *LsFile, decl: *Ast, p: *u8, n: i64) *LsSym {
    if decl == null { return null; }
    for i in 0..decl.nkids {
        let k = decl.kids[i];
        if k.name >= 0 && decl_file.tok_same(k.name, p, n) {
            var kind = SK.Field;
            if decl.kind == AK.Enum { kind = SK.Member; }
            let s = ls_sym(kind, decl_file, k, k.name, ls_dup_n(p, n));
            s.owner = decl;
            return s;
        }
    }
    return null;
}

// ---------------------------------------------------------------- types

enum TY { Unknown, Named, Ptr, Array, Slice, Fn, Null }

struct LsTy {
    kind: i32,
    name: *u8, // Named
    elem: *LsTy, // Ptr, Array, Slice; Fn: the result (null for none)
    len: *u8, // Array: the length as written
    file: *LsFile, // Fn: where `node` is
    node: *Ast, // Fn: the function type node or the function declaration
}

fn ls_ty(kind: i32, elem: *LsTy) *LsTy {
    let t: *LsTy = arena_alloc(sizeof(LsTy));
    t.kind = kind;
    t.elem = elem;
    return t;
}

fn ls_ty_named(name: *u8) *LsTy {
    let t = ls_ty(TY.Named, null);
    t.name = name;
    return t;
}

// The type that a type node of file `f` stands for.
fn ls_ty_of_node(f: *LsFile, n: *Ast) *LsTy {
    if n == null { return null; }
    match n.kind {
        AK.TypeName => {
            if n.name < 0 { return null; }
            return ls_ty_named(f.tok_text(n.name));
        }
        AK.TypePtr => { return ls_ty(TY.Ptr, ls_ty_of_node(f, n.a)); }
        AK.TypeSlice => { return ls_ty(TY.Slice, ls_ty_of_node(f, n.a)); }
        AK.TypeArray => {
            let t = ls_ty(TY.Array, ls_ty_of_node(f, n.b));
            if n.a != null && n.a.end >= n.a.tok { t.len = f.node_text(n.a); } else { t.len = ls_dup("?"); }
            return t;
        }
        AK.TypeFn => {
            let t = ls_ty(TY.Fn, ls_ty_of_node(f, n.a));
            t.file = f;
            t.node = n;
            return t;
        }
    }
    return null;
}

// The type of a function declaration as a value.
fn ls_ty_of_fn(f: *LsFile, d: *Ast) *LsTy {
    let t = ls_ty(TY.Fn, ls_ty_of_node(f, d.a));
    t.file = f;
    t.node = d;
    return t;
}

fn ls_ty_text_into(b: *ByteBuf, t: *LsTy, depth: i64) {
    if t == null || depth > 64 {
        b.puts("?");
        return;
    }
    match t.kind {
        TY.Named => { b.puts(t.name); }
        TY.Ptr => {
            b.put('*');
            ls_ty_text_into(b, t.elem, depth + 1);
        }
        TY.Slice => {
            b.puts("[]");
            ls_ty_text_into(b, t.elem, depth + 1);
        }
        TY.Array => {
            b.put('[');
            b.puts(t.len);
            b.put(']');
            ls_ty_text_into(b, t.elem, depth + 1);
        }
        TY.Fn => {
            if t.node.kind == AK.TypeFn {
                b.puts(t.file.node_text(t.node));
            } else {
                b.puts("fn(");
                for i in 0..t.node.nkids {
                    if i > 0 { b.puts(", "); }
                    let p = t.node.kids[i];
                    if p.a != null { b.puts(t.file.node_text(p.a)); }
                }
                b.put(')');
                if t.node.a != null {
                    b.put(' ');
                    b.puts(t.file.node_text(t.node.a));
                }
            }
        }
        TY.Null => { b.puts("null"); }
        else => { b.puts("?"); }
    }
}

fn ls_ty_text(t: *LsTy) *u8 {
    var b: ByteBuf;
    ls_ty_text_into(&b, t, 0);
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

// Follow type aliases.
fn ls_ty_unalias(prog: *LsProg, t: *LsTy) *LsTy {
    var cur = t;
    for i in 0..16 {
        if cur == null || cur.kind != TY.Named { return cur; }
        let s = prog.get(cur.name);
        if s == null || s.kind != SK.Alias { return cur; }
        let next = ls_ty_of_node(s.file, s.decl.a);
        if next == null { return cur; }
        cur = next;
    }
    return cur;
}

// The struct (or enum) declaration a type names, looking through aliases and
// one level of pointer when `deref` is set. Null if it names none.
fn ls_ty_decl(prog: *LsProg, t: *LsTy, deref: bool) *LsSym {
    var u = ls_ty_unalias(prog, t);
    if deref && u != null && u.kind == TY.Ptr { u = ls_ty_unalias(prog, u.elem); }
    if u == null || u.kind != TY.Named { return null; }
    let s = prog.get(u.name);
    if s == null || (s.kind != SK.Struct && s.kind != SK.Enum) { return null; }
    return s;
}

var ls_infer_depth: i64;

// The declared or inferred type of a symbol.
fn ls_sym_type(prog: *LsProg, s: *LsSym) *LsTy {
    if s == null || s.file == null { return null; }
    let d = s.decl;
    match s.kind {
        SK.Param, SK.Field => { return ls_ty_of_node(s.file, d.a); }
        SK.Local, SK.Global, SK.Const => {
            if d.kind == AK.LocalFn { return ls_ty_of_fn(s.file, d); }
            if d.kind == AK.Ident { return null; } // a name in a tuple pattern
            if d.a != null { return ls_ty_of_node(s.file, d.a); }
            if d.b != null {
                var fnode: *Ast = null;
                if s.kind == SK.Local { fnode = s.owner; }
                return ls_type_of(prog, s.file, fnode, d.b);
            }
            return null;
        }
        SK.LoopVar => {
            if d.b != null { return ls_type_of(prog, s.file, s.owner, d.a); } // a range: the type of its start
            let c = ls_ty_unalias(prog, ls_type_of(prog, s.file, s.owner, d.a));
            if c == null { return null; }
            if c.kind == TY.Array || c.kind == TY.Slice { return c.elem; }
            if c.kind == TY.Ptr {
                let a = ls_ty_unalias(prog, c.elem);
                if a != null && a.kind == TY.Array { return a.elem; }
            }
            return null;
        }
        SK.Fn, SK.Method => { return ls_ty_of_fn(s.file, d); }
        SK.Member => { return ls_ty_named(s.file.tok_text(s.owner.name)); }
    }
    return null;
}

fn ls_is_literal_kind(k: i32) bool { return k == AK.Int || k == AK.Float || k == AK.Char; }

// The type of expression `e` of file `f` (in function `fnode`, or null), or
// null when the simple rules here cannot tell.
fn ls_type_of(prog: *LsProg, f: *LsFile, fnode: *Ast, e: *Ast) *LsTy {
    if e == null || ls_infer_depth > 48 { return null; }
    ls_infer_depth += 1;
    let t = ls_type_of_inner(prog, f, fnode, e);
    ls_infer_depth -= 1;
    return t;
}

fn ls_type_of_inner(prog: *LsProg, f: *LsFile, fnode: *Ast, e: *Ast) *LsTy {
    match e.kind {
        AK.Int, AK.SizeOf => { return ls_ty_named("i64"); }
        AK.Float => { return ls_ty_named("f64"); }
        AK.Char => { return ls_ty_named("u8"); }
        AK.Bool => { return ls_ty_named("bool"); }
        AK.Str => { return ls_ty(TY.Ptr, ls_ty_named("u8")); }
        AK.Null => { return ls_ty(TY.Null, null); }
        AK.Paren, AK.Try => { return ls_type_of(prog, f, fnode, e.a); }
        AK.Cast => { return ls_ty_of_node(f, e.b); }
        AK.StructLit => {
            if e.name < 0 { return null; }
            return ls_ty_named(f.tok_text(e.name));
        }
        AK.ArrayLit => {
            if e.nkids == 0 { return null; }
            let t = ls_ty(TY.Array, ls_type_of(prog, f, fnode, e.kids[0]));
            var b: ByteBuf;
            b.put_int(e.nkids);
            t.len = ls_dup_n(b.data, b.len);
            b.release();
            return t;
        }
        AK.Ident => {
            if e.name < 0 { return null; }
            let s = ls_lookup_name(prog, f, fnode, e.name);
            if s == null { return null; }
            if s.kind == SK.Builtin {
                if s.name[0] == 'O' || s.name[0] == 'A' { return ls_ty_named("bool"); }
                return null;
            }
            return ls_sym_type(prog, s);
        }
        AK.Field => {
            let s = ls_resolve_field(prog, f, fnode, e);
            if s == null {
                // `.len` and `.ptr` of slices and arrays
                if e.name < 0 { return null; }
                let base = ls_ty_unalias(prog, ls_type_of(prog, f, fnode, e.a));
                if base == null { return null; }
                var b = base;
                if b.kind == TY.Ptr { b = ls_ty_unalias(prog, b.elem); }
                if b == null { return null; }
                if f.tok_is(e.name, "len") && (b.kind == TY.Slice || b.kind == TY.Array) { return ls_ty_named("i64"); }
                if f.tok_is(e.name, "ptr") && b.kind == TY.Slice { return ls_ty(TY.Ptr, b.elem); }
                return null;
            }
            return ls_sym_type(prog, s);
        }
        AK.Call => {
            let callee = e.a;
            if callee == null { return null; }
            if callee.kind == AK.Ident && callee.name >= 0 && f.tok_is(callee.name, "sqrt") {
                if e.nkids > 0 { return ls_type_of(prog, f, fnode, e.kids[0]); }
                return ls_ty_named("f64");
            }
            if callee.kind == AK.Ident && callee.name >= 0 &&
               (f.tok_is(callee.name, "syscall") || f.tok_is(callee.name, "format")) {
                let s = ls_lookup_name(prog, f, fnode, callee.name);
                if s != null && s.kind == SK.Builtin { return ls_ty_named("i64"); }
            }
            let ct = ls_ty_unalias(prog, ls_type_of(prog, f, fnode, callee));
            if ct == null || ct.kind != TY.Fn { return null; }
            return ct.elem;
        }
        AK.Index => {
            let base = ls_ty_unalias(prog, ls_type_of(prog, f, fnode, e.a));
            if base == null { return null; }
            var elem: *LsTy = null;
            if base.kind == TY.Array || base.kind == TY.Slice {
                elem = base.elem;
            } else if base.kind == TY.Ptr {
                let inner = ls_ty_unalias(prog, base.elem);
                if inner != null && inner.kind == TY.Array { elem = inner.elem; } else { elem = base.elem; }
            }
            if e.flags & AF_RANGE != 0 { return ls_ty(TY.Slice, elem); }
            return elem;
        }
        AK.Unary => {
            let inner = ls_type_of(prog, f, fnode, e.a);
            let op = f.lx.toks[e.name].kind;
            if op == TK.STAR {
                let u = ls_ty_unalias(prog, inner);
                if u != null && u.kind == TY.Ptr { return u.elem; }
                return null;
            }
            if op == TK.AMP {
                if inner == null { return null; }
                return ls_ty(TY.Ptr, inner);
            }
            if op == TK.ANDAND {
                if inner == null { return null; }
                return ls_ty(TY.Ptr, ls_ty(TY.Ptr, inner));
            }
            if op == TK.BANG { return ls_ty_named("bool"); }
            return inner;
        }
        AK.Binary => {
            let op = f.lx.toks[e.name].kind;
            if op == TK.EQ || op == TK.NE || op == TK.LT || op == TK.LE || op == TK.GT || op == TK.GE ||
               op == TK.ANDAND || op == TK.OROR {
                return ls_ty_named("bool");
            }
            var l = e.a;
            var r = e.b;
            if l != null && ls_is_literal_kind(l.kind) && r != null { // the literal takes the other side's type
                let tmp = l;
                l = r;
                r = tmp;
            }
            let lt = ls_type_of(prog, f, fnode, l);
            if op == TK.MINUS && lt != null && lt.kind == TY.Ptr {
                let rt = ls_type_of(prog, f, fnode, r);
                if rt != null && rt.kind == TY.Ptr { return ls_ty_named("i64"); }
            }
            return lt;
        }
    }
    return null;
}

// What `x.name` (a Field node) refers to: a field or method of x's struct, a
// member of enum `x`, or method `x.name` of struct `x`. Null if unknown.
fn ls_resolve_field(prog: *LsProg, f: *LsFile, fnode: *Ast, e: *Ast) *LsSym {
    if e.name < 0 || e.a == null { return null; }
    let nt = &f.lx.toks[e.name];
    let np = f.src + nt.start;
    // `Type.name` where `Type` names a struct, an enum or an alias of one
    if e.a.kind == AK.Ident && e.a.name >= 0 {
        let base = ls_lookup_name(prog, f, fnode, e.a.name);
        if base != null && (base.kind == SK.Struct || base.kind == SK.Enum || base.kind == SK.Alias) {
            let decl = ls_ty_decl(prog, ls_ty_named(base.name), false);
            if decl == null { return null; }
            if decl.kind == SK.Enum { return ls_member_of(decl.file, decl.decl, np, nt.len); }
            return prog.get(ls_cat3(decl.name, ".", ls_dup_n(np, nt.len)));
        }
    }
    let decl = ls_ty_decl(prog, ls_type_of(prog, f, fnode, e.a), true);
    if decl == null || decl.kind != SK.Struct { return null; }
    let field = ls_member_of(decl.file, decl.decl, np, nt.len);
    if field != null { return field; }
    return prog.get(ls_cat3(decl.name, ".", ls_dup_n(np, nt.len)));
}

// ---------------------------------------------------------------- resolution

// What token `tok` of file `f` refers to (a use or a declaration), or null.
fn ls_resolve(prog: *LsProg, f: *LsFile, tok: i64) *LsSym {
    if tok < 0 || tok >= f.lx.ntoks { return null; }
    let kind = f.lx.toks[tok].kind;
    if kind != TK.IDENT && kind != TK.STR { return null; }
    let path = ls_path_to(f, tok);
    let n = path.leaf();
    let fnode = path.func();
    let parent = path.parent(1);
    if kind == TK.STR {
        if n.kind == AK.Import && n.name == tok {
            let target = ls_resolve_import(f, ls_import_name(f, n));
            if target == null { return null; }
            let s = ls_sym(SK.File, f, n, tok, target);
            s.target = ls_load(target);
            return s;
        }
        return null;
    }
    if n.name != tok {
        // the method name of `fn Type.name`
        if n.kind == AK.Ident && parent != null && parent.kind == AK.Fn && parent.c == n {
            return prog.get(ls_cat3(f.tok_text(parent.name), ".", f.tok_text(tok)));
        }
        return null;
    }
    match n.kind {
        AK.Ident => {
            if parent != null && parent.kind == AK.Fn && parent.c == n {
                return prog.get(ls_cat3(f.tok_text(parent.name), ".", f.tok_text(tok)));
            }
            return ls_lookup_name(prog, f, fnode, tok);
        }
        AK.TypeName, AK.StructLit => {
            var s = prog.get(f.tok_text(tok));
            if s == null && ls_is_prim(f.src + f.lx.toks[tok].start, f.lx.toks[tok].len) {
                s = ls_sym(SK.Prim, null, null, -1, f.tok_text(tok));
            }
            return s;
        }
        AK.Field => {
            let s = ls_resolve_field(prog, f, fnode, n);
            if s != null { return s; }
            // `.len` and `.ptr` of a slice or an array: described, not declared anywhere
            if f.tok_is(tok, "len") || f.tok_is(tok, "ptr") {
                let t = ls_type_of(prog, f, fnode, n);
                if t != null {
                    return ls_sym(SK.Builtin, null, null, -1,
                                  ls_cat3(ls_cat3("(field) ", f.tok_text(tok), ": "), ls_ty_text(t), ""));
                }
            }
            return null;
        }
        AK.FieldInit => {
            if parent == null || parent.kind != AK.StructLit || parent.name < 0 { return null; }
            let decl = ls_ty_decl(prog, ls_ty_named(f.tok_text(parent.name)), false);
            if decl == null { return null; }
            return ls_member_of(decl.file, decl.decl, f.src + f.lx.toks[tok].start, f.lx.toks[tok].len);
        }
        AK.Fn => {
            if n.flags & AF_METHOD != 0 { return prog.get(f.tok_text(tok)); } // the type of a method
            return ls_decl_sym(prog, f, n, SK.Fn);
        }
        AK.Param => {
            let s = ls_sym(SK.Param, f, n, tok, f.tok_text(tok));
            s.owner = fnode;
            return s;
        }
        AK.Let, AK.LocalFn => {
            let s = ls_sym(SK.Local, f, n, tok, f.tok_text(tok));
            s.owner = fnode;
            return s;
        }
        AK.For => {
            let s = ls_sym(SK.LoopVar, f, n, tok, f.tok_text(tok));
            s.owner = fnode;
            return s;
        }
        AK.StructField, AK.EnumMember => {
            var k = SK.Field;
            if n.kind == AK.EnumMember { k = SK.Member; }
            let s = ls_sym(k, f, n, tok, f.tok_text(tok));
            s.owner = parent;
            return s;
        }
        AK.Struct => { return ls_decl_sym(prog, f, n, SK.Struct); }
        AK.Enum => { return ls_decl_sym(prog, f, n, SK.Enum); }
        AK.TypeAlias => { return ls_decl_sym(prog, f, n, SK.Alias); }
        AK.Const => { return ls_decl_sym(prog, f, n, SK.Const); }
        AK.GlobalVar => { return ls_decl_sym(prog, f, n, SK.Global); }
    }
    return null;
}

// The symbol of a top-level declaration: the table's entry when it is this
// declaration, else (a duplicate) a symbol of its own.
fn ls_decl_sym(prog: *LsProg, f: *LsFile, d: *Ast, kind: i32) *LsSym {
    let name = f.tok_text(d.name);
    let s = prog.get(name);
    if s != null && s.decl == d { return s; }
    return ls_sym(kind, f, d, d.name, name);
}
