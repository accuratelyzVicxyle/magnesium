// mglsp/check - diagnostics from the real compiler, and formatting by mgfmt.
//
// Diagnostics: the compiler checks the document's text as it is in the
// editor, saved or not. A compiler with the `check` command runs
// `magnesium check FILE --stdin` with the text on its standard input: it
// parses and type-checks without generating code, needs no `main`, finds
// imports next to FILE and reports up to 20 errors, each as
// `FILE:LINE:COL: error: message`, possibly followed by a `= help: ...` line.
// With an older compiler, the text is written to a private temporary
// directory with each `import "..."` string replaced by a path that leads
// from there to the file it meant, and `build -o /dev/null` checks that copy;
// its complaint that a library file has no `main` is ignored. Either way the
// compiler gets 10 seconds, and its output is read through a pipe.
//
// Formatting runs mgfmt's own lexer, parser and printer, with the same
// self-check mgfmt does before it lets output out.
//
// Names: ls_*.
import "std/os";
import "std/time";
import "std/path";
import "../mgfmt/support";
import "../mgfmt/lexer";
import "../mgfmt/ast";
import "../mgfmt/parser";
import "../mgfmt/doc";
import "../mgfmt/format";
import "json";
import "sema";
import "server";
import "features";

var ls_compiler: *u8; // path of the magnesium compiler (heap), or null
var ls_tmp_dir: *u8; // private temporary directory (heap), or null
var ls_check_mode: i64; // 0: not known yet, 1: `check` works, 2: use `build -o /dev/null`
var ls_stdin_for_mode: i64; // 0: not known yet, 1: `check ROOT --stdin-for FILE` works, 2: it does not

const LS_COMPILE_TIMEOUT_MS = 10000;
const LS_MAX_OUTPUT = 1024 * 1024;

// ---------------------------------------------------------------- finding things

// Follow symbolic links (at most 16) to the file a path finally names.
fn ls_follow_links(path: *u8) *u8 {
    var cur = ls_abs_path(path);
    for i in 0..16 {
        var buf: [4096]u8 = undefined;
        var r: i64;
        if OS_MACOS { r = syscall(0x200003a, cur, &buf, 4095); } else { r = syscall(89, cur, &buf, 4095); }
        if r <= 0 { return cur; }
        buf[r] = 0;
        if buf[0] == '/' { cur = ls_abs_path(&buf[0]); } else { cur = ls_join(ls_dirname(cur), &buf[0]); }
    }
    return cur;
}

// A program name looked up like a shell does: as given if it has a `/`, else on $PATH.
fn ls_find_program(name: *u8) *u8 {
    var i = 0;
    while name[i] != 0 {
        if name[i] == '/' {
            if ls_is_file(name) { return ls_abs_path(name); }
            return null;
        }
        i += 1;
    }
    let path = os_getenv("PATH");
    if path == null { return null; }
    var start = 0;
    var p = 0;
    loop {
        if path[p] == ':' || path[p] == 0 {
            if p > start {
                let cand = ls_join(ls_dup_n(path + start, p - start), name);
                if ls_is_file(cand) { return cand; }
            }
            if path[p] == 0 { break; }
            start = p + 1;
        }
        p += 1;
    }
    return null;
}

// The library directory that belongs to an executable in directory `dir`,
// searched like the compiler's find_lib_dir(): lib/, ../lib/magnesium/, ../lib/.
fn ls_lib_next_to(dir: *u8) *u8 {
    let cands: [3]*u8 = [ls_join(dir, "lib"), ls_join(dir, "../lib/magnesium"), ls_join(dir, "../lib")];
    for i in 0..3 {
        if ls_is_dir(ls_join(cands[i], "std")) { return cands[i]; }
    }
    return null;
}

fn ls_heap_str(s: *u8) *u8 {
    if s == null { return null; }
    return ls_heap_dup(s, strlen(s));
}

// Decide where the compiler and the library are. `self` is argv[0];
// `compiler` and `lib` are explicit settings (or null).
fn ls_setup_tools(self: *u8, compiler: *u8, lib: *u8) {
    var comp: *u8 = null;
    if compiler != null && compiler[0] != 0 {
        comp = ls_find_program(compiler);
    } else {
        let env = os_getenv("MGLSP_COMPILER");
        if env != null && env[0] != 0 { comp = ls_find_program(env); }
    }
    if comp == null && self != null {
        let me = ls_find_program(self);
        if me != null {
            let dir = ls_dirname(ls_follow_links(me));
            let cands: [3]*u8 = [ls_join(dir, "magnesium"), ls_join(dir, "../magnesium"),
                                 ls_join(dir, "../../magnesium")];
            for i in 0..3 {
                if comp == null && ls_is_file(cands[i]) { comp = cands[i]; }
            }
        }
    }
    if comp == null { comp = ls_find_program("magnesium"); }
    free(ls_compiler);
    ls_compiler = ls_heap_str(comp);

    var l: *u8 = null;
    if lib != null && lib[0] != 0 && ls_is_dir(lib) { l = ls_abs_path(lib); }
    if l == null {
        let env = os_getenv("MAGNESIUM_LIB");
        if env != null && env[0] != 0 { l = ls_abs_path(env); }
    }
    if l == null && comp != null { l = ls_lib_next_to(ls_dirname(ls_follow_links(comp))); }
    if l == null && self != null {
        let me = ls_find_program(self);
        if me != null {
            let dir = ls_dirname(ls_follow_links(me));
            l = ls_lib_next_to(dir);
            if l == null { l = ls_lib_next_to(ls_join(dir, "../..")); }
        }
    }
    free(ls_lib_dir);
    ls_lib_dir = ls_heap_str(l);
}

// ---------------------------------------------------------------- running the compiler

// Run `argv` (argv[0] is the program's path) with stdin from the file `input`
// (null: /dev/null) and stdout and stderr into `out` (at most LS_MAX_OUTPUT
// bytes kept). Returns the exit status, 128 + signal, -1 if it could not be
// started, -2 on timeout.
fn ls_run_capture(argv: **u8, input: *u8, out: *ByteBuf, timeout_ms: i64) i64 {
    var in_path = input;
    if in_path == null { in_path = "/dev/null"; }
    var fds: [2]i32;
    if os_pipe(&fds[0]) < 0 { return -1; }
    let pid = os_fork();
    if pid < 0 {
        sys_close(fds[0] as i64);
        sys_close(fds[1] as i64);
        return -1;
    }
    if pid == 0 {
        let in_fd = os_open(in_path, OS_O_RDONLY, 0);
        if in_fd >= 0 { os_dup2(in_fd, 0); }
        os_dup2(fds[1] as i64, 1);
        os_dup2(fds[1] as i64, 2);
        sys_close(fds[0] as i64);
        os_execve(argv[0], argv, os_environ());
        sys_exit(127);
        loop { }
    }
    sys_close(fds[1] as i64);
    let rfd = fds[0] as i64;
    let start = time_monotonic_ns();
    var timed_out = false;
    var buf: [4096]u8 = undefined;
    loop {
        let left = timeout_ms - time_since_ns(start) / 1000000;
        if left <= 0 {
            timed_out = true;
            break;
        }
        var pfd: [2]i32;
        pfd[0] = rfd as i32;
        pfd[1] = 1;
        var r: i64;
        if OS_MACOS { r = syscall(0x20000e6, &pfd, 1, left); } else { r = syscall(7, &pfd, 1, left); }
        if r == -OS_EINTR { continue; }
        if r < 0 { break; }
        if r == 0 { continue; } // the loop notices the timeout
        let n = sys_read(rfd, &buf[0], 4096);
        if n == -OS_EINTR { continue; }
        if n <= 0 { break; }
        if out.len + n <= LS_MAX_OUTPUT { out.write(&buf[0], n); }
    }
    sys_close(rfd);
    if timed_out { os_kill(pid, OS_SIGKILL); }
    var st: i32 = 0;
    if os_waitpid(pid, &st) < 0 { return -1; }
    if timed_out { return -2; }
    if os_exited(st) { return os_exit_code(st); }
    return 128 + os_term_signal(st);
}

// ---------------------------------------------------------------- the private copy

// Create the temporary directory once.
fn ls_ensure_tmp_dir() bool {
    if ls_tmp_dir != null { return true; }
    var base = os_getenv("TMPDIR");
    if base == null || base[0] == 0 { base = "/tmp"; }
    var b: ByteBuf;
    b.puts(base);
    if b.len > 0 && b.data[b.len - 1] == '/' { b.len -= 1; }
    b.puts("/mglsp-");
    b.put_int(os_getpid());
    let dir = ls_dup_n(b.data, b.len);
    b.release();
    let r = os_mkdir(dir, 0o700);
    if r < 0 && r != -OS_EEXIST { return false; }
    ls_tmp_dir = ls_heap_str(dir);
    return true;
}

// Remove the temporary directory (at exit).
fn ls_remove_tmp_dir() {
    if ls_tmp_dir == null { return; }
    var d: OsDir;
    if os_dir_open(&d, ls_tmp_dir) == 0 {
        var e: OsDirEntry;
        var names: LsNameList;
        while os_dir_next(&d, &e) > 0 {
            if e.name[0] != '.' { names.add(ls_join(ls_tmp_dir, e.name)); }
        }
        os_dir_close(&d);
        for i in 0..names.n { os_unlink(names.items[i]); }
    }
    os_rmdir(ls_tmp_dir);
}

struct LsNameList {
    items: [64]*u8,
    n: i64,
}

fn LsNameList.add(self: *LsNameList, s: *u8) {
    if self.n < 64 {
        self.items[self.n] = s;
        self.n += 1;
    }
}

// The base name for the copy of a document: its own name, made safe.
fn ls_copy_name(f: *LsFile) *u8 {
    var p = f.path;
    var i = 0;
    while f.path[i] != 0 {
        if f.path[i] == '/' { p = f.path + i + 1; }
        i += 1;
    }
    var b: ByteBuf;
    var k = 0;
    while p[k] != 0 && k < 100 {
        let c = p[k];
        if lex_is_alnum(c) || c == '.' || c == '-' || c == '_' { b.put(c); } else { b.put('_'); }
        k += 1;
    }
    if b.len == 0 || !ls_ends_with(b.data, b.len, ".mg") { b.puts(".mg"); }
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

fn ls_ends_with(p: *u8, n: i64, s: *u8) bool {
    let m = strlen(s);
    return n >= m && mem_eq(p + n - m, s, m);
}

// The text of `f` with every import string replaced by a path to the file it
// resolves to that works from the temporary directory (only the strings
// change, so lines stay where they are).
fn ls_rewrite_imports(f: *LsFile, out: *ByteBuf) {
    var done = 0;
    let toks = f.lx.toks;
    for i in 0..f.lx.ntoks {
        if toks[i].kind != TK.IMPORT { continue; }
        var j = i + 1;
        while j < f.lx.ntoks && lex_is_comment(toks[j].kind) { j += 1; }
        if j >= f.lx.ntoks || toks[j].kind != TK.STR { continue; }
        let t = &toks[j];
        if t.len < 2 || f.src[t.start + t.len - 1] != '"' { continue; }
        // the decoded name
        var nb: ByteBuf;
        f.lx.string_value(j, &nb);
        let name = ls_dup_n(nb.data, nb.len);
        nb.release();
        let target = ls_resolve_import(f, name);
        if target == null { continue; }
        out.write(f.src + done, t.start - done);
        // the compiler looks for `DIR/name` next to the copy: climb from there to the root first
        out.put('"');
        for up in 0..64 { out.puts("../"); }
        var k = 1;
        while target[k] != 0 {
            let c = target[k];
            if c == '"' || c == '\\' { out.put('\\'); }
            if c == '\n' { out.puts("\\n"); } else { out.put(c); }
            k += 1;
        }
        out.put('"');
        done = t.start + t.len;
    }
    out.write(f.src + done, f.len - done);
}

// ---------------------------------------------------------------- diagnostics

struct LsDiag {
    line: i64, // 0-based
    col: i64, // 0-based, bytes
    severity: i64, // 1 error, 2 warning, 3 information
    msg: *u8,
}

struct LsDiags {
    items: [200]LsDiag,
    n: i64,
}

// Add a diagnostic; returns its index, or -1 if it is a repeat or there are too many.
fn LsDiags.add(self: *LsDiags, line: i64, col: i64, severity: i64, msg: *u8) i64 {
    if self.n >= 200 { return -1; }
    for i in 0..self.n { // the same report twice is shown once
        let d = &self.items[i];
        if d.line == line && d.col == col && str_eq(d.msg, msg) { return -1; }
    }
    self.items[self.n] = LsDiag { line: line, col: col, severity: severity, msg: msg };
    self.n += 1;
    return self.n - 1;
}

// Parse a decimal number at s[*i]; -1 if there is none.
fn ls_parse_num(s: *u8, n: i64, i: *i64) i64 {
    var v = 0;
    var digits = 0;
    while *i < n && s[*i] >= '0' && s[*i] <= '9' && digits < 12 {
        v = v * 10 + (s[*i] - '0') as i64;
        *i += 1;
        digits += 1;
    }
    if digits == 0 { return -1; }
    return v;
}

// Is file `a` (as the compiler named it) the same file as `b`?
fn ls_same_file(a: *u8, b: *u8) bool {
    if str_eq(a, b) { return true; }
    let ca = ls_abs_path(a);
    let cb = ls_abs_path(b);
    if str_eq(ca, cb) { return true; }
    var sa: OsStat;
    var sb: OsStat;
    return os_stat(ca, &sa) == 0 && os_stat(cb, &sb) == 0 && sa.ino == sb.ino && sa.dev == sb.dev;
}

// The line (0-based) of the import in `f` that leads to `file`, or of the first import.
fn ls_import_line_for(f: *LsFile, file: *u8) i64 {
    var first = -1;
    let root = f.root;
    for i in 0..root.nkids {
        let d = root.kids[i];
        if d.kind != AK.Import { continue; }
        let line = f.lx.toks[d.tok].line - 1;
        if first < 0 { first = line; }
        let target = ls_resolve_import(f, ls_import_name(f, d));
        if target != null && ls_same_file(target, file) { return line; }
    }
    if first < 0 { return 0; }
    return first;
}

// Turn the compiler's output into diagnostics for `f`, whose copy was `copy`.
fn ls_parse_compiler_output(f: *LsFile, copy: *u8, out: *ByteBuf, diags: *LsDiags) {
    let s = out.data;
    let n = out.len;
    var p = 0;
    var last = -1; // the diagnostic that a `= help:` line belongs to
    while p < n {
        var e = p;
        while e < n && s[e] != '\n' { e += 1; }
        let line_start = p;
        let line_end = e;
        p = e + 1;
        // `      = help: did you mean `count`?` after an error's excerpt
        var h = line_start;
        while h < line_end && s[h] == ' ' { h += 1; }
        if ls_ends_with_at(s, line_end, h, "= help: ") {
            if last >= 0 {
                let d = &diags.items[last];
                d.msg = ls_cat3(d.msg, "\n", ls_dup_n(s + h + 2, line_end - h - 2));
            }
            continue;
        }
        let fatal = "magnesium: error: ";
        if line_end - line_start > strlen(fatal) && mem_eq(s + line_start, fatal, strlen(fatal)) {
            let msg = ls_dup_n(s + line_start + strlen(fatal), line_end - line_start - strlen(fatal));
            if ls_icontains(msg, "has no `main` function") { continue; }
            last = diags.add(0, 0, 1, msg);
            continue;
        }
        // FILE:LINE:COL: SEVERITY: MESSAGE; FILE may itself contain ':'
        var i = line_start;
        var found = false;
        var file_end = 0;
        var line = 0;
        var col = 0;
        var sev = 0;
        var msg_start = 0;
        while i < line_end && !found {
            if s[i] == ':' && i + 1 < line_end && s[i + 1] >= '0' && s[i + 1] <= '9' {
                var k = i + 1;
                let l = ls_parse_num(s, line_end, &k);
                if l >= 0 && k < line_end && s[k] == ':' {
                    k += 1;
                    let c = ls_parse_num(s, line_end, &k);
                    if c >= 0 && k + 1 < line_end && s[k] == ':' && s[k + 1] == ' ' {
                        k += 2;
                        var sv = 0;
                        if ls_ends_with_at(s, line_end, k, "error: ") { sv = 1; k += 7; }
                        else if ls_ends_with_at(s, line_end, k, "warning: ") { sv = 2; k += 9; }
                        else if ls_ends_with_at(s, line_end, k, "note: ") { sv = 3; k += 6; }
                        if sv > 0 {
                            found = true;
                            file_end = i;
                            line = l;
                            col = c;
                            sev = sv;
                            msg_start = k;
                        }
                    }
                }
            }
            i += 1;
        }
        if !found {
            if line_end > line_start && s[line_start] != ' ' { last = -1; } // `magnesium: 3 errors` and the like
            continue;
        }
        let file = ls_dup_n(s + line_start, file_end - line_start);
        let msg = ls_dup_n(s + msg_start, line_end - msg_start);
        if ls_same_file(file, copy) {
            var l0 = line - 1;
            if l0 < 0 { l0 = 0; }
            var c0 = col - 1;
            if c0 < 0 { c0 = 0; }
            last = diags.add(l0, c0, sev, msg);
        } else {
            var b: ByteBuf;
            b.puts("in ");
            b.write(s + line_start, msg_start - line_start);
            b.puts(msg);
            let text = ls_dup_n(b.data, b.len);
            b.release();
            last = diags.add(ls_import_line_for(f, file), 0, sev, text);
        }
    }
}

fn ls_ends_with_at(s: *u8, n: i64, at: i64, word: *u8) bool {
    let m = strlen(word);
    return at + m <= n && mem_eq(s + at, word, m);
}

// The range a diagnostic covers: from its column to the end of the token there.
fn ls_w_diag_range(f: *LsFile, d: *LsDiag) {
    var start = 0;
    var end = 0;
    f.line_span(d.line, &start, &end);
    var off = start + d.col;
    if off > end { off = end; }
    var stop = off;
    let tok = f.token_at(off);
    if tok >= 0 && f.lx.toks[tok].start == off { stop = off + f.lx.toks[tok].len; }
    else if off < end { stop = off + 1; }
    if stop > end && end > off { stop = end; }
    ls_w_range(f, off, stop);
}

fn ls_publish(uri: *u8, f: *LsFile, diags: *LsDiags, version: i64) {
    ls_begin_notification("textDocument/publishDiagnostics");
    ls_w.obj();
    ls_w.kstr("uri", uri);
    if version >= 0 { ls_w.kint("version", version); }
    ls_w.key("diagnostics");
    ls_w.arr();
    for i in 0..diags.n {
        let d = &diags.items[i];
        ls_w.obj();
        ls_w.key("range");
        ls_w_diag_range(f, d);
        ls_w.kint("severity", d.severity);
        ls_w.kstr("source", "magnesium");
        ls_w.kstr("message", d.msg);
        ls_w.end();
    }
    ls_w.end_arr();
    ls_w.end();
    ls_end_notification();
}

// Compile the document's current text and publish what the compiler says.
fn ls_check_doc(d: *LsDoc) {
    d.dirty = false;
    let f = ls_doc_file(d);
    var diags: LsDiags;
    if ls_compiler == null {
        ls_publish(d.uri, f, &diags, d.version);
        return;
    }
    if !ls_ensure_tmp_dir() { return; }
    let copy = ls_join(ls_tmp_dir, ls_copy_name(f));
    var out: ByteBuf;
    var argv: [6]*u8;
    var status = 0;
    var file = copy; // the name the compiler gives the document in its messages
    var done = false;
    if ls_check_mode != 2 && ls_stdin_for_mode != 2 && path_is_absolute(f.path) && !ls_has_main(f) {
        // a part of a larger program (a file with `main` next to it includes it): check that
        // program, with this file's text from stdin: `magnesium check ROOT --stdin-for FILE`
        var root: *LsFile = null;
        ls_program_root(f, &root);
        if root != null && write_file(copy, d.text, d.len) {
            file = f.path;
            argv = [ls_compiler, "check", root.path, "--stdin-for", f.path, null];
            status = ls_run_capture(&argv[0], copy, &out, LS_COMPILE_TIMEOUT_MS);
            let said = ls_dup_n(out.data, out.len);
            if status != 0 && ls_icontains(said, "unknown command") { // no `check` at all
                ls_check_mode = 2;
                ls_stdin_for_mode = 2;
                out.clear();
            } else if status != 0 && ls_icontains(said, "--stdin-for") { // `check` without it
                ls_stdin_for_mode = 2;
                out.clear();
            } else if status >= 0 {
                ls_stdin_for_mode = 1;
                ls_check_mode = 1;
                done = true;
            }
        }
    }
    if ls_check_mode != 2 && !done {
        // `magnesium check FILE --stdin`: the text comes from stdin, imports are found next to FILE
        if path_is_absolute(f.path) { file = f.path; }
        if !write_file(copy, d.text, d.len) { return; }
        argv = [ls_compiler, "check", file, "--stdin", null, null];
        status = ls_run_capture(&argv[0], copy, &out, LS_COMPILE_TIMEOUT_MS);
        if ls_check_mode == 0 {
            if status != 0 && ls_icontains(ls_dup_n(out.data, out.len), "unknown command") {
                ls_check_mode = 2;
            } else if status >= 0 {
                ls_check_mode = 1;
            }
        }
    }
    if ls_check_mode == 2 {
        // an older compiler: build a copy whose imports lead back to the right files
        file = copy;
        var text: ByteBuf;
        ls_rewrite_imports(f, &text);
        let ok = write_file(copy, text.data, text.len);
        text.release();
        if !ok { return; }
        out.clear();
        argv = [ls_compiler, "build", copy, "-o", "/dev/null", null];
        status = ls_run_capture(&argv[0], null, &out, LS_COMPILE_TIMEOUT_MS);
    }
    os_unlink(copy);
    if status == -2 {
        diags.add(0, 0, 2, "the compiler took too long (more than 10 s); no diagnostics");
    } else if status == -1 {
        diags.add(0, 0, 2, ls_cat("cannot run the compiler ", ls_compiler));
    } else if status >= 128 {
        diags.add(0, 0, 1, "the compiler crashed on this file");
    } else if status != 0 {
        ls_parse_compiler_output(f, file, &out, &diags);
    }
    out.release();
    ls_publish(d.uri, f, &diags, d.version);
    d.ndiag = diags.n;
}

// Publish an empty list (when a document is closed).
fn ls_clear_diagnostics(uri: *u8) {
    var diags: LsDiags;
    ls_begin_notification("textDocument/publishDiagnostics");
    ls_w.obj();
    ls_w.kstr("uri", uri);
    ls_w.key("diagnostics");
    ls_w.arr();
    ls_w.end_arr();
    ls_w.end();
    ls_end_notification();
}

// ---------------------------------------------------------------- formatting

// textDocument/formatting: one edit that replaces the whole text with mgfmt's
// output, no edit if it is formatted already, null if it does not parse.
fn ls_format(d: *LsDoc) {
    let f = ls_doc_file(d);
    if strlen(d.text) != d.len {
        ls_w.nul();
        return;
    }
    // mgfmt reports syntax errors on stderr; the editor shows the compiler's diagnostics instead
    let saved = os_dup(2);
    let null_fd = os_open("/dev/null", OS_O_WRONLY, 0);
    if null_fd >= 0 { os_dup2(null_fd, 2); }
    var pr: DocPrinter;
    let ok = ls_format_text(f.path, d.text, d.len, &pr);
    if saved >= 0 {
        os_dup2(saved, 2);
        sys_close(saved);
    }
    if null_fd >= 0 { sys_close(null_fd); }
    if !ok {
        ls_w.nul();
        pr.release();
        return;
    }
    ls_w.arr();
    if pr.out.len != d.len || !mem_eq(pr.out.data, d.text, d.len) {
        ls_w.obj();
        ls_w.key("range");
        ls_w_range(f, 0, f.len);
        ls_w.key("newText");
        ls_w.str_n(pr.out.data, pr.out.len);
        ls_w.end();
    }
    ls_w.end_arr();
    pr.release();
}

// mgfmt_source() of apps/mgfmt/mgfmt.mg: format, then read the result back
// and format it again until nothing changes.
fn ls_format_text(path: *u8, src: *u8, len: i64, pr: *DocPrinter) bool {
    let lx = lex_source(path, src);
    defer lx.msg.release(); // the lexer's error message buffer is on the heap
    if lx.failed { return false; }
    let ast = parse_file(lx);
    if ast == null { return false; }
    if !fmt_format(lx, ast, pr, false) { return false; }
    if pr.out.len == len && mem_eq(pr.out.data, src, len) { return true; }
    var prev: ByteBuf;
    var ok = false;
    for pass in 0..4 {
        prev.clear();
        prev.write(pr.out.data, pr.out.len);
        let lx2 = lex_source(path, prev.cstr());
        lx2.msg.release();
        var ast2: *Ast = null;
        if !lx2.failed { ast2 = parse_file(lx2); }
        if ast2 == null || !fmt_same_program(lx, lx2) { break; }
        if !fmt_format(lx2, ast2, pr, false) { break; }
        if pr.out.len == prev.len && mem_eq(pr.out.data, prev.data, prev.len) {
            ok = true;
            break;
        }
    }
    prev.release();
    return ok;
}
