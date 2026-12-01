// std/str - C-string helpers and StrBuf, a growable string builder.
//
// Strings are NUL-terminated `*u8`. Functions that write into a caller's buffer
// take its capacity and never write past it. std/core already provides
// strlen, str_eq, mem_eq and parse_int.
//
// Names: str_* (strings), char_* (single bytes), StrView, StrSplit, StrBuf.

// Buffer sizes that always suffice for the str_fmt_* functions (NUL included).
const STR_INT_CAP = 24;        // str_fmt_i64, str_fmt_u64, str_fmt_hex
const STR_FIXED_MAX_DIGITS = 40;
const STR_FIXED_CAP = 352;     // str_fmt_fixed, str_fmt_float: any f64, up to 40 decimals

// ---------------------------------------------------------------- characters (ASCII)

// True for '0'..'9'.
fn char_is_digit(c: u8) bool { return c >= '0' && c <= '9'; }
// True for 'a'..'z' and 'A'..'Z'.
fn char_is_alpha(c: u8) bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
// True for letters and digits.
fn char_is_alnum(c: u8) bool { return char_is_alpha(c) || char_is_digit(c); }
// True for space, \t, \n, \v, \f and \r.
fn char_is_space(c: u8) bool { return c == ' ' || (c >= 9 && c <= 13); }
// True for 'A'..'Z'.
fn char_is_upper(c: u8) bool { return c >= 'A' && c <= 'Z'; }
// True for 'a'..'z'.
fn char_is_lower(c: u8) bool { return c >= 'a' && c <= 'z'; }
// The upper-case form of an ASCII letter; other bytes unchanged.
fn char_upper(c: u8) u8 { if c >= 'a' && c <= 'z' { return c - 32; } return c; }
// The lower-case form of an ASCII letter; other bytes unchanged.
fn char_lower(c: u8) u8 { if c >= 'A' && c <= 'Z' { return c + 32; } return c; }

// Value of a hex digit (0-9, a-f, A-F), or -1 for any other byte.
fn char_hex_value(c: u8) i64 {
    if c >= '0' && c <= '9' { return (c - '0') as i64; }
    if c >= 'a' && c <= 'f' { return (c - 'a') as i64 + 10; }
    if c >= 'A' && c <= 'F' { return (c - 'A') as i64 + 10; }
    return -1;
}

// ---------------------------------------------------------------- copying

// Copy `src` into `dst` (capacity `cap` bytes), truncating so the result is always
// NUL-terminated. Returns strlen(src); a result >= cap means it was truncated.
fn str_copy(dst: *u8, cap: i64, src: *u8) i64 {
    let n = strlen(src);
    if cap <= 0 { return n; }
    var k = n;
    if k > cap - 1 { k = cap - 1; }
    mem_copy(dst, src, k);
    dst[k] = 0;
    return n;
}

// Append `src` to the string already in `dst` (capacity `cap`), truncating as needed.
// Returns the length the full result would have; >= cap means it was truncated.
fn str_concat(dst: *u8, cap: i64, src: *u8) i64 {
    var d = 0;
    while d < cap && dst[d] != 0 { d += 1; }
    if d == cap { return cap + strlen(src); } // no terminator inside the buffer: leave it alone
    return d + str_copy(dst + d, cap - d, src);
}

// A freshly allocated copy of `s`. The caller frees it.
fn str_dup(s: *u8) *u8 { return str_dup_n(s, strlen(s)); }

// A freshly allocated, NUL-terminated copy of the `n` bytes at `p`. The caller frees it.
fn str_dup_n(p: *u8, n: i64) *u8 {
    let r: *u8 = alloc(n + 1);
    mem_copy(r, p, n);
    r[n] = 0;
    return r;
}

// ---------------------------------------------------------------- comparing

// Compare byte by byte (unsigned): -1 if a sorts first, 0 if equal, 1 if b sorts first.
fn str_cmp(a: *u8, b: *u8) i64 {
    var i = 0;
    loop {
        let x = a[i];
        let y = b[i];
        if x != y {
            if x < y { return -1; }
            return 1;
        }
        if x == 0 { return 0; }
        i += 1;
    }
}

// Like str_cmp, but looks at no more than `n` bytes.
fn str_cmp_n(a: *u8, b: *u8, n: i64) i64 {
    for i in 0..n {
        let x = a[i];
        let y = b[i];
        if x != y {
            if x < y { return -1; }
            return 1;
        }
        if x == 0 { return 0; }
    }
    return 0;
}

// Equal when ASCII letters are compared without regard to case.
fn str_eq_nocase(a: *u8, b: *u8) bool {
    var i = 0;
    loop {
        if char_lower(a[i]) != char_lower(b[i]) { return false; }
        if a[i] == 0 { return true; }
        i += 1;
    }
}

// True if `s` begins with `prefix`.
fn str_starts_with(s: *u8, prefix: *u8) bool {
    var i = 0;
    while prefix[i] != 0 {
        if s[i] != prefix[i] { return false; }
        i += 1;
    }
    return true;
}

// True if `s` ends with `suffix`.
fn str_ends_with(s: *u8, suffix: *u8) bool {
    let n = strlen(s);
    let m = strlen(suffix);
    if m > n { return false; }
    return mem_eq(s + (n - m), suffix, m);
}

// ---------------------------------------------------------------- searching

// Index of the first `c` in `s`, or -1.
fn str_find_char(s: *u8, c: u8) i64 {
    var i = 0;
    while s[i] != 0 {
        if s[i] == c { return i; }
        i += 1;
    }
    return -1;
}

// Index of the last `c` in `s`, or -1.
fn str_rfind_char(s: *u8, c: u8) i64 {
    var i = 0;
    var last = -1;
    while s[i] != 0 {
        if s[i] == c { last = i; }
        i += 1;
    }
    return last;
}

// Index of the first occurrence of `needle` in `s`, or -1. An empty needle is found at 0.
fn str_find(s: *u8, needle: *u8) i64 {
    let first = needle[0];
    if first == 0 { return 0; }
    var i = 0;
    while s[i] != 0 {
        if s[i] == first {
            var j = 1;
            while needle[j] != 0 && s[i + j] == needle[j] { j += 1; }
            if needle[j] == 0 { return i; }
        }
        i += 1;
    }
    return -1;
}

// Number of times byte `c` occurs in `s`.
fn str_count_char(s: *u8, c: u8) i64 {
    var n = 0;
    var i = 0;
    while s[i] != 0 {
        if s[i] == c { n += 1; }
        i += 1;
    }
    return n;
}

// ---------------------------------------------------------------- changing in place

// Turn every ASCII letter in `s` to upper case, in place. Returns `s`.
fn str_upper(s: *u8) *u8 {
    var i = 0;
    while s[i] != 0 {
        s[i] = char_upper(s[i]);
        i += 1;
    }
    return s;
}

// Turn every ASCII letter in `s` to lower case, in place. Returns `s`.
fn str_lower(s: *u8) *u8 {
    var i = 0;
    while s[i] != 0 {
        s[i] = char_lower(s[i]);
        i += 1;
    }
    return s;
}

// Pointer to the first non-whitespace byte of `s` (does not modify `s`).
fn str_trim_start(s: *u8) *u8 {
    var p = s;
    while char_is_space(p[0]) { p += 1; }
    return p;
}

// Cut trailing whitespace off `s` by writing a NUL over it. Returns `s`.
fn str_trim_end(s: *u8) *u8 {
    var n = strlen(s);
    while n > 0 && char_is_space(s[n - 1]) { n -= 1; }
    s[n] = 0;
    return s;
}

// Trim both ends: cuts trailing whitespace in place and returns a pointer past the leading whitespace.
fn str_trim(s: *u8) *u8 { return str_trim_end(str_trim_start(s)); }

// ---------------------------------------------------------------- views and splitting

// A piece of a string that is not NUL-terminated: `len` bytes at `ptr`.
struct StrView { ptr: *u8, len: i64 }

// A view of the whole of `s`.
fn StrView.of(s: *u8) StrView { return StrView { ptr: s, len: strlen(s) }; }

// True if the view holds exactly the bytes of the C string `s`.
fn StrView.eq(self: *StrView, s: *u8) bool {
    for i in 0..self.len {
        if s[i] != self.ptr[i] { return false; }
    }
    return s[self.len] == 0;
}

// A freshly allocated NUL-terminated copy of the view. The caller frees it.
fn StrView.dup(self: *StrView) *u8 { return str_dup_n(self.ptr, self.len); }

// Copy the view into `buf` (capacity `cap`) as a C string, truncating if needed. Returns the view length.
fn StrView.copy_to(self: *StrView, buf: *u8, cap: i64) i64 {
    if cap <= 0 { return self.len; }
    var k = self.len;
    if k > cap - 1 { k = cap - 1; }
    mem_copy(buf, self.ptr, k);
    buf[k] = 0;
    return self.len;
}

// Splits a string into views without allocating or modifying it.
struct StrSplit { s: *u8, pos: i64, sep: u8, by_space: bool, done: bool }

// Split on every `sep`: "a,,b" gives "a", "", "b" and "" gives one empty piece.
fn StrSplit.new(s: *u8, sep: u8) StrSplit { return StrSplit { s: s, sep: sep }; }

// Split into runs of non-whitespace, skipping empty pieces: " a  b " gives "a", "b".
fn StrSplit.words(s: *u8) StrSplit { return StrSplit { s: s, by_space: true }; }

// Store the next piece in `out` and return true, or return false when there are no more.
fn StrSplit.next(self: *StrSplit, out: *StrView) bool {
    if self.done { return false; }
    let s = self.s;
    var i = self.pos;
    if self.by_space {
        while char_is_space(s[i]) { i += 1; }
        if s[i] == 0 {
            self.pos = i;
            self.done = true;
            return false;
        }
        let start = i;
        while s[i] != 0 && !char_is_space(s[i]) { i += 1; }
        out.ptr = s + start;
        out.len = i - start;
        self.pos = i;
        return true;
    }
    let start = i;
    while s[i] != 0 && s[i] != self.sep { i += 1; }
    out.ptr = s + start;
    out.len = i - start;
    if s[i] == 0 { self.done = true; } else { i += 1; }
    self.pos = i;
    return true;
}

// ---------------------------------------------------------------- parsing numbers
//
// Each parser reads from the start of `s` (no leading whitespace), stores the value
// through `out`, and returns how many bytes it consumed: 0 if there is no number
// there (out unchanged), -1 if the number does not fit (out unchanged).
// Check `n == strlen(s)` to require that the whole string is a number.

// Parse a decimal u64 (digits only, no sign).
fn str_parse_u64(s: *u8, out: *u64) i64 {
    var v: u64 = 0;
    var i = 0;
    var over = false;
    while char_is_digit(s[i]) {
        let d = (s[i] - '0') as u64;
        if v > 1844674407370955161 || (v == 1844674407370955161 && d > 5) { over = true; }
        v = v * 10 + d;
        i += 1;
    }
    if i == 0 { return 0; }
    if over { return -1; }
    *out = v;
    return i;
}

// Parse a decimal i64 with an optional + or - sign; accepts -9223372036854775808.
fn str_parse_i64(s: *u8, out: *i64) i64 {
    var i = 0;
    var neg = false;
    if s[0] == '-' { neg = true; i = 1; } else if s[0] == '+' { i = 1; }
    var mag: u64 = 0;
    let n = str_parse_u64(s + i, &mag);
    if n <= 0 { return n; }
    if neg {
        if mag > 9223372036854775808 { return -1; }
        *out = (0 - mag) as i64;
    } else {
        if mag > 9223372036854775807 { return -1; }
        *out = mag as i64;
    }
    return i + n;
}

// Parse hexadecimal digits, with an optional 0x or 0X prefix, as a u64.
fn str_parse_hex(s: *u8, out: *u64) i64 {
    var i = 0;
    if s[0] == '0' && (s[1] == 'x' || s[1] == 'X') && char_hex_value(s[2]) >= 0 { i = 2; }
    let start = i;
    var v: u64 = 0;
    var over = false;
    loop {
        let d = char_hex_value(s[i]);
        if d < 0 { break; }
        if v >> 60 != 0 { over = true; }
        v = (v << 4) | d as u64;
        i += 1;
    }
    if i == start { return 0; }
    if over { return -1; }
    *out = v;
    return i;
}

// A double-double number hi + lo, used to parse floats with about 106 bits of precision.
struct StrDD { hi: f64, lo: f64 }

// The bit pattern of a double.
fn str_f64_bits(x: f64) u64 {
    var v = x;
    return *(&v as *u64);
}

// The double with bit pattern `b`.
fn str_f64_from_bits(b: u64) f64 {
    var v = b;
    return *(&v as *f64);
}

// 2^e for -1022 <= e <= 1023.
fn str_pow2(e: i64) f64 { return str_f64_from_bits(((e + 1023) as u64) << 52); }

// a + b as a double-double, assuming |a| >= |b| (internal).
fn str_dd_quick(a: f64, b: f64) StrDD {
    let s = a + b;
    return StrDD { hi: s, lo: b - (s - a) };
}

// a + b exactly, as a double-double (internal).
fn str_dd_two_sum(a: f64, b: f64) StrDD {
    let s = a + b;
    let bb = s - a;
    return StrDD { hi: s, lo: (a - (s - bb)) + (b - bb) };
}

// a * b exactly, as a double-double (internal).
fn str_dd_two_prod(a: f64, b: f64) StrDD {
    let p = a * b;
    let ca = 134217729.0 * a;
    let ah = ca - (ca - a);
    let al = a - ah;
    let cb = 134217729.0 * b;
    let bh = cb - (cb - b);
    let bl = b - bh;
    return StrDD { hi: p, lo: ((ah * bh - p) + ah * bl + al * bh) + al * bl };
}

// Double-double product (internal).
fn str_dd_mul(x: StrDD, y: StrDD) StrDD {
    let p = str_dd_two_prod(x.hi, y.hi);
    return str_dd_quick(p.hi, p.lo + (x.hi * y.lo + x.lo * y.hi));
}

// Double-double difference (internal).
fn str_dd_sub(x: StrDD, y: StrDD) StrDD {
    let s = str_dd_two_sum(x.hi, -y.hi);
    return str_dd_quick(s.hi, s.lo + (x.lo - y.lo));
}

// Double-double quotient (internal).
fn str_dd_div(x: StrDD, y: StrDD) StrDD {
    let q1 = x.hi / y.hi;
    var r = str_dd_sub(x, str_dd_mul(y, StrDD { hi: q1 }));
    let q2 = r.hi / y.hi;
    r = str_dd_sub(r, str_dd_mul(y, StrDD { hi: q2 }));
    let q3 = r.hi / y.hi;
    let q = str_dd_quick(q1, q2);
    let t = str_dd_two_sum(q.hi, q3);
    return str_dd_quick(t.hi, t.lo + q.lo);
}

var str_pow10_tab: [23]f64 = [1.0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
                              1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22];

// An exact double-double holding the integer `m`.
fn str_dd_from_u64(m: u64) StrDD {
    return str_dd_two_sum((m >> 32) as f64 * 4294967296.0, (m & 0xffffffff) as f64);
}

// (hi * 10^nlo + lo + (0.5 if `half`)) * 10^e10, rounded to the nearest f64.
// hi and lo are below 10^19 and nlo is at most 19. Sets `*near` when the value is
// too close to halfway between two doubles for 106 bits to decide the rounding.
fn str_scale10(hi_m: u64, lo_m: u64, nlo: i64, half: bool, e10: i64, near: *bool) f64 {
    *near = false;
    if nlo == 0 && !half && hi_m < (1 << 53) && e10 >= -22 && e10 <= 22 {
        // exact operands, one rounding: correctly rounded
        if e10 >= 0 { return hi_m as f64 * str_pow10_tab[e10]; }
        return hi_m as f64 / str_pow10_tab[-e10];
    }
    // the digits as a double-double (exact up to about 32 digits)
    var mv = str_dd_from_u64(hi_m);
    if nlo > 0 {
        mv = str_dd_mul(mv, StrDD { hi: str_pow10_tab[nlo] });
        let l = str_dd_from_u64(lo_m);
        let t = str_dd_two_sum(mv.hi, l.hi);
        mv = str_dd_quick(t.hi, t.lo + (mv.lo + l.lo));
    }
    if half {
        let t = str_dd_two_sum(mv.lo, 0.5);
        mv = str_dd_quick(mv.hi, t.hi);
    }
    // 10^|e10| as a double-double times 2^scale, kept near 1 so nothing overflows
    var e = e10;
    if e < 0 { e = -e; }
    var p = StrDD { hi: str_pow10_tab[e % 22] };
    var scale = 0;
    for i in 0..e / 22 {
        p = str_dd_mul(p, StrDD { hi: 1e22 });
        let ex = ((str_f64_bits(p.hi) >> 52) & 0x7ff) as i64 - 1023;
        let k = str_pow2(-ex);
        p = StrDD { hi: p.hi * k, lo: p.lo * k };
        scale += ex;
    }
    var v: StrDD;
    if e10 >= 0 { v = str_dd_mul(mv, p); } else { v = str_dd_div(mv, p); scale = -scale; }
    let ex = ((str_f64_bits(v.hi) >> 52) & 0x7ff) as i64 - 1023;
    if ex + scale < -1022 {
        // subnormal result: round once, at the subnormal spacing 2^-1074
        var hi = v.hi;
        var lo = v.lo;
        var s = scale + 1074;   // v * 2^s is below 2^52
        while s > 600 { hi *= str_pow2(600); lo *= str_pow2(600); s -= 600; }
        while s < -600 { hi *= str_pow2(-600); lo *= str_pow2(-600); s += 600; }
        hi *= str_pow2(s);
        lo *= str_pow2(s);
        if hi < 0.0 || hi >= 4503599627370496.0 { return 0.0; }
        var n = hi as i64;
        let f = hi - n as f64;   // exact; a multiple of hi's spacing, as 0.5 is
        let off = (f - 0.5) + lo;
        if off < 0.0000000001 && off > -0.0000000001 { *near = true; }
        if f > 0.5 || (f == 0.5 && (lo > 0.0 || (lo == 0.0 && n & 1 == 1))) { n += 1; }
        return str_f64_from_bits(n as u64);
    }
    var r = v.hi + v.lo;
    let ulp = str_pow2(((str_f64_bits(r) >> 52) & 0x7ff) as i64 - 1075);
    var t = (v.hi - r) + v.lo;
    if t < 0.0 { t = -t; }
    let off = t - 0.5 * ulp;
    if off < ulp * 0.0000000001 && off > -ulp * 0.0000000001 { *near = true; }
    var s = scale;
    while s > 1000 { r *= str_pow2(1000); s -= 1000; }
    while s < -1000 { r *= str_pow2(-1000); s += 1000; }
    return r * str_pow2(s);
}

// ---------------------------------------------------------------- exact float rounding
//
// For the rare inputs that are within ~1e-10 ulp of halfway between two doubles,
// str_parse_f64 settles the rounding with exact big-integer arithmetic.

const STR_BIG_LIMBS = 256;     // 32-bit limbs: 8192 bits, enough for any decision below
const STR_EXACT_DIGITS = 800;  // halfway points between doubles have at most 767 digits

struct StrBig { n: i64, d: [STR_BIG_LIMBS]u64 }

// Set the big integer to `v` (internal).
fn StrBig.set(self: *StrBig, v: u64) {
    self.d[0] = v & 0xffffffff;
    self.d[1] = v >> 32;
    self.n = 2;
}

// self = self * m + a, for m and a below 2^32 (internal).
fn StrBig.mul_add(self: *StrBig, m: u64, a: u64) {
    var carry = a;
    for j in 0..self.n {
        let t = self.d[j] * m + carry;
        self.d[j] = t & 0xffffffff;
        carry = t >> 32;
    }
    if carry != 0 {
        self.d[self.n] = carry;
        self.n += 1;
    }
}

// self *= 5^k (internal).
fn StrBig.mul_pow5(self: *StrBig, k: i64) {
    var e = k;
    while e >= 13 { self.mul_add(1220703125, 0); e -= 13; }
    var m: u64 = 1;
    for i in 0..e { m *= 5; }
    self.mul_add(m, 0);
}

// self <<= bits (internal).
fn StrBig.shl(self: *StrBig, bits: i64) {
    let ls = bits / 32;
    let bs = (bits % 32) as u64;
    var j = self.n - 1;
    self.d[self.n + ls] = 0;
    while j >= 0 {
        let v = self.d[j] << bs;
        self.d[j + ls + 1] |= v >> 32;
        self.d[j + ls] = v & 0xffffffff;
        j -= 1;
    }
    for k in 0..ls { self.d[k] = 0; }
    self.n += ls + 1;
}

// -1, 0 or 1 as a < b, a == b, a > b (internal).
fn str_big_cmp(a: *StrBig, b: *StrBig) i64 {
    var na = a.n;
    var nb = b.n;
    while na > 0 && a.d[na - 1] == 0 { na -= 1; }
    while nb > 0 && b.d[nb - 1] == 0 { nb -= 1; }
    if na != nb {
        if na < nb { return -1; }
        return 1;
    }
    var j = na - 1;
    while j >= 0 {
        if a.d[j] != b.d[j] {
            if a.d[j] < b.d[j] { return -1; }
            return 1;
        }
        j -= 1;
    }
    return 0;
}

// Mantissa and exponent of a non-negative double: value = *m * 2^*e (inf counts as 2^1024).
fn str_f64_parts(bits: u64, m: *u64, e: *i64) {
    let f = (bits >> 52) as i64;
    let frac = bits & 0xfffffffffffff;
    if f == 0x7ff { *m = 1 << 53; *e = 971; }
    else if f == 0 { *m = frac; *e = -1074; }
    else { *m = frac | (1 << 52); *e = f - 1075; }
}

// Compare the decimal D * 10^E (plus a little more if `sticky`) with the point halfway
// between the doubles with bits `b` and `b + 1`.
fn str_cmp_mid(dec: *StrBig, e10: i64, sticky: bool, b: u64) i64 {
    var ma: u64 = 0;
    var ea = 0;
    var mb: u64 = 0;
    var eb = 0;
    str_f64_parts(b, &ma, &ea);
    str_f64_parts(b + 1, &mb, &eb);
    var e0 = ea;
    if eb < e0 { e0 = eb; }
    let sum = (ma << (ea - e0) as u64) + (mb << (eb - e0) as u64);
    let t = e0 - 1;                 // midpoint = sum * 2^t
    var lhs = *dec;
    var rhs: StrBig = undefined;
    rhs.set(sum);
    if e10 >= 0 { lhs.mul_pow5(e10); } else { rhs.mul_pow5(-e10); }
    if e10 > t { lhs.shl(e10 - t); } else if t > e10 { rhs.shl(t - e10); }
    let c = str_big_cmp(&lhs, &rhs);
    if c == 0 && sticky { return 1; }
    return c;
}

// Correct the candidate `r` (>= 0, at most one ulp off) for the digits at `p` (just
// after any sign) whose explicit exponent was `xexp`.
fn str_parse_exact(p: *u8, xexp: i64, r: f64) f64 {
    var dec: StrBig = undefined;
    dec.n = 1;
    dec.d[0] = 0;
    var nd = 0;
    var e10 = xexp;
    var sticky = false;
    var point = false;
    var i = 0;
    loop {
        if p[i] == '.' && !point { point = true; i += 1; continue; }
        if !char_is_digit(p[i]) { break; }
        let d = (p[i] - '0') as u64;
        if nd == 0 && d == 0 {
            if point { e10 -= 1; }
        } else if nd < STR_EXACT_DIGITS {
            dec.mul_add(10, d);
            nd += 1;
            if point { e10 -= 1; }
        } else {
            if d != 0 { sticky = true; }
            if !point { e10 += 1; }
        }
        i += 1;
    }
    let b = str_f64_bits(r);
    if b < 0x7ff0000000000000 {
        let c = str_cmp_mid(&dec, e10, sticky, b);
        if c > 0 { return str_f64_from_bits(b + 1); }
        if c == 0 {
            if b & 1 == 0 { return r; }
            return str_f64_from_bits(b + 1);
        }
    }
    if b > 0 {
        let c = str_cmp_mid(&dec, e10, sticky, b - 1);
        if c < 0 { return str_f64_from_bits(b - 1); }
        if c == 0 {
            if b & 1 == 0 { return r; }
            return str_f64_from_bits(b - 1);
        }
    }
    return r;
}

// True if `s` starts with the lower-case word `w`, ignoring case.
fn str_starts_nocase(s: *u8, w: *u8) bool {
    var i = 0;
    while w[i] != 0 {
        if char_lower(s[i]) != w[i] { return false; }
        i += 1;
    }
    return true;
}

// Parse a decimal float: [+-]digits[.digits][e[+-]digits], or inf, infinity, nan.
// Correctly rounded (to nearest, ties to even) for any number of digits: a fast
// double-double estimate, checked with exact big-integer arithmetic when the input
// is very close to halfway between two doubles. Too large gives inf; too small 0.
fn str_parse_f64(s: *u8, out: *f64) i64 {
    var i = 0;
    var neg = false;
    if s[0] == '-' { neg = true; i = 1; } else if s[0] == '+' { i = 1; }
    var sign = 1.0;
    if neg { sign = -1.0; }
    if str_starts_nocase(s + i, "inf") {
        i += 3;
        if str_starts_nocase(s + i, "inity") { i += 5; }
        *out = sign * str_f64_from_bits(0x7ff0000000000000);
        return i;
    }
    if str_starts_nocase(s + i, "nan") {
        *out = str_f64_from_bits(0x7ff8000000000000);
        return i + 3;
    }
    let digits_at = s + i;
    var xexp = 0;          // the explicit exponent
    var mhi: u64 = 0;      // the first 19 significant digits
    var mlo: u64 = 0;      // the next 19
    var nd = 0;            // significant digits kept
    var e10 = 0;
    var any = false;
    var dropped = false;   // a non-zero digit past the 38th
    var point = false;
    loop {
        if s[i] == '.' && !point && (any || char_is_digit(s[i + 1])) {
            point = true;
            i += 1;
            continue;
        }
        if !char_is_digit(s[i]) { break; }
        let d = (s[i] - '0') as u64;
        any = true;
        if nd == 0 && d == 0 {
            if point { e10 -= 1; }   // leading zero
        } else if nd < 38 {
            if nd < 19 { mhi = mhi * 10 + d; } else { mlo = mlo * 10 + d; }
            nd += 1;
            if point { e10 -= 1; }
        } else {
            if d != 0 { dropped = true; }
            if !point { e10 += 1; }
        }
        i += 1;
    }
    if !any { return 0; }
    if s[i] == 'e' || s[i] == 'E' {
        var j = i + 1;
        var eneg = false;
        if s[j] == '-' { eneg = true; j += 1; } else if s[j] == '+' { j += 1; }
        if char_is_digit(s[j]) {
            var ev = 0;
            while char_is_digit(s[j]) {
                if ev < 100000 { ev = ev * 10 + (s[j] - '0') as i64; }
                j += 1;
            }
            if eneg { xexp = -ev; } else { xexp = ev; }
            e10 += xexp;
            i = j;
        }
    }
    if nd == 0 {
        *out = sign * 0.0;
        return i;
    }
    if nd + e10 > 310 {
        *out = sign * str_f64_from_bits(0x7ff0000000000000);
    } else if nd + e10 < -326 {
        *out = sign * 0.0;
    } else {
        var nlo = nd - 19;
        if nlo < 0 { nlo = 0; }
        var near = false;
        var r = str_scale10(mhi, mlo, nlo, dropped, e10, &near);
        if near { r = str_parse_exact(digits_at, xexp, r); }
        *out = sign * r;
    }
    return i;
}

// ---------------------------------------------------------------- formatting numbers
//
// Each formatter writes a NUL-terminated string into `buf` and returns its length.
// STR_INT_CAP bytes are enough for the integer ones, STR_FIXED_CAP for the float ones.

// Write `v` in decimal.
fn str_fmt_u64(buf: *u8, v: u64) i64 {
    var tmp: [24]u8 = undefined;
    var i = 24;
    var x = v;
    loop {
        let q = x / 10;
        i -= 1;
        tmp[i] = (x - q * 10) as u8 + '0';
        x = q;
        if x == 0 { break; }
    }
    let n = 24 - i;
    mem_copy(buf, &tmp[i], n);
    buf[n] = 0;
    return n;
}

// Write `v` in decimal, with a leading - when negative.
fn str_fmt_i64(buf: *u8, v: i64) i64 {
    if v < 0 {
        buf[0] = '-';
        return 1 + str_fmt_u64(buf + 1, 0 - v as u64);
    }
    return str_fmt_u64(buf, v as u64);
}

// Write `v` in lower-case hex, no prefix, zero-padded to at least `min_digits` (at most 16).
fn str_fmt_hex(buf: *u8, v: u64, min_digits: i64) i64 {
    let digits = "0123456789abcdef";
    var n = 1;
    while n < 16 && (v >> (4 * n) as u64) != 0 { n += 1; }
    if n < min_digits { n = min_digits; }
    if n > 16 { n = 16; }
    for i in 0..n {
        buf[i] = digits[(v >> (4 * (n - 1 - i)) as u64) & 15];
    }
    buf[n] = 0;
    return n;
}

// Write `x` with exactly `digits` (0 to 40) digits after the point, like C's %.*f:
// the exact decimal value of the double, rounded half to even; never scientific
// notation. nan, inf and -inf are written as such; -0.0 keeps its sign.
fn str_fmt_fixed(buf: *u8, x: f64, digits_in: i64) i64 {
    var digits = digits_in;
    if digits < 0 { digits = 0; }
    if digits > STR_FIXED_MAX_DIGITS { digits = STR_FIXED_MAX_DIGITS; }
    let bits = str_f64_bits(x);
    var n = 0;
    let bexp = ((bits >> 52) & 0x7ff) as i64;
    let frac = bits & 0xfffffffffffff;
    if bexp == 0x7ff {
        if frac != 0 { return str_copy(buf, 4, "nan"); }
        if bits >> 63 != 0 { return str_copy(buf, 5, "-inf"); }
        return str_copy(buf, 4, "inf");
    }
    if bits >> 63 != 0 {
        buf[0] = '-';
        n = 1;
    }
    var m = frac;
    var e = -1074;
    if bexp != 0 {
        m = frac | (1 << 52);
        e = bexp - 1075;
    }
    // big integer, 32-bit limbs, least significant first: N = m * 10^digits
    var limb: [44]u64;
    var len = 2;
    limb[0] = m & 0xffffffff;
    limb[1] = m >> 32;
    for k in 0..digits {
        var carry: u64 = 0;
        for j in 0..len {
            let t = limb[j] * 10 + carry;
            limb[j] = t & 0xffffffff;
            carry = t >> 32;
        }
        if carry != 0 { limb[len] = carry; len += 1; }
    }
    if e > 0 {
        // N <<= e
        let ls = e / 32;
        let bs = (e % 32) as u64;
        var j = len - 1;
        limb[len + ls] = 0;
        while j >= 0 {
            let v = limb[j] << bs;
            limb[j + ls + 1] |= v >> 32;
            limb[j + ls] = v & 0xffffffff;
            j -= 1;
        }
        for k in 0..ls { limb[k] = 0; }
        len = len + ls + 1;
    } else if e < 0 {
        // N = round_half_even(N / 2^-e)
        let sh = -e;
        var half = false;
        var sticky = false;
        for j in 0..len {
            // bit positions j*32 .. j*32+31
            let lo = j * 32;
            if lo + 32 <= sh - 1 {
                if limb[j] != 0 { sticky = true; }
            } else if lo <= sh - 1 {
                let b = (sh - 1 - lo) as u64;
                if (limb[j] >> b) & 1 == 1 { half = true; }
                if b > 0 && limb[j] & ((1 << b) - 1) != 0 { sticky = true; }
            }
        }
        let ls = sh / 32;
        let bs = (sh % 32) as u64;
        var nl = 0;
        for j in 0..len - ls {
            var v = limb[j + ls] >> bs;
            if bs != 0 && j + ls + 1 < len { v |= (limb[j + ls + 1] << (32 - bs)) & 0xffffffff; }
            limb[j] = v;
            nl += 1;
        }
        if nl < 0 { nl = 0; }
        len = nl;
        if len == 0 { limb[0] = 0; len = 1; }
        if half && (sticky || limb[0] & 1 == 1) {
            var j = 0;
            loop {
                if j == len { limb[len] = 0; len += 1; }
                limb[j] += 1;
                if limb[j] <= 0xffffffff { break; }
                limb[j] = 0;
                j += 1;
            }
        }
    }
    while len > 1 && limb[len - 1] == 0 { len -= 1; }
    // to decimal: repeated division by 10^9
    var dec: [360]u8 = undefined;
    var nd = 0;
    loop {
        var rem: u64 = 0;
        var j = len - 1;
        while j >= 0 {
            let cur = (rem << 32) | limb[j];
            limb[j] = cur / 1000000000;
            rem = cur % 1000000000;
            j -= 1;
        }
        while len > 1 && limb[len - 1] == 0 { len -= 1; }
        let last = len == 1 && limb[0] == 0;
        for k in 0..9 {
            if last && rem == 0 { break; }
            dec[nd] = (rem % 10) as u8 + '0';
            rem /= 10;
            nd += 1;
        }
        if last { break; }
    }
    // dec holds the digits least significant first; pad so there is one before the point
    while nd < digits + 1 {
        dec[nd] = '0';
        nd += 1;
    }
    var i = nd - 1;
    while i >= digits {
        buf[n] = dec[i];
        n += 1;
        i -= 1;
    }
    if digits > 0 {
        buf[n] = '.';
        n += 1;
        while i >= 0 {
            buf[n] = dec[i];
            n += 1;
            i -= 1;
        }
    }
    buf[n] = 0;
    return n;
}

// Write `x` with up to 6 decimals, dropping trailing zeros (2, 0.5, 3.141593, -12.25).
// Unlike print_float it never switches to scientific notation.
fn str_fmt_float(buf: *u8, x: f64) i64 {
    var n = str_fmt_fixed(buf, x, 6);
    if str_find_char(buf, '.') < 0 { return n; }
    while buf[n - 1] == '0' { n -= 1; }
    if buf[n - 1] == '.' { n -= 1; }
    buf[n] = 0;
    if n == 2 && buf[0] == '-' && buf[1] == '0' {
        buf[0] = '0';
        buf[1] = 0;
        n = 1;
    }
    return n;
}

// ---------------------------------------------------------------- StrBuf
//
// A growable, always NUL-terminated string. A zero StrBuf (`var b: StrBuf;` or
// `StrBuf.new()`) is empty and ready to use; `free` releases its memory.

struct StrBuf { data: *u8, count: i64, cap: i64 }

// An empty builder (allocates nothing until the first append).
fn StrBuf.new() StrBuf { return StrBuf { }; }

// Number of bytes in the buffer (not counting the NUL).
fn StrBuf.len(self: *StrBuf) i64 { return self.count; }

// Make room for `extra` more bytes without further allocation.
fn StrBuf.reserve(self: *StrBuf, extra: i64) {
    let need = self.count + extra + 1;
    if need <= self.cap { return; }
    var c = self.cap * 2;
    if c < 32 { c = 32; }
    while c < need { c *= 2; }
    self.data = realloc(self.data, c);
    self.cap = c;
}

// Append `n` bytes from `p`.
fn StrBuf.append_bytes(self: *StrBuf, p: *u8, n: i64) {
    self.reserve(n);
    mem_copy(self.data + self.count, p, n);
    self.count += n;
    self.data[self.count] = 0;
}

// Append a C string.
fn StrBuf.append_str(self: *StrBuf, s: *u8) { self.append_bytes(s, strlen(s)); }

// Append one byte.
fn StrBuf.append_char(self: *StrBuf, c: u8) {
    self.reserve(1);
    self.data[self.count] = c;
    self.count += 1;
    self.data[self.count] = 0;
}

// Append a signed integer in decimal.
fn StrBuf.append_int(self: *StrBuf, v: i64) {
    var tmp: [24]u8 = undefined;
    self.append_bytes(&tmp, str_fmt_i64(&tmp, v));
}

// Append an unsigned integer in decimal.
fn StrBuf.append_uint(self: *StrBuf, v: u64) {
    var tmp: [24]u8 = undefined;
    self.append_bytes(&tmp, str_fmt_u64(&tmp, v));
}

// Append `v` in lower-case hex without a prefix, zero-padded to `min_digits`.
fn StrBuf.append_hex(self: *StrBuf, v: u64, min_digits: i64) {
    var tmp: [24]u8 = undefined;
    self.append_bytes(&tmp, str_fmt_hex(&tmp, v, min_digits));
}

// Append `x` with exactly `digits` decimals (see str_fmt_fixed).
fn StrBuf.append_fixed(self: *StrBuf, x: f64, digits: i64) {
    var tmp: [STR_FIXED_CAP]u8 = undefined;
    self.append_bytes(&tmp, str_fmt_fixed(&tmp, x, digits));
}

// Append `x` with up to 6 decimals, trailing zeros dropped (see str_fmt_float).
fn StrBuf.append_float(self: *StrBuf, x: f64) {
    var tmp: [STR_FIXED_CAP]u8 = undefined;
    self.append_bytes(&tmp, str_fmt_float(&tmp, x));
}

// The contents as a C string; valid until the next change. "" when empty.
fn StrBuf.str(self: *StrBuf) *u8 {
    if self.data == null { return ""; }
    return self.data;
}

// Shorten to `n` bytes (no effect if already shorter).
fn StrBuf.truncate(self: *StrBuf, n: i64) {
    if n < self.count && n >= 0 {
        self.count = n;
        self.data[n] = 0;
    }
}

// Empty the buffer, keeping its memory for reuse.
fn StrBuf.clear(self: *StrBuf) { self.truncate(0); }

// Hand the heap string to the caller (who frees it) and leave the builder empty.
fn StrBuf.take(self: *StrBuf) *u8 {
    if self.data == null { self.reserve(0); self.data[0] = 0; }
    let p = self.data;
    self.data = null;
    self.count = 0;
    self.cap = 0;
    return p;
}

// Release the memory; the builder is empty and reusable afterwards.
fn StrBuf.free(self: *StrBuf) {
    free(self.data);
    self.data = null;
    self.count = 0;
    self.cap = 0;
}

// format(&sb, ...) appends through this (see std/fmt).
fn str_fmt_to_strbuf(out: *FmtOut, p: *u8, n: i64) { (out.ctx as *StrBuf).append_bytes(p, n); }
