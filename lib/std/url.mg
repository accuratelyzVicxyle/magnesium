// std/url - parsing absolute URLs, resolving relative references
// (RFC 3986), and the HTTP/1.1 message helpers a client needs: the status
// line, header lookup, Content-Length and a streaming decoder for
// `Transfer-Encoding: chunked`. Nothing here does any I/O.
//
// Everything a URL parser returns is checked for what would be dangerous
// in a request: control characters, spaces, CR and LF are refused (so a
// hostile Location header cannot inject request headers), and bytes >= 0x80
// in the path are percent-encoded.

const URL_HOST_CAP = 256;
const URL_TARGET_CAP = 4096;

const URL_ERR_SYNTAX = -1;      // not scheme://host...
const URL_ERR_SCHEME = -2;      // bad scheme name
const URL_ERR_HOST = -3;        // empty or invalid host
const URL_ERR_PORT = -4;        // port not a number in 1..65535
const URL_ERR_TOO_LONG = -5;    // host or path too long
const URL_ERR_USERINFO = -6;    // user:password@ is not supported
const URL_ERR_IPV6 = -7;        // [IPv6] hosts are not supported
const URL_ERR_CHAR = -8;        // a space or control character
const URL_ERR_CHUNKED = -9;     // malformed chunked body

struct Url {
    scheme: [16]u8,               // lowercased: "http"
    host: [URL_HOST_CAP]u8,       // lowercased
    port: i64,                    // the explicit port, else the scheme's default (80, 443; 0 if unknown)
    explicit_port: bool,
    target: [URL_TARGET_CAP]u8,   // path and query, always starting with '/': "/a/b?x=1"
}

fn url_error_text(code: i64) *u8 {
    match code {
        URL_ERR_SYNTAX => { return "expected scheme://host[:port][/path]"; },
        URL_ERR_SCHEME => { return "invalid scheme"; },
        URL_ERR_HOST => { return "invalid host name"; },
        URL_ERR_PORT => { return "invalid port"; },
        URL_ERR_TOO_LONG => { return "URL too long"; },
        URL_ERR_USERINFO => { return "user names and passwords in URLs are not supported"; },
        URL_ERR_IPV6 => { return "IPv6 addresses are not supported"; },
        URL_ERR_CHAR => { return "spaces and control characters are not allowed in a URL"; },
        URL_ERR_CHUNKED => { return "malformed chunked encoding"; },
        else => { },
    }
    if code >= 0 { return "success"; }
    return "unknown error";
}

fn url_lower(c: u8) u8 {
    if c >= 'A' && c <= 'Z' { return c + 32; }
    return c;
}

// The default port of a (lowercase) scheme: 80 for http, 443 for https, else 0.
fn url_default_port(scheme: *u8) i64 {
    if str_eq(scheme, "http") { return 80; }
    if str_eq(scheme, "https") { return 443; }
    return 0;
}

// The length of a scheme at the start of `s` (letters, then letters, digits,
// '+', '-', '.'), when it is followed by ':'; else 0.
fn url_scheme_len(s: *u8) i64 {
    let c = s[0];
    if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) { return 0; }
    var i = 1;
    loop {
        let d = s[i];
        let ok = (d >= 'a' && d <= 'z') || (d >= 'A' && d <= 'Z') || (d >= '0' && d <= '9') || d == '+' || d == '-' || d == '.';
        if !ok { break; }
        i += 1;
    }
    if s[i] != ':' { return 0; }
    return i;
}

// RFC 3986 section 5.2.4: remove "." and ".." segments from an absolute
// path p[0..n) (starting with '/') into `out` (`cap` bytes). Returns the
// length, or URL_ERR_TOO_LONG.
fn url_remove_dot_segments(p: *u8, n: i64, out: *u8, cap: i64) i64 {
    var o = 0;
    var i = 0;
    while i < n {
        // p[i] is '/': the segment runs to the next '/'
        var j = i + 1;
        while j < n && p[j] != '/' { j += 1; }
        let seg = j - i - 1;
        let dot = seg == 1 && p[i + 1] == '.';
        let dotdot = seg == 2 && p[i + 1] == '.' && p[i + 2] == '.';
        if dot || dotdot {
            if dotdot {
                while o > 0 && out[o - 1] != '/' { o -= 1; }
                if o > 0 { o -= 1; }
            }
            if j == n {
                if o + 1 >= cap { return URL_ERR_TOO_LONG; }
                out[o] = '/';
                o += 1;
            }
        } else {
            if o + seg + 1 >= cap { return URL_ERR_TOO_LONG; }
            mem_copy(out + o, p + i, seg + 1);
            o += seg + 1;
        }
        i = j;
    }
    if o == 0 {
        if cap < 2 { return URL_ERR_TOO_LONG; }
        out[0] = '/';
        o = 1;
    }
    out[o] = 0;
    return o;
}

fn url_hex_digit(v: i64) u8 {
    if v < 10 { return v as u8 + '0'; }
    return (v - 10) as u8 + 'A';
}

// Parse an absolute URL "scheme://host[:port][/path][?query][#fragment]"
// into `u`. The fragment is dropped, dot segments are removed from the path,
// an empty path becomes "/". Returns 0 or a URL_ERR_* code.
fn url_parse(s: *u8, u: *Url) i64 {
    mem_fill(u as *u8, 0, sizeof(Url));
    for k in 0..strlen(s) {
        if s[k] <= ' ' || s[k] == 0x7f { return URL_ERR_CHAR; }
    }
    let sl = url_scheme_len(s);
    if sl == 0 { return URL_ERR_SYNTAX; }
    if sl > 15 { return URL_ERR_SCHEME; }
    for k in 0..sl { u.scheme[k] = url_lower(s[k]); }
    if s[sl + 1] != '/' || s[sl + 2] != '/' { return URL_ERR_SYNTAX; }
    var i = sl + 3;

    // the authority: up to '/', '?' or '#'
    let a = i;
    while s[i] != 0 && s[i] != '/' && s[i] != '?' && s[i] != '#' { i += 1; }
    let aend = i;
    for k in a..aend {
        if s[k] == '@' { return URL_ERR_USERINFO; }
        if s[k] == '[' { return URL_ERR_IPV6; }
    }
    var hend = a;
    while hend < aend && s[hend] != ':' { hend += 1; }
    if hend == a { return URL_ERR_HOST; }
    if hend - a >= URL_HOST_CAP { return URL_ERR_TOO_LONG; }
    for k in a..hend {
        let c = s[k];
        let ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_';
        if !ok { return URL_ERR_HOST; }
        u.host[k - a] = url_lower(c);
    }
    u.port = url_default_port(&u.scheme[0]);
    if hend < aend {
        // ":port"; an empty port means the default
        var v = 0;
        var digits = 0;
        for k in hend + 1..aend {
            if s[k] < '0' || s[k] > '9' { return URL_ERR_PORT; }
            v = v * 10 + (s[k] - '0') as i64;
            digits += 1;
            if digits > 5 { return URL_ERR_PORT; }
        }
        if digits > 0 {
            if v < 1 || v > 65535 { return URL_ERR_PORT; }
            u.port = v;
            u.explicit_port = true;
        }
    }

    // path and query, without the fragment; percent-encode bytes >= 0x80
    var raw: [URL_TARGET_CAP]u8;
    var n = 0;
    if s[i] != '/' {
        raw[0] = '/';
        n = 1;
    }
    var pathlen = -1;
    while s[i] != 0 && s[i] != '#' {
        if s[i] == '?' && pathlen < 0 { pathlen = n; }
        if n + 4 >= URL_TARGET_CAP { return URL_ERR_TOO_LONG; }
        let c = s[i];
        if c >= 0x80 {
            raw[n] = '%';
            raw[n + 1] = url_hex_digit((c >> 4) as i64);
            raw[n + 2] = url_hex_digit((c & 15) as i64);
            n += 3;
        } else {
            raw[n] = c;
            n += 1;
        }
        i += 1;
    }
    if pathlen < 0 { pathlen = n; }
    let pl = url_remove_dot_segments(&raw[0], pathlen, &u.target[0], URL_TARGET_CAP);
    if pl < 0 { return pl; }
    if pl + (n - pathlen) >= URL_TARGET_CAP { return URL_ERR_TOO_LONG; }
    mem_copy(&u.target[pl], &raw[pathlen], n - pathlen);
    u.target[pl + n - pathlen] = 0;
    return 0;
}

// Append s[0..n) to buf (`cap` bytes) at *len; false if it does not fit.
fn url_append(buf: *u8, cap: i64, len: *i64, s: *u8, n: i64) bool {
    if *len + n >= cap { return false; }
    mem_copy(buf + *len, s, n);
    *len += n;
    buf[*len] = 0;
    return true;
}

// "host" or "host:port" when the port is not the scheme's default: the
// value of an HTTP Host header. Returns the length or URL_ERR_TOO_LONG.
fn url_host_port(u: *Url, buf: *u8, cap: i64) i64 {
    var n = 0;
    if cap < 1 { return URL_ERR_TOO_LONG; }
    buf[0] = 0;
    if !url_append(buf, cap, &n, &u.host[0], strlen(&u.host[0])) { return URL_ERR_TOO_LONG; }
    if u.port != url_default_port(&u.scheme[0]) {
        var digits: [8]u8;
        var d = 0;
        var p = u.port;
        loop {
            digits[7 - d] = (p % 10) as u8 + '0';
            d += 1;
            p /= 10;
            if p == 0 { break; }
        }
        if !url_append(buf, cap, &n, ":", 1) || !url_append(buf, cap, &n, &digits[8 - d], d) { return URL_ERR_TOO_LONG; }
    }
    return n;
}

// The whole URL as text: "scheme://host[:port]/target". Returns the length
// or URL_ERR_TOO_LONG.
fn url_format(u: *Url, buf: *u8, cap: i64) i64 {
    var n = 0;
    if cap < 1 { return URL_ERR_TOO_LONG; }
    buf[0] = 0;
    if !url_append(buf, cap, &n, &u.scheme[0], strlen(&u.scheme[0])) || !url_append(buf, cap, &n, "://", 3) {
        return URL_ERR_TOO_LONG;
    }
    let h = url_host_port(u, buf + n, cap - n);
    if h < 0 { return h; }
    n += h;
    if !url_append(buf, cap, &n, &u.target[0], strlen(&u.target[0])) { return URL_ERR_TOO_LONG; }
    return n;
}

// Resolve the reference `ref` (an absolute URL, "//host/path", "/path",
// "relative/path", "?query" or "", as in a Location header) against `base`
// into `out` (RFC 3986 section 5.2). Returns 0 or a URL_ERR_* code.
fn url_resolve(base: *Url, ref: *u8, out: *Url) i64 {
    if url_scheme_len(ref) > 0 { return url_parse(ref, out); }
    let rl = strlen(ref);
    let total = rl + URL_HOST_CAP + URL_TARGET_CAP + 32;
    let buf: *u8 = alloc(total);
    defer free(buf);
    var n = 0;
    buf[0] = 0;
    url_append(buf, total, &n, &base.scheme[0], strlen(&base.scheme[0]));
    url_append(buf, total, &n, ":", 1);
    if rl >= 2 && ref[0] == '/' && ref[1] == '/' {
        url_append(buf, total, &n, ref, rl);
        return url_parse(buf, out);
    }
    url_append(buf, total, &n, "//", 2);
    let h = url_host_port(base, buf + n, total - n);
    if h < 0 { return h; }
    n += h;

    // the reference's path ends at '?' or '#'
    var rp = 0;
    while rp < rl && ref[rp] != '?' && ref[rp] != '#' { rp += 1; }
    // the base's path ends at '?'
    let bt = &base.target[0];
    var bp = 0;
    while bt[bp] != 0 && bt[bp] != '?' { bp += 1; }

    if rp == 0 {
        // no path: the base's path, and the reference's query if it has one
        url_append(buf, total, &n, bt, bp);
        if rp < rl && ref[rp] == '?' { url_append(buf, total, &n, ref, rl); }
        else { url_append(buf, total, &n, bt + bp, strlen(bt + bp)); }
    } else if ref[0] == '/' {
        url_append(buf, total, &n, ref, rl);
    } else {
        // merge with the base's directory
        var dir = bp;
        while dir > 0 && bt[dir - 1] != '/' { dir -= 1; }
        url_append(buf, total, &n, bt, dir);
        url_append(buf, total, &n, ref, rl);
    }
    return url_parse(buf, out);
}

// ---------------------------------------------------------------- HTTP/1.1 messages

// The offset just after the blank line that ends a header block in
// buf[0..len) ("\r\n\r\n", or "\n\n" from sloppy servers), or -1 if it has
// not arrived yet.
fn url_http_header_end(buf: *u8, len: i64) i64 {
    for i in 0..len {
        if buf[i] == '\n' {
            if i + 1 < len && buf[i + 1] == '\n' { return i + 2; }
            if i + 2 < len && buf[i + 1] == '\r' && buf[i + 2] == '\n' { return i + 3; }
        }
    }
    return -1;
}

// The status code of a response's status line "HTTP/1.x NNN reason", or -1.
fn url_http_status(head: *u8, len: i64) i64 {
    if len < 12 || !mem_eq(head, "HTTP/", 5) { return -1; }
    var i = 5;
    while i < len && head[i] != ' ' && head[i] != '\n' { i += 1; }
    if i + 4 > len || head[i] != ' ' { return -1; }
    var v = 0;
    for k in 1..4 {
        let c = head[i + k];
        if c < '0' || c > '9' { return -1; }
        v = v * 10 + (c - '0') as i64;
    }
    if i + 4 < len && head[i + 4] != ' ' && head[i + 4] != '\r' && head[i + 4] != '\n' { return -1; }
    return v;
}

// Find the first header called `name` (any case) in the header block
// head[0..len) and copy its value, without surrounding spaces, to `out`
// (`cap` bytes). Returns the value's length, -1 if there is no such header,
// or -2 if the value does not fit.
fn url_http_header(head: *u8, len: i64, name: *u8, out: *u8, cap: i64) i64 {
    let nl = strlen(name);
    var line = 0;
    // skip the status line
    while line < len && head[line] != '\n' { line += 1; }
    line += 1;
    while line < len {
        var end = line;
        while end < len && head[end] != '\n' { end += 1; }
        var stop = end;
        if stop > line && head[stop - 1] == '\r' { stop -= 1; }
        if stop == line { break; }    // the blank line: the end of the headers
        if stop - line > nl && head[line + nl] == ':' {
            var same = true;
            for k in 0..nl {
                if url_lower(head[line + k]) != url_lower(name[k]) { same = false; break; }
            }
            if same {
                var v = line + nl + 1;
                while v < stop && (head[v] == ' ' || head[v] == '\t') { v += 1; }
                var e = stop;
                while e > v && (head[e - 1] == ' ' || head[e - 1] == '\t') { e -= 1; }
                if e - v >= cap { return -2; }
                mem_copy(out, head + v, e - v);
                out[e - v] = 0;
                return e - v;
            }
        }
        line = end + 1;
    }
    return -1;
}

// A Content-Length value: decimal digits only (at most 18), else -1.
fn url_http_content_length(value: *u8) i64 {
    var v = 0;
    var i = 0;
    if value[0] == 0 { return -1; }
    while value[i] != 0 {
        if value[i] < '0' || value[i] > '9' || i >= 18 { return -1; }
        v = v * 10 + (value[i] - '0') as i64;
        i += 1;
    }
    return v;
}

// True if a Transfer-Encoding value ends with the coding "chunked" (any
// case), as in "chunked" or "gzip, chunked".
fn url_http_is_chunked(value: *u8) bool {
    var e = strlen(value);
    while e > 0 && (value[e - 1] == ' ' || value[e - 1] == '\t') { e -= 1; }
    if e < 7 { return false; }
    let w = "chunked";
    for k in 0..7 {
        if url_lower(value[e - 7 + k]) != w[k] { return false; }
    }
    return e == 7 || value[e - 8] == ',' || value[e - 8] == ' ' || value[e - 8] == '\t';
}

// ---------------------------------------------------------------- chunked bodies

const URL_CH_SIZE = 0;          // reading hex digits
const URL_CH_EXT = 1;           // skipping a ";extension" up to the end of the line
const URL_CH_SIZE_LF = 2;       // after the size line's '\r'
const URL_CH_DATA = 3;
const URL_CH_DATA_CR = 4;       // the "\r\n" after the data
const URL_CH_DATA_LF = 5;
const URL_CH_TRAILER = 6;       // at the start of a trailer line
const URL_CH_TRAILER_TEXT = 7;
const URL_CH_END_LF = 8;        // after the final blank line's '\r'
const URL_CH_DONE = 9;

// The state of a streaming chunked-body decoder. Start from
// UrlChunked.new() and feed it what arrives with url_chunked_feed.
struct UrlChunked { state: i64, size: i64, digits: i64, left: i64, done: bool }

fn UrlChunked.new() UrlChunked { return UrlChunked { }; }

// Decode src[0..n) into `dst` (which needs room for `n` bytes: the decoded
// data is never longer than its encoding) and store the number of decoded
// bytes in `*produced`. Returns how many input bytes were used: all `n`,
// unless the body ended (d.done) inside them; or URL_ERR_CHUNKED. Chunk
// extensions and trailer headers are skipped; bare "\n" line ends are
// accepted.
fn url_chunked_feed(d: *UrlChunked, src: *u8, n: i64, dst: *u8, produced: *i64) i64 {
    var i = 0;
    var o = 0;
    while i < n && d.state != URL_CH_DONE {
        let c = src[i];
        let st = d.state;
        if st == URL_CH_DATA {
            var k = n - i;
            if k > d.left { k = d.left; }
            mem_copy(dst + o, src + i, k);
            o += k;
            i += k;
            d.left -= k;
            if d.left == 0 { d.state = URL_CH_DATA_CR; }
            continue;
        }
        i += 1;
        var line_done = false;
        if st == URL_CH_SIZE {
            var v = -1;
            if c >= '0' && c <= '9' { v = (c - '0') as i64; }
            else if c >= 'a' && c <= 'f' { v = (c - 'a') as i64 + 10; }
            else if c >= 'A' && c <= 'F' { v = (c - 'A') as i64 + 10; }
            if v >= 0 {
                if d.digits >= 15 { *produced = o; return URL_ERR_CHUNKED; }
                d.size = d.size * 16 + v;
                d.digits += 1;
            } else if d.digits == 0 {
                *produced = o;
                return URL_ERR_CHUNKED;
            } else if c == ';' || c == ' ' || c == '\t' {
                d.state = URL_CH_EXT;
            } else if c == '\r' {
                d.state = URL_CH_SIZE_LF;
            } else if c == '\n' {
                line_done = true;
            } else {
                *produced = o;
                return URL_ERR_CHUNKED;
            }
        } else if st == URL_CH_EXT {
            if c == '\r' { d.state = URL_CH_SIZE_LF; }
            else if c == '\n' { line_done = true; }
        } else if st == URL_CH_SIZE_LF {
            if c != '\n' { *produced = o; return URL_ERR_CHUNKED; }
            line_done = true;
        } else if st == URL_CH_DATA_CR {
            if c == '\r' { d.state = URL_CH_DATA_LF; }
            else if c == '\n' { d.state = URL_CH_SIZE; d.size = 0; d.digits = 0; }
            else { *produced = o; return URL_ERR_CHUNKED; }
        } else if st == URL_CH_DATA_LF {
            if c != '\n' { *produced = o; return URL_ERR_CHUNKED; }
            d.state = URL_CH_SIZE;
            d.size = 0;
            d.digits = 0;
        } else if st == URL_CH_TRAILER {
            if c == '\r' { d.state = URL_CH_END_LF; }
            else if c == '\n' { d.state = URL_CH_DONE; }
            else { d.state = URL_CH_TRAILER_TEXT; }
        } else if st == URL_CH_TRAILER_TEXT {
            if c == '\n' { d.state = URL_CH_TRAILER; }
        } else if st == URL_CH_END_LF {
            if c != '\n' { *produced = o; return URL_ERR_CHUNKED; }
            d.state = URL_CH_DONE;
        }
        if line_done {
            if d.size == 0 {
                d.state = URL_CH_TRAILER;
            } else {
                d.state = URL_CH_DATA;
                d.left = d.size;
            }
        }
    }
    if d.state == URL_CH_DONE { d.done = true; }
    *produced = o;
    return i;
}
