// mgfmt/support - memory, byte buffers and diagnostics shared by the Magnesium
// front end (lexer, parser) and the formatter built on it.
//
// Names: arena_* (bump allocator), ByteBuf (growable byte buffer), diag_* (error reports).

// ---------------------------------------------------------------- arena
//
// Tokens, syntax tree nodes and layout documents are allocated from one arena
// and released together with `arena_reset` once a file is done.

const ARENA_CHUNK = 262144 - 16; // with the heap's 16-byte header this is exactly one size class

struct ArenaChunk {
    next: *ArenaChunk,
    cap: i64,
    used: i64,
}

var arena_first: *ArenaChunk;
var arena_cur: *ArenaChunk;

fn arena_new_chunk(cap: i64) *ArenaChunk {
    let c: *ArenaChunk = alloc(sizeof(ArenaChunk) + cap);
    c.next = null;
    c.cap = cap;
    c.used = 0;
    return c;
}

// Allocate `size` zeroed bytes, aligned to 8. The memory lives until `arena_reset`.
fn arena_alloc(size: i64) *void {
    let n = (size + 7) & -8;
    if arena_cur == null {
        arena_first = arena_new_chunk(ARENA_CHUNK - sizeof(ArenaChunk));
        arena_cur = arena_first;
    }
    while arena_cur.cap - arena_cur.used < n {
        if arena_cur.next == null {
            var cap = ARENA_CHUNK - sizeof(ArenaChunk);
            if n > cap { cap = n; }
            arena_cur.next = arena_new_chunk(cap);
        }
        arena_cur = arena_cur.next;
        arena_cur.used = 0;
    }
    let p = (arena_cur as *u8) + sizeof(ArenaChunk) + arena_cur.used;
    arena_cur.used += n;
    mem_fill(p, 0, n);
    return p;
}

// Forget everything allocated so far; the chunks are kept and reused.
fn arena_reset() {
    arena_cur = arena_first;
    if arena_cur != null { arena_cur.used = 0; }
}

// ---------------------------------------------------------------- byte buffer

// A growable byte buffer on the heap. A zeroed ByteBuf is a valid empty buffer.
struct ByteBuf {
    data: *u8,
    len: i64,
    cap: i64,
}

fn ByteBuf.reserve(self: *ByteBuf, extra: i64) {
    if self.len + extra <= self.cap { return; }
    var cap = self.cap * 2;
    if cap < 256 { cap = 256; }
    while cap < self.len + extra { cap *= 2; }
    self.data = realloc(self.data, cap);
    self.cap = cap;
}

fn ByteBuf.put(self: *ByteBuf, c: u8) {
    if self.len == self.cap { self.reserve(1); }
    self.data[self.len] = c;
    self.len += 1;
}

fn ByteBuf.write(self: *ByteBuf, p: *u8, n: i64) {
    if n <= 0 { return; }
    self.reserve(n);
    mem_copy(self.data + self.len, p, n);
    self.len += n;
}

fn ByteBuf.puts(self: *ByteBuf, s: *u8) { self.write(s, strlen(s)); }

fn ByteBuf.spaces(self: *ByteBuf, n: i64) {
    if n <= 0 { return; }
    self.reserve(n);
    mem_fill(self.data + self.len, ' ', n);
    self.len += n;
}

fn ByteBuf.put_int(self: *ByteBuf, x: i64) {
    var tmp: [24]u8 = undefined;
    var i = 24;
    var v = x as u64;
    if x < 0 {
        self.put('-');
        v = 0 - v;
    }
    loop {
        let q = v / 10;
        i -= 1;
        tmp[i] = (v - q * 10) as u8 + '0';
        v = q;
        if v == 0 { break; }
    }
    self.write(&tmp[i], 24 - i);
}

// Empty the buffer but keep its memory.
fn ByteBuf.clear(self: *ByteBuf) { self.len = 0; }

// NUL-terminate (the terminator is not counted in `len`) and return the bytes.
fn ByteBuf.cstr(self: *ByteBuf) *u8 {
    self.reserve(1);
    self.data[self.len] = 0;
    return self.data;
}

fn ByteBuf.release(self: *ByteBuf) {
    free(self.data);
    self.data = null;
    self.len = 0;
    self.cap = 0;
}

// ---------------------------------------------------------------- diagnostics

// Write `n` bytes to stderr, after flushing buffered stdout so the order is kept.
fn diag_write(p: *u8, n: i64) {
    flush();
    var done = 0;
    while done < n {
        let w = sys_write(STDERR, p + done, n - done);
        if w <= 0 { return; }
        done += w;
    }
}

// Report an error the way the Magnesium compiler does:
//
//     file:line:col: error: message
//         3 | the source line
//           |       ^
//
// `src` is the NUL-terminated text of the file; pass null to leave the excerpt out.
fn diag_error_at(file: *u8, src: *u8, line: i64, col: i64, msg: *u8) {
    var b: ByteBuf;
    b.puts(file);
    b.put(':');
    b.put_int(line);
    b.put(':');
    b.put_int(col);
    b.puts(": error: ");
    b.puts(msg);
    b.put('\n');
    if src != null {
        var p = 0;
        var cur = 1;
        while cur < line && src[p] != 0 {
            if src[p] == '\n' { cur += 1; }
            p += 1;
        }
        var end = p;
        while src[end] != 0 && src[end] != '\n' { end += 1; }
        var digits = 1;
        var t = line;
        while t >= 10 {
            t /= 10;
            digits += 1;
        }
        b.spaces(5 - digits);
        b.put_int(line);
        b.puts(" | ");
        b.write(src + p, end - p);
        b.puts("\n      | ");
        var i = 1;
        while i < col && p + i - 1 < end {
            if src[p + i - 1] == '\t' { b.put('\t'); } else { b.put(' '); }
            i += 1;
        }
        b.puts("^\n");
    }
    diag_write(b.data, b.len);
    b.release();
}

// Report an error that has no source position: `tool: error: message`.
fn diag_error(tool: *u8, msg: *u8, detail: *u8) {
    var b: ByteBuf;
    b.puts(tool);
    b.puts(": error: ");
    b.puts(msg);
    if detail != null { b.puts(detail); }
    b.put('\n');
    diag_write(b.data, b.len);
    b.release();
}
