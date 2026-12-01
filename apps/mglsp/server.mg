// mglsp/server - the protocol plumbing: messages in and out, open documents,
// URIs and positions.
//
// Messages are JSON-RPC 2.0, each preceded by a `Content-Length: N` header
// and a blank line, on stdin and stdout. Positions are (line, character),
// both 0-based, where a character is a UTF-16 code unit unless the client
// agreed to UTF-8 (LSP 3.17 `positionEncoding`); the compiler counts bytes.
//
// Names: ls_*, LsDoc.
import "std/os";
import "../mgfmt/support";
import "../mgfmt/lexer";
import "json";
import "sema";

// ---------------------------------------------------------------- reading messages

const LS_IN_CHUNK = 65536;
const LS_MAX_MESSAGE = 64 * 1024 * 1024; // a bigger message is read and dropped

var ls_in: *u8; // bytes read from stdin and not yet used: ls_in[ls_in_pos..ls_in_len]
var ls_in_pos: i64;
var ls_in_len: i64;
var ls_in_cap: i64;
var ls_in_eof: bool;
var ls_body: ByteBuf; // the current message

// Wait up to `ms` milliseconds (-1: for ever) for input. True if there is some
// (or the input has ended), false on timeout.
fn ls_input_ready(ms: i64) bool {
    if ls_in_pos < ls_in_len || ls_in_eof { return true; }
    var pfd: [2]i32; // struct pollfd { int fd; short events, revents; }
    pfd[0] = 0;
    pfd[1] = 1; // POLLIN
    var r: i64;
    loop {
        if OS_MACOS { r = syscall(0x20000e6, &pfd, 1, ms); } else { r = syscall(7, &pfd, 1, ms); }
        if r != -OS_EINTR { break; }
    }
    return r != 0;
}

// Read more input; false at the end of it.
fn ls_fill() bool {
    if ls_in_eof { return false; }
    if ls_in_pos > 0 && ls_in_pos == ls_in_len {
        ls_in_pos = 0;
        ls_in_len = 0;
    }
    if ls_in_cap - ls_in_len < LS_IN_CHUNK {
        if ls_in_pos > 0 { // move what is left to the front
            let rest = ls_in_len - ls_in_pos;
            for i in 0..rest { ls_in[i] = ls_in[ls_in_pos + i]; }
            ls_in_pos = 0;
            ls_in_len = rest;
        }
        if ls_in_cap - ls_in_len < LS_IN_CHUNK {
            ls_in_cap = ls_in_len + LS_IN_CHUNK;
            ls_in = realloc(ls_in, ls_in_cap);
        }
    }
    var n: i64;
    loop {
        n = sys_read(0, ls_in + ls_in_len, ls_in_cap - ls_in_len);
        if n != -OS_EINTR { break; }
    }
    if n <= 0 {
        ls_in_eof = true;
        return false;
    }
    ls_in_len += n;
    return true;
}

// One header line (without its line break) into `line`; false at the end of input.
fn ls_read_line(line: *ByteBuf) bool {
    line.clear();
    loop {
        while ls_in_pos < ls_in_len {
            let c = ls_in[ls_in_pos];
            ls_in_pos += 1;
            if c == '\n' {
                if line.len > 0 && line.data[line.len - 1] == '\r' { line.len -= 1; }
                return true;
            }
            if line.len < 4096 { line.put(c); } // a header is short; ignore the rest of a silly one
        }
        if !ls_fill() { return false; }
    }
    return false;
}

fn ls_lower(c: u8) u8 {
    if c >= 'A' && c <= 'Z' { return c + 32; }
    return c;
}

var ls_header: ByteBuf;

// The next message's body into ls_body. False at the end of input. A message
// without a usable Content-Length, or a too big one, comes out empty.
fn ls_read_message() bool {
    var length = -1;
    var any = false;
    loop {
        if !ls_read_line(&ls_header) { return false; }
        if ls_header.len == 0 {
            if any { break; }
            continue; // stray blank lines between messages
        }
        any = true;
        let h = ls_header.data;
        let name = "content-length:";
        if ls_header.len > 15 {
            var match_ = true;
            for i in 0..15 {
                if ls_lower(h[i]) != name[i] {
                    match_ = false;
                    break;
                }
            }
            if match_ {
                var i = 15;
                while i < ls_header.len && (h[i] == ' ' || h[i] == '\t') { i += 1; }
                var v = 0;
                var digits = 0;
                while i < ls_header.len && h[i] >= '0' && h[i] <= '9' && v < LS_MAX_MESSAGE * 16 {
                    v = v * 10 + (h[i] - '0') as i64;
                    digits += 1;
                    i += 1;
                }
                if digits > 0 { length = v; }
            }
        }
    }
    ls_body.clear();
    if length < 0 { return true; }
    let keep = length <= LS_MAX_MESSAGE;
    var left = length;
    while left > 0 {
        if ls_in_pos == ls_in_len && !ls_fill() { return false; }
        var n = ls_in_len - ls_in_pos;
        if n > left { n = left; }
        if keep { ls_body.write(ls_in + ls_in_pos, n); }
        ls_in_pos += n;
        left -= n;
    }
    if !keep { ls_body.clear(); }
    return true;
}

// ---------------------------------------------------------------- writing messages

var ls_w: JsonW; // the message being built
var ls_out_failed: bool;

fn ls_write_all(p: *u8, n: i64) {
    var done = 0;
    while done < n && !ls_out_failed {
        let w = sys_write(1, p + done, n - done);
        if w == -OS_EINTR { continue; }
        if w <= 0 {
            ls_out_failed = true;
            return;
        }
        done += w;
    }
}

// Send what ls_w holds as one message.
fn ls_send() {
    var head: ByteBuf;
    head.puts("Content-Length: ");
    head.put_int(ls_w.out.len);
    head.puts("\r\n\r\n");
    ls_write_all(head.data, head.len);
    head.release();
    ls_write_all(ls_w.out.data, ls_w.out.len);
    ls_w.reset();
    if ls_w.out.cap > 4 * 1024 * 1024 { ls_w.out.release(); } // do not keep a huge buffer
}

// Start a response to request `id` (its raw JSON, or null for `null`); the
// caller writes the result value, then calls ls_end_response.
fn ls_begin_response(id: *Json) {
    ls_w.reset();
    ls_w.obj();
    ls_w.kstr("jsonrpc", "2.0");
    ls_w.key("id");
    if id == null { ls_w.nul(); } else { ls_w.raw(id.raw, id.rawlen); }
    ls_w.key("result");
}

fn ls_end_response() {
    ls_w.end();
    ls_send();
}

fn ls_respond_null(id: *Json) {
    ls_begin_response(id);
    ls_w.nul();
    ls_end_response();
}

fn ls_respond_error(id: *Json, code: i64, msg: *u8) {
    ls_w.reset();
    ls_w.obj();
    ls_w.kstr("jsonrpc", "2.0");
    ls_w.key("id");
    if id == null { ls_w.nul(); } else { ls_w.raw(id.raw, id.rawlen); }
    ls_w.key("error");
    ls_w.obj();
    ls_w.kint("code", code);
    ls_w.kstr("message", msg);
    ls_w.end();
    ls_w.end();
    ls_send();
}

fn ls_begin_notification(method: *u8) {
    ls_w.reset();
    ls_w.obj();
    ls_w.kstr("jsonrpc", "2.0");
    ls_w.kstr("method", method);
    ls_w.key("params");
}

fn ls_end_notification() {
    ls_w.end();
    ls_send();
}

// window/logMessage (type 3 = info, 1 = error).
fn ls_log(kind: i64, msg: *u8) {
    ls_begin_notification("window/logMessage");
    ls_w.obj();
    ls_w.kint("type", kind);
    ls_w.kstr("message", msg);
    ls_w.end();
    ls_end_notification();
}

// ---------------------------------------------------------------- URIs

fn ls_hexval(c: u8) i64 {
    if c >= '0' && c <= '9' { return (c - '0') as i64; }
    if c >= 'a' && c <= 'f' { return (c - 'a') as i64 + 10; }
    if c >= 'A' && c <= 'F' { return (c - 'A') as i64 + 10; }
    return -1;
}

// The file path of a `file://` URI (percent-decoded, in the arena), or null.
fn ls_uri_to_path(uri: *u8) *u8 {
    if uri == null || !(uri[0] == 'f' && uri[1] == 'i' && uri[2] == 'l' && uri[3] == 'e' && uri[4] == ':') {
        return null;
    }
    var p = 5;
    if uri[5] == '/' && uri[6] == '/' {
        p = 7;
        while uri[p] != 0 && uri[p] != '/' { p += 1; } // an authority ("localhost") is ignored
    }
    var b: ByteBuf;
    while uri[p] != 0 && uri[p] != '?' && uri[p] != '#' {
        let c = uri[p];
        if c == '%' && ls_hexval(uri[p + 1]) >= 0 && ls_hexval(uri[p + 2]) >= 0 {
            b.put((ls_hexval(uri[p + 1]) * 16 + ls_hexval(uri[p + 2])) as u8);
            p += 3;
        } else {
            b.put(c);
            p += 1;
        }
    }
    if b.len == 0 || b.data[0] != '/' || mem_eq_zero(b.data, b.len) {
        b.release();
        return null;
    }
    let s = ls_abs_path(ls_dup_n(b.data, b.len));
    b.release();
    return s;
}

// True if the bytes contain a NUL (such a path cannot be used).
fn mem_eq_zero(p: *u8, n: i64) bool {
    for i in 0..n {
        if p[i] == 0 { return true; }
    }
    return false;
}

// `file://` + the percent-encoded path, the way VS Code writes it.
fn ls_path_to_uri(path: *u8) *u8 {
    var b: ByteBuf;
    b.puts("file://");
    var i = 0;
    while path[i] != 0 {
        let c = path[i];
        if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '/' || c == '-' ||
           c == '.' || c == '_' || c == '~' {
            b.put(c);
        } else {
            b.put('%');
            b.put("0123456789ABCDEF"[c >> 4]);
            b.put("0123456789ABCDEF"[c & 15]);
        }
        i += 1;
    }
    let s = ls_dup_n(b.data, b.len);
    b.release();
    return s;
}

// ---------------------------------------------------------------- open documents

struct LsDoc {
    uri: *u8, // heap copies
    path: *u8, // null if the URI is not a file
    text: *u8, // NUL-terminated
    len: i64,
    version: i64,
    dev: i64,
    ino: u64,
    dirty: bool, // its diagnostics are out of date
    ndiag: i64, // how many diagnostics were published last time
}

var ls_docs: **LsDoc;
var ls_ndocs: i64;
var ls_docs_cap: i64;

fn ls_heap_dup(p: *u8, n: i64) *u8 {
    let s: *u8 = alloc(n + 1);
    if n > 0 { mem_copy(s, p, n); }
    s[n] = 0;
    return s;
}

fn ls_doc_find(uri: *u8) *LsDoc {
    if uri == null { return null; }
    for i in 0..ls_ndocs {
        if str_eq(ls_docs[i].uri, uri) { return ls_docs[i]; }
    }
    return null;
}

fn ls_doc_stat(d: *LsDoc) {
    d.dev = 0;
    d.ino = 0;
    if d.path == null { return; }
    var st: OsStat;
    if os_stat(d.path, &st) == 0 {
        d.dev = st.dev;
        d.ino = st.ino;
    }
}

fn ls_doc_set_text(d: *LsDoc, text: *u8, len: i64) {
    free(d.text);
    d.text = ls_heap_dup(text, len);
    d.len = len;
    d.dirty = true;
}

fn ls_doc_open(uri: *u8, text: *u8, len: i64, version: i64) *LsDoc {
    var d = ls_doc_find(uri);
    if d == null {
        d = alloc_zeroed(sizeof(LsDoc));
        d.uri = ls_heap_dup(uri, strlen(uri));
        let path = ls_uri_to_path(uri);
        if path != null { d.path = ls_heap_dup(path, strlen(path)); }
        if ls_ndocs == ls_docs_cap {
            ls_docs_cap = ls_docs_cap * 2 + 8;
            ls_docs = realloc(ls_docs, ls_docs_cap * sizeof(*LsDoc));
        }
        ls_docs[ls_ndocs] = d;
        ls_ndocs += 1;
    }
    ls_doc_stat(d);
    ls_doc_set_text(d, text, len);
    d.version = version;
    return d;
}

fn ls_doc_close(uri: *u8) {
    for i in 0..ls_ndocs {
        let d = ls_docs[i];
        if str_eq(d.uri, uri) {
            free(d.uri);
            free(d.path);
            free(d.text);
            free(d);
            ls_docs[i] = ls_docs[ls_ndocs - 1];
            ls_ndocs -= 1;
            return;
        }
    }
}

// The editor's text of the file at `path` (or with that device and inode), if it is open.
fn ls_doc_text_for(path: *u8, dev: i64, ino: u64, len: *i64) *u8 {
    for i in 0..ls_ndocs {
        let d = ls_docs[i];
        if d.path == null { continue; }
        if str_eq(d.path, path) || (ino != 0 && d.ino == ino && d.dev == dev) {
            *len = d.len;
            return d.text;
        }
    }
    return null;
}

// The URI to report for a file: the editor's own when it has the file open.
fn ls_file_uri(f: *LsFile) *u8 {
    for i in 0..ls_ndocs {
        let d = ls_docs[i];
        if d.path != null && (str_eq(d.path, f.path) || (f.ino != 0 && d.ino == f.ino && d.dev == f.dev)) {
            return d.uri;
        }
        if d.path == null && str_eq(d.uri, f.path) { return d.uri; }
    }
    if f.path[0] != '/' { return f.path; } // a document without a path is known by its URI
    return ls_path_to_uri(f.path);
}

// The parsed file of an open document (null if it is not open).
fn ls_doc_file(d: *LsDoc) *LsFile {
    if d == null { return null; }
    if d.path != null {
        let f = ls_load(d.path);
        if f != null { return f; }
        return ls_load_text(d.path, d.text, d.len);
    }
    return ls_load_text(ls_dup(d.uri), d.text, d.len);
}

// ---------------------------------------------------------------- positions

var ls_utf16: bool = true; // positions count UTF-16 code units (else bytes)

// How many bytes the character at p[0..n] takes, and how many code units it counts for.
fn ls_char_size(p: *u8, n: i64, units: *i64) i64 {
    let c = p[0];
    if c < 0x80 || !ls_utf16 {
        *units = 1;
        return 1;
    }
    let k = json_utf8_len(p, n);
    if k == 0 {
        *units = 1; // an invalid byte: the client sees U+FFFD
        return 1;
    }
    if k == 4 { *units = 2; } else { *units = 1; }
    return k;
}

// The byte offset of position (line, character), clamped to the line and the file.
fn ls_offset(f: *LsFile, line: i64, character: i64) i64 {
    if line < 0 { return 0; }
    f.compute_lines();
    if line >= f.nlines { return f.len; }
    var start = 0;
    var end = 0;
    f.line_span(line, &start, &end);
    var p = start;
    var count = 0;
    while p < end && count < character {
        var units = 0;
        let k = ls_char_size(f.src + p, end - p, &units);
        if count + units > character { break; } // inside a surrogate pair
        count += units;
        p += k;
    }
    return p;
}

// Record (offset, units) every 256 bytes of line `l` (bytes start..end).
fn ls_checkpoints(f: *LsFile, l: i64, start: i64, end: i64) {
    f.ck = arena_alloc(((end - start) / 256 + 2) * 2 * sizeof(i64));
    f.ck_line = l;
    f.nck = 1;
    f.ck[0] = start;
    f.ck[1] = 0;
    var p = start;
    var count = 0;
    var last = start;
    while p < end {
        var units = 0;
        let k = ls_char_size(f.src + p, end - p, &units);
        count += units;
        p += k;
        if p - last >= 256 && p < end {
            f.ck[2 * f.nck] = p;
            f.ck[2 * f.nck + 1] = count;
            f.nck += 1;
            last = p;
        }
    }
}

// The position of byte offset `off`.
fn ls_position(f: *LsFile, off: i64, line: *i64, character: *i64) {
    var o = off;
    if o > f.len { o = f.len; }
    if o < 0 { o = 0; }
    let l = f.line_of(o);
    var start = 0;
    var end = 0;
    f.line_span(l, &start, &end);
    var p = start;
    var count = 0;
    // on a long line, start from the last checkpoint before `o` (a file that is one long line
    // would otherwise cost the square of its length)
    if end - start > 512 {
        if f.ck == null || f.ck_line != l { ls_checkpoints(f, l, start, end); }
        var lo = 0;
        var hi = f.nck - 1;
        while lo < hi {
            let mid = (lo + hi + 1) / 2;
            if f.ck[2 * mid] <= o { lo = mid; } else { hi = mid - 1; }
        }
        p = f.ck[2 * lo];
        count = f.ck[2 * lo + 1];
    }
    while p < o {
        var units = 0;
        let k = ls_char_size(f.src + p, o - p, &units);
        count += units;
        p += k;
    }
    *line = l;
    *character = count;
}

fn ls_w_position(f: *LsFile, off: i64) {
    var line = 0;
    var ch = 0;
    ls_position(f, off, &line, &ch);
    ls_w.obj();
    ls_w.kint("line", line);
    ls_w.kint("character", ch);
    ls_w.end();
}

fn ls_w_range(f: *LsFile, start: i64, end: i64) {
    ls_w.obj();
    ls_w.key("start");
    ls_w_position(f, start);
    ls_w.key("end");
    ls_w_position(f, end);
    ls_w.end();
}

fn ls_w_tok_range(f: *LsFile, tok: i64) {
    let t = &f.lx.toks[tok];
    ls_w_range(f, t.start, t.start + t.len);
}

fn ls_w_location(f: *LsFile, start: i64, end: i64) {
    ls_w.obj();
    ls_w.kstr("uri", ls_file_uri(f));
    ls_w.key("range");
    ls_w_range(f, start, end);
    ls_w.end();
}

// The byte offset a request's `position` points at.
fn ls_param_offset(f: *LsFile, params: *Json) i64 {
    let pos = json_get(params, "position");
    return ls_offset(f, json_int(json_get(pos, "line"), 0), json_int(json_get(pos, "character"), 0));
}
