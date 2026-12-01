// mglsp/json - a small JSON reader and writer.
//
// The reader turns one message into a tree of Json nodes allocated from the
// arena (mgfmt/support), which mglsp resets after every message. It accepts
// RFC 8259 JSON; anything else gives null. Strings are decoded (escapes,
// `\u` surrogate pairs) to NUL-terminated UTF-8. Every node also remembers
// the stretch of the input it came from, so a request id can be echoed back
// exactly as it was sent.
//
// The writer appends to a ByteBuf and inserts the commas itself. Strings it
// writes are made valid UTF-8: a byte that does not belong to a well-formed
// sequence becomes U+FFFD, so source files in other encodings cannot break
// the protocol.
//
// Names: JK (node kinds), Json, json_*, JsonW.
import "../mgfmt/support";

enum JK { Null, Bool, Num, Str, Arr, Obj }

struct Json {
    kind: i32,
    bval: bool,
    is_int: bool, // a Num without fraction or exponent that fits in an i64
    ival: i64, // Num: the value (truncated when it is not an integer)
    str: *u8, // Str: the decoded bytes, NUL-terminated
    slen: i64,
    raw: *u8, // where the value was written in the input
    rawlen: i64,
    kids: **Json, // Arr and Obj: elements or member values
    keys: **u8, // Obj: member names, NUL-terminated
    n: i64,
    cap: i64,
}

const JSON_MAX_DEPTH = 256;

struct JsonReader {
    p: *u8,
    len: i64,
    pos: i64,
    depth: i64,
    bad: bool,
}

fn json_new(kind: i32) *Json {
    let j: *Json = arena_alloc(sizeof(Json));
    j.kind = kind;
    return j;
}

fn Json.push(self: *Json, key: *u8, v: *Json) {
    if self.n == self.cap {
        var cap = self.cap * 2;
        if cap == 0 { cap = 8; }
        let kids: **Json = arena_alloc(cap * sizeof(*Json));
        let keys: **u8 = arena_alloc(cap * sizeof(*u8));
        if self.n > 0 {
            mem_copy(kids as *u8, self.kids as *u8, self.n * sizeof(*Json));
            mem_copy(keys as *u8, self.keys as *u8, self.n * sizeof(*u8));
        }
        self.kids = kids;
        self.keys = keys;
        self.cap = cap;
    }
    self.kids[self.n] = v;
    self.keys[self.n] = key;
    self.n += 1;
}

fn JsonReader.ws(self: *JsonReader) {
    while self.pos < self.len {
        let c = self.p[self.pos];
        if c != ' ' && c != '\t' && c != '\n' && c != '\r' { return; }
        self.pos += 1;
    }
}

fn JsonReader.peek(self: *JsonReader) u8 {
    if self.pos >= self.len { return 0; }
    return self.p[self.pos];
}

fn JsonReader.lit(self: *JsonReader, word: *u8) bool {
    let n = strlen(word);
    if self.pos + n > self.len || !mem_eq(self.p + self.pos, word, n) {
        self.bad = true;
        return false;
    }
    self.pos += n;
    return true;
}

fn json_hex4(p: *u8) i64 {
    var v = 0;
    for i in 0..4 {
        let c = p[i];
        var d = -1;
        if c >= '0' && c <= '9' { d = (c - '0') as i64; }
        else if c >= 'a' && c <= 'f' { d = (c - 'a') as i64 + 10; }
        else if c >= 'A' && c <= 'F' { d = (c - 'A') as i64 + 10; }
        if d < 0 { return -1; }
        v = v * 16 + d;
    }
    return v;
}

// Append code point `cp` as UTF-8.
fn json_put_utf8(b: *ByteBuf, cp: i64) {
    if cp < 0x80 {
        b.put(cp as u8);
    } else if cp < 0x800 {
        b.put((0xc0 | (cp >> 6)) as u8);
        b.put((0x80 | (cp & 0x3f)) as u8);
    } else if cp < 0x10000 {
        b.put((0xe0 | (cp >> 12)) as u8);
        b.put((0x80 | ((cp >> 6) & 0x3f)) as u8);
        b.put((0x80 | (cp & 0x3f)) as u8);
    } else {
        b.put((0xf0 | (cp >> 18)) as u8);
        b.put((0x80 | ((cp >> 12) & 0x3f)) as u8);
        b.put((0x80 | ((cp >> 6) & 0x3f)) as u8);
        b.put((0x80 | (cp & 0x3f)) as u8);
    }
}

var json_tmp: ByteBuf;

// A string starting at the opening quote. The decoded bytes are copied into the arena.
fn JsonReader.string(self: *JsonReader, out_len: *i64) *u8 {
    self.pos += 1;
    json_tmp.clear();
    loop {
        if self.pos >= self.len {
            self.bad = true;
            return null;
        }
        let c = self.p[self.pos];
        self.pos += 1;
        if c == '"' { break; }
        if c < 0x20 {
            self.bad = true;
            return null;
        }
        if c != '\\' {
            json_tmp.put(c);
            continue;
        }
        if self.pos >= self.len {
            self.bad = true;
            return null;
        }
        let e = self.p[self.pos];
        self.pos += 1;
        match e {
            '"' => { json_tmp.put('"'); }
            '\\' => { json_tmp.put('\\'); }
            '/' => { json_tmp.put('/'); }
            'b' => { json_tmp.put(8); }
            'f' => { json_tmp.put(12); }
            'n' => { json_tmp.put('\n'); }
            'r' => { json_tmp.put('\r'); }
            't' => { json_tmp.put('\t'); }
            'u' => {
                if self.pos + 4 > self.len {
                    self.bad = true;
                    return null;
                }
                var cp = json_hex4(self.p + self.pos);
                if cp < 0 {
                    self.bad = true;
                    return null;
                }
                self.pos += 4;
                if cp >= 0xd800 && cp < 0xdc00 {
                    // a high surrogate: a low one must follow to make a pair
                    var lo = -1;
                    if self.pos + 6 <= self.len && self.p[self.pos] == '\\' && self.p[self.pos + 1] == 'u' {
                        lo = json_hex4(self.p + self.pos + 2);
                    }
                    if lo >= 0xdc00 && lo < 0xe000 {
                        self.pos += 6;
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                    } else {
                        cp = 0xfffd;
                    }
                } else if cp >= 0xdc00 && cp < 0xe000 {
                    cp = 0xfffd;
                }
                json_put_utf8(&json_tmp, cp);
            }
            else => {
                self.bad = true;
                return null;
            }
        }
    }
    let s: *u8 = arena_alloc(json_tmp.len + 1);
    if json_tmp.len > 0 { mem_copy(s, json_tmp.data, json_tmp.len); }
    *out_len = json_tmp.len;
    return s;
}

fn json_is_digit(c: u8) bool { return c >= '0' && c <= '9'; }

fn JsonReader.number(self: *JsonReader, j: *Json) {
    let start = self.pos;
    var neg = false;
    if self.peek() == '-' {
        neg = true;
        self.pos += 1;
    }
    if !json_is_digit(self.peek()) {
        self.bad = true;
        return;
    }
    var v: u64 = 0;
    var big = false;
    if self.peek() == '0' {
        self.pos += 1;
    } else {
        while json_is_digit(self.peek()) {
            let d = (self.peek() - '0') as u64;
            if v > (0x7fff_ffff_ffff_ffff - d) / 10 { big = true; } else { v = v * 10 + d; }
            self.pos += 1;
        }
    }
    var frac = false;
    if self.peek() == '.' {
        frac = true;
        self.pos += 1;
        if !json_is_digit(self.peek()) {
            self.bad = true;
            return;
        }
        while json_is_digit(self.peek()) { self.pos += 1; }
    }
    if self.peek() == 'e' || self.peek() == 'E' {
        frac = true;
        self.pos += 1;
        if self.peek() == '+' || self.peek() == '-' { self.pos += 1; }
        if !json_is_digit(self.peek()) {
            self.bad = true;
            return;
        }
        while json_is_digit(self.peek()) { self.pos += 1; }
    }
    j.is_int = !frac && !big;
    j.ival = v as i64;
    if neg { j.ival = -j.ival; }
    if start == self.pos { self.bad = true; }
}

fn JsonReader.value(self: *JsonReader) *Json {
    self.ws();
    if self.bad || self.pos >= self.len {
        self.bad = true;
        return null;
    }
    self.depth += 1;
    if self.depth > JSON_MAX_DEPTH {
        self.bad = true;
        return null;
    }
    let start = self.pos;
    let c = self.p[self.pos];
    var j: *Json = null;
    if c == '{' {
        j = json_new(JK.Obj);
        self.pos += 1;
        self.ws();
        if self.peek() == '}' {
            self.pos += 1;
        } else {
            loop {
                self.ws();
                if self.peek() != '"' {
                    self.bad = true;
                    break;
                }
                var klen = 0;
                let key = self.string(&klen);
                if self.bad { break; }
                self.ws();
                if self.peek() != ':' {
                    self.bad = true;
                    break;
                }
                self.pos += 1;
                let v = self.value();
                if self.bad { break; }
                j.push(key, v);
                self.ws();
                if self.peek() == ',' {
                    self.pos += 1;
                    continue;
                }
                if self.peek() == '}' {
                    self.pos += 1;
                    break;
                }
                self.bad = true;
                break;
            }
        }
    } else if c == '[' {
        j = json_new(JK.Arr);
        self.pos += 1;
        self.ws();
        if self.peek() == ']' {
            self.pos += 1;
        } else {
            loop {
                let v = self.value();
                if self.bad { break; }
                j.push(null, v);
                self.ws();
                if self.peek() == ',' {
                    self.pos += 1;
                    continue;
                }
                if self.peek() == ']' {
                    self.pos += 1;
                    break;
                }
                self.bad = true;
                break;
            }
        }
    } else if c == '"' {
        j = json_new(JK.Str);
        j.str = self.string(&j.slen);
    } else if c == 't' {
        j = json_new(JK.Bool);
        j.bval = true;
        self.lit("true");
    } else if c == 'f' {
        j = json_new(JK.Bool);
        self.lit("false");
    } else if c == 'n' {
        j = json_new(JK.Null);
        self.lit("null");
    } else {
        j = json_new(JK.Num);
        self.number(j);
    }
    self.depth -= 1;
    if self.bad { return null; }
    j.raw = self.p + start;
    j.rawlen = self.pos - start;
    return j;
}

// Parse the `len` bytes at `p` as one JSON value; null if they are not valid JSON.
fn json_parse(p: *u8, len: i64) *Json {
    var r = JsonReader { p: p, len: len };
    let v = r.value();
    r.ws();
    if r.bad || r.pos != len { return null; }
    return v;
}

// ---------------------------------------------------------------- access

// Member `key` of object `j`, or null (also when `j` is null or not an object).
fn json_get(j: *Json, key: *u8) *Json {
    if j == null || j.kind != JK.Obj { return null; }
    for i in 0..j.n {
        if str_eq(j.keys[i], key) { return j.kids[i]; }
    }
    return null;
}

// Follow a chain of members: json_at(j, "a", "b") is j.a.b.
fn json_at(j: *Json, a: *u8, b: *u8) *Json { return json_get(json_get(j, a), b); }

fn json_str(j: *Json) *u8 {
    if j == null || j.kind != JK.Str { return null; }
    return j.str;
}

fn json_int(j: *Json, default: i64) i64 {
    if j == null || j.kind != JK.Num { return default; }
    return j.ival;
}

fn json_bool(j: *Json, default: bool) bool {
    if j == null || j.kind != JK.Bool { return default; }
    return j.bval;
}

fn json_len(j: *Json) i64 {
    if j == null || j.kind != JK.Arr { return 0; }
    return j.n;
}

fn json_item(j: *Json, i: i64) *Json {
    if j == null || j.kind != JK.Arr || i < 0 || i >= j.n { return null; }
    return j.kids[i];
}

// ---------------------------------------------------------------- writer

const JSONW_MAX_DEPTH = 64;

struct JsonW {
    out: ByteBuf,
    depth: i64,
    first: [64]bool,
    after_key: bool,
}

fn JsonW.reset(self: *JsonW) {
    self.out.clear();
    self.depth = 0;
    self.after_key = false;
}

// Before a value or a key: the comma, if one is due.
fn JsonW.sep(self: *JsonW) {
    if self.after_key {
        self.after_key = false;
        return;
    }
    if self.depth > 0 {
        if !self.first[self.depth] { self.out.put(','); }
        self.first[self.depth] = false;
    }
}

fn JsonW.open(self: *JsonW, c: u8) {
    self.sep();
    self.out.put(c);
    if self.depth < JSONW_MAX_DEPTH - 1 { self.depth += 1; }
    self.first[self.depth] = true;
}

fn JsonW.close(self: *JsonW, c: u8) {
    self.out.put(c);
    if self.depth > 0 { self.depth -= 1; }
}

fn JsonW.obj(self: *JsonW) { self.open('{'); }
fn JsonW.end(self: *JsonW) { self.close('}'); }
fn JsonW.arr(self: *JsonW) { self.open('['); }
fn JsonW.end_arr(self: *JsonW) { self.close(']'); }

// The length of the well-formed UTF-8 sequence at p[0..n], or 0 if it is not one.
fn json_utf8_len(p: *u8, n: i64) i64 {
    let c = p[0];
    if c < 0x80 { return 1; }
    var need = 0;
    var min = 0;
    if c >= 0xc2 && c <= 0xdf { need = 1; min = 0x80; }
    else if c >= 0xe0 && c <= 0xef { need = 2; min = 0x800; }
    else if c >= 0xf0 && c <= 0xf4 { need = 3; min = 0x10000; }
    else { return 0; }
    if need >= n { return 0; }
    var cp = (c as i64) & (0x3f >> need);
    for i in 1..need + 1 {
        let d = p[i];
        if d & 0xc0 != 0x80 { return 0; }
        cp = (cp << 6) | ((d & 0x3f) as i64);
    }
    if cp < min || cp > 0x10ffff || (cp >= 0xd800 && cp < 0xe000) { return 0; }
    return need + 1;
}

// Append the `n` bytes at `p` as the contents of a JSON string (no quotes).
fn json_escape(b: *ByteBuf, p: *u8, n: i64) {
    var i = 0;
    while i < n {
        let c = p[i];
        if c >= 0x80 {
            let k = json_utf8_len(p + i, n - i);
            if k == 0 {
                b.puts("\xef\xbf\xbd"); // U+FFFD
                i += 1;
            } else {
                b.write(p + i, k);
                i += k;
            }
            continue;
        }
        i += 1;
        if c == '"' {
            b.puts("\\\"");
        } else if c == '\\' {
            b.puts("\\\\");
        } else if c == '\n' {
            b.puts("\\n");
        } else if c == '\r' {
            b.puts("\\r");
        } else if c == '\t' {
            b.puts("\\t");
        } else if c < 0x20 || c == 0x7f {
            b.puts("\\u00");
            b.put("0123456789abcdef"[c >> 4]);
            b.put("0123456789abcdef"[c & 15]);
        } else {
            b.put(c);
        }
    }
}

fn JsonW.key(self: *JsonW, k: *u8) {
    self.sep();
    self.out.put('"');
    json_escape(&self.out, k, strlen(k));
    self.out.puts("\":");
    self.after_key = true;
}

fn JsonW.str_n(self: *JsonW, p: *u8, n: i64) {
    self.sep();
    self.out.put('"');
    json_escape(&self.out, p, n);
    self.out.put('"');
}

fn JsonW.str(self: *JsonW, s: *u8) {
    if s == null {
        self.nul();
        return;
    }
    self.str_n(s, strlen(s));
}

fn JsonW.int(self: *JsonW, v: i64) {
    self.sep();
    self.out.put_int(v);
}

fn JsonW.bool(self: *JsonW, v: bool) {
    self.sep();
    if v { self.out.puts("true"); } else { self.out.puts("false"); }
}

fn JsonW.nul(self: *JsonW) {
    self.sep();
    self.out.puts("null");
}

// A value copied verbatim (a request id as it was received).
fn JsonW.raw(self: *JsonW, p: *u8, n: i64) {
    self.sep();
    self.out.write(p, n);
}

// Shorthands for members.
fn JsonW.kstr(self: *JsonW, k: *u8, v: *u8) {
    self.key(k);
    self.str(v);
}

fn JsonW.kint(self: *JsonW, k: *u8, v: i64) {
    self.key(k);
    self.int(v);
}

fn JsonW.kbool(self: *JsonW, k: *u8, v: bool) {
    self.key(k);
    self.bool(v);
}
