// httpd: a small HTTP/1.0 file server.
//     magnesium run examples/httpd.mg DIR [PORT] [-n COUNT] [-l]
// Serves the files under DIR on 0.0.0.0:PORT (default 8080), or only on
// 127.0.0.1 with -l. Handles GET and HEAD; a directory serves its index.html
// or, without one, a generated listing. Paths are %-decoded and cleaned, and
// anything that would leave DIR is refused. One request per connection, one
// connection at a time. -n COUNT exits after COUNT requests (for scripts).
// Each request is logged to stdout: "GET /path 200 1234".
import "std/os";
import "std/net";
import "std/path";
import "std/time";

const REQ_CAP = 8192;
const PATH_CAP = 4096;

var root: [PATH_CAP]u8;
var body_length: i64; // Content-Length of the last response, for the log

// ---------------------------------------------------------------- a fixed-size text buffer

struct Text { data: [8192]u8, len: i64 }

fn Text.add(self: *Text, s: *u8) {
    var i = 0;
    while s[i] != 0 && self.len < 8191 {
        self.data[self.len] = s[i];
        self.len += 1;
        i += 1;
    }
}

fn Text.add_int(self: *Text, v: i64) {
    var tmp: [24]u8;
    var n = 0;
    var x = v;
    if x < 0 { self.add("-"); x = -x; }
    loop {
        tmp[n] = (x % 10) as u8 + '0';
        n += 1;
        x /= 10;
        if x == 0 { break; }
    }
    var s: [24]u8;
    for i in 0..n { s[i] = tmp[n - 1 - i]; }
    s[n] = 0;
    self.add(&s[0]);
}

// Add text with &, <, > and " escaped for HTML.
fn Text.add_html(self: *Text, s: *u8) {
    var i = 0;
    while s[i] != 0 {
        var one: [2]u8;
        match s[i] {
            '&' => { self.add("&amp;"); }
            '<' => { self.add("&lt;"); }
            '>' => { self.add("&gt;"); }
            '"' => { self.add("&quot;"); }
            else => {
                one[0] = s[i];
                one[1] = 0;
                self.add(&one[0]);
            }
        }
        i += 1;
    }
}

fn Text.str(self: *Text) *u8 {
    self.data[self.len] = 0;
    return &self.data[0];
}

// ---------------------------------------------------------------- responses

fn content_type(path: *u8) *u8 {
    let ext = path_extension(path);
    var lower: [16]u8;
    var i = 0;
    while ext[i] != 0 && i < 15 {
        var c = ext[i];
        if c >= 'A' && c <= 'Z' { c += 32; }
        lower[i] = c;
        i += 1;
    }
    lower[i] = 0;
    let e = &lower[0];
    if str_eq(e, ".html") || str_eq(e, ".htm") { return "text/html; charset=utf-8"; }
    if str_eq(e, ".txt") || str_eq(e, ".md") || str_eq(e, ".mg") || str_eq(e, ".c") || str_eq(e, ".h") {
        return "text/plain; charset=utf-8";
    }
    if str_eq(e, ".css") { return "text/css"; }
    if str_eq(e, ".js") { return "text/javascript"; }
    if str_eq(e, ".json") { return "application/json"; }
    if str_eq(e, ".svg") { return "image/svg+xml"; }
    if str_eq(e, ".png") { return "image/png"; }
    if str_eq(e, ".jpg") || str_eq(e, ".jpeg") { return "image/jpeg"; }
    if str_eq(e, ".gif") { return "image/gif"; }
    if str_eq(e, ".ico") { return "image/x-icon"; }
    if str_eq(e, ".pdf") { return "application/pdf"; }
    if str_eq(e, ".wasm") { return "application/wasm"; }
    return "application/octet-stream";
}

fn reason(code: i64) *u8 {
    match code {
        200 => { return "OK"; }
        301 => { return "Moved Permanently"; }
        400 => { return "Bad Request"; }
        403 => { return "Forbidden"; }
        404 => { return "Not Found"; }
        405 => { return "Method Not Allowed"; }
        500 => { return "Internal Server Error"; }
        else => { return "Unknown"; }
    }
    return "Unknown";
}

fn send_head(fd: i64, code: i64, ctype: *u8, length: i64, extra: *u8) {
    var h: Text;
    h.add("HTTP/1.0 ");
    h.add_int(code);
    h.add(" ");
    h.add(reason(code));
    h.add("\r\nServer: magnesium-httpd\r\nDate: ");
    var date: [40]u8;
    time_format_http(time_unix(), &date[0]);
    h.add(&date[0]);
    h.add("\r\nContent-Type: ");
    h.add(ctype);
    h.add("\r\nContent-Length: ");
    h.add_int(length);
    h.add("\r\n");
    h.add(extra);
    h.add("Connection: close\r\n\r\n");
    net_send_all(fd, &h.data[0], h.len);
    body_length = length;
}

// A small HTML page for errors. Returns the body length.
fn send_error(fd: i64, code: i64, head_only: bool) i64 {
    var b: Text;
    b.add("<!doctype html><title>");
    b.add_int(code);
    b.add(" ");
    b.add(reason(code));
    b.add("</title><h1>");
    b.add_int(code);
    b.add(" ");
    b.add(reason(code));
    b.add("</h1>\n");
    var extra = "";
    if code == 405 { extra = "Allow: GET, HEAD\r\n"; }
    send_head(fd, code, "text/html; charset=utf-8", b.len, extra);
    if !head_only { net_send_all(fd, &b.data[0], b.len); }
    return b.len;
}

// Stream a file. Returns the status code sent.
fn send_file(fd: i64, path: *u8, size: i64, head_only: bool) i64 {
    let f = os_open_read(path);
    if f < 0 {
        if f == -OS_EACCES { send_error(fd, 403, head_only); return 403; }
        send_error(fd, 404, head_only);
        return 404;
    }
    defer os_close(f);
    send_head(fd, 200, content_type(path), size, "");
    if head_only { return 200; }
    var chunk: [65536]u8 = undefined;
    var left = size;
    while left > 0 {
        let n = os_read(f, &chunk[0], 65536);
        if n <= 0 { break; }
        if net_send_all(fd, &chunk[0], n) < 0 { break; } // the client went away
        left -= n;
    }
    return 200;
}

fn name_less(x: *u8, y: *u8) bool {
    var i = 0;
    while x[i] == y[i] && x[i] != 0 { i += 1; }
    return x[i] < y[i];
}

// An HTML list of the entries of directory `path` (URL path `url`).
fn send_listing(fd: i64, path: *u8, url: *u8, head_only: bool) i64 {
    var d: OsDir;
    if os_dir_open(&d, path) < 0 {
        send_error(fd, 403, head_only);
        return 403;
    }
    // collect up to 256 names, sorted
    var names: [256]*u8;
    var dirs: [256]bool;
    var n = 0;
    var e: OsDirEntry;
    while os_dir_next(&d, &e) == 1 && n < 256 {
        if e.name[0] == '.' { continue; }
        let len = strlen(e.name);
        let copy: *u8 = alloc(len + 1);
        mem_copy(copy, e.name, len + 1);
        var full: [PATH_CAP]u8;
        path_join(path, copy, &full[0], PATH_CAP);
        var j = n;
        while j > 0 && name_less(copy, names[j - 1]) {
            names[j] = names[j - 1];
            dirs[j] = dirs[j - 1];
            j -= 1;
        }
        names[j] = copy;
        dirs[j] = os_is_dir(&full[0]);
        n += 1;
    }
    os_dir_close(&d);
    var b: Text;
    b.add("<!doctype html><meta charset=utf-8><title>Index of ");
    b.add_html(url);
    b.add("</title>\n<h1>Index of ");
    b.add_html(url);
    b.add("</h1>\n<ul>\n");
    for i in 0..n {
        b.add("<li><a href=\"");
        b.add_html(names[i]);
        if dirs[i] { b.add("/"); }
        b.add("\">");
        b.add_html(names[i]);
        if dirs[i] { b.add("/"); }
        b.add("</a>\n");
        free(names[i]);
    }
    b.add("</ul>\n");
    send_head(fd, 200, "text/html; charset=utf-8", b.len, "");
    if !head_only { net_send_all(fd, &b.data[0], b.len); }
    return 200;
}

// ---------------------------------------------------------------- requests

fn hex_value(c: u8) i64 {
    if c >= '0' && c <= '9' { return (c - '0') as i64; }
    if c >= 'a' && c <= 'f' { return (c - 'a') as i64 + 10; }
    if c >= 'A' && c <= 'F' { return (c - 'A') as i64 + 10; }
    return -1;
}

// %-decode the path part of a request target into `out`, stopping at '?' or
// '#'. False for malformed escapes or an encoded NUL.
fn url_decode(s: *u8, out: *u8, cap: i64) bool {
    var i = 0;
    var n = 0;
    while s[i] != 0 && s[i] != '?' && s[i] != '#' {
        if n + 1 >= cap { return false; }
        if s[i] == '%' {
            if s[i + 1] == 0 || s[i + 2] == 0 { return false; }
            let hi = hex_value(s[i + 1]);
            let lo = hex_value(s[i + 2]);
            if hi < 0 || lo < 0 || hi * 16 + lo == 0 { return false; }
            out[n] = (hi * 16 + lo) as u8;
            i += 3;
        } else {
            out[n] = s[i];
            i += 1;
        }
        n += 1;
    }
    out[n] = 0;
    return true;
}

// Read the request head (up to the blank line). Returns its length, or <= 0.
fn read_request(fd: i64, buf: *u8) i64 {
    var n = 0;
    while n < REQ_CAP - 1 {
        let r = net_recv(fd, buf + n, REQ_CAP - 1 - n);
        if r <= 0 { return r; }
        n += r;
        buf[n] = 0;
        // done at "\r\n\r\n" (or a bare "\n\n" from hand-typed requests)
        for i in 0..n {
            if i + 3 < n && buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n' { return n; }
            if i + 1 < n && buf[i] == '\n' && buf[i + 1] == '\n' { return n; }
        }
    }
    return n;
}

// Handle one connection; returns the status code, or 0 if nothing was answered.
fn serve(fd: i64, method_out: *u8, target_out: *u8) i64 {
    var req: [REQ_CAP]u8 = undefined;
    let len = read_request(fd, &req[0]);
    if len <= 0 { return 0; }
    // request line: METHOD SP TARGET SP VERSION
    var i = 0;
    while i < len && req[i] != ' ' && req[i] != '\r' && req[i] != '\n' && i < 15 { method_out[i] = req[i]; i += 1; }
    method_out[i] = 0;
    if i >= len || req[i] != ' ' {
        send_error(fd, 400, false);
        return 400;
    }
    i += 1;
    var t = 0;
    while i < len && req[i] != ' ' && req[i] != '\r' && req[i] != '\n' && t < 1023 {
        target_out[t] = req[i];
        t += 1;
        i += 1;
    }
    target_out[t] = 0;
    let head_only = str_eq(method_out, "HEAD");
    if !head_only && !str_eq(method_out, "GET") {
        send_error(fd, 405, false);
        return 405;
    }
    if target_out[0] != '/' {
        send_error(fd, 400, head_only);
        return 400;
    }
    var decoded: [1024]u8;
    if !url_decode(target_out, &decoded[0], 1024) {
        send_error(fd, 400, head_only);
        return 400;
    }
    // "/a/b" -> "a/b", which must stay inside the root
    var rel: [1024]u8;
    path_clean(&decoded[1], &rel[0], 1024);
    if decoded[1] != 0 && !path_is_local(&decoded[1]) {
        send_error(fd, 403, head_only);
        return 403;
    }
    var full: [PATH_CAP]u8;
    if str_eq(&rel[0], ".") { path_join(&root[0], "", &full[0], PATH_CAP); }
    else { path_join(&root[0], &rel[0], &full[0], PATH_CAP); }

    var st: OsStat;
    if os_stat(&full[0], &st) < 0 {
        send_error(fd, 404, head_only);
        return 404;
    }
    if os_mode_is_dir(st.mode) {
        // directories are addressed with a trailing slash, so relative links work
        let dl = strlen(&decoded[0]);
        if decoded[dl - 1] != '/' {
            var loc: Text;
            loc.add("Location: ");
            loc.add(target_out);
            loc.add("/\r\n");
            send_head(fd, 301, "text/plain", 0, loc.str());
            return 301;
        }
        var index: [PATH_CAP]u8;
        path_join(&full[0], "index.html", &index[0], PATH_CAP);
        var ist: OsStat;
        if os_stat(&index[0], &ist) == 0 && os_mode_is_file(ist.mode) {
            return send_file(fd, &index[0], ist.size, head_only);
        }
        return send_listing(fd, &full[0], &decoded[0], head_only);
    }
    if !os_mode_is_file(st.mode) {
        send_error(fd, 403, head_only);
        return 403;
    }
    return send_file(fd, &full[0], st.size, head_only);
}

fn usage() i64 {
    eprint("usage: httpd DIR [PORT] [-n COUNT] [-l]\n");
    return 2;
}

fn main(argc: i64, argv: **u8) i64 {
    var dir: *u8 = null;
    var port = 8080;
    var limit = -1;
    var bind_ip = NET_INADDR_ANY;
    var i = 1;
    while i < argc {
        let a = argv[i];
        if str_eq(a, "-n") && i + 1 < argc {
            limit = parse_int(argv[i + 1]);
            i += 1;
        } else if str_eq(a, "-l") {
            bind_ip = NET_INADDR_LOOPBACK;
        } else if a[0] == '-' {
            return usage();
        } else if dir == null {
            dir = a;
        } else {
            port = parse_int(a);
            if port <= 0 || port > 65535 { return usage(); }
        }
        i += 1;
    }
    if dir == null { return usage(); }
    if !os_is_dir(dir) {
        eprint("httpd: not a directory: ");
        eprint(dir);
        eprint("\n");
        return 1;
    }
    path_clean(dir, &root[0], PATH_CAP);

    let server = net_tcp_listen(bind_ip, port, 64);
    if server < 0 {
        eprint("httpd: cannot listen: ");
        eprint(os_errno_text(server));
        eprint("\n");
        return 1;
    }
    var ipbuf: [16]u8;
    net_format_ipv4(bind_ip, &ipbuf[0]);
    println("httpd: serving ", &root[0], " on http://", &ipbuf[0], ":", port, "/");
    flush();

    var served = 0;
    while limit < 0 || served < limit {
        var peer: u32 = 0;
        let c = net_accept(server, &peer, null);
        if c < 0 { continue; }
        net_set_timeout_ms(c, 5000);
        var method: [16]u8;
        var target: [1024]u8;
        body_length = 0;
        let code = serve(c, &method[0], &target[0]);
        net_close(c);
        if code == 0 { continue; }
        net_format_ipv4(peer, &ipbuf[0]);
        println(&ipbuf[0], " ", &method[0], " ", &target[0], " ", code, " ", body_length);
        flush();
        served += 1;
    }
    net_close(server);
    return 0;
}
