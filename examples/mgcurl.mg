// mgcurl: fetch a URL over plain HTTP/1.1, a small curl.
//     magnesium build examples/mgcurl.mg -o mgcurl
//     ./mgcurl http://example.com/
//     ./mgcurl -i -L -o page.html http://example.com/old-page
//
//   -i            print the response headers too (to the output, like curl)
//   -I            send HEAD and print only the headers
//   -L            follow redirects (301, 302, 303, 307, 308), at most 10
//   -o FILE       write the body to FILE instead of standard output
//   -v            show the lookup, the connection and the request on stderr
//   --dns IP[:PORT]   ask this name server instead of /etc/resolv.conf's
//
// The host is resolved with std/dns (/etc/hosts, then the name servers of
// /etc/resolv.conf). The body may come with Content-Length, chunked, or
// until the server closes. There is no TLS: https:// URLs are refused.
//
// Exit status: 0 when the final response is 2xx, 1 for any other status
// (an HTTP error, or a redirect that was not followed), 2 for a usage, URL
// or HTTPS problem (or an output file that cannot be written), 3 when the
// host cannot be resolved, 4 when the connection fails or the response is
// broken or cut short.
import "std/dns";
import "std/url";
import "std/net";
import "std/os";
import "std/str";

const CURL_HEAD_CAP = 65536;
const CURL_BUF = 16384;
const CURL_MAX_REDIRECTS = 10;
const CURL_MAX_ADDRS = 8;
const CURL_TIMEOUT_MS = 15000;

const CURL_EXIT_HTTP = 1;
const CURL_EXIT_USAGE = 2;
const CURL_EXIT_DNS = 3;
const CURL_EXIT_CONNECT = 4;

var curl_show_headers = false;
var curl_head_only = false;
var curl_follow = false;
var curl_verbose = false;
var curl_out_path: *u8 = null;
var curl_out_fd: i64 = -1;

// ---------------------------------------------------------------- messages

fn curl_fail(msg: *u8, code: i64) i64 {
    var sb = StrBuf.new();
    sb.append_str("mgcurl: ");
    sb.append_str(msg);
    sb.append_str("\n");
    eprint(sb.str());
    sb.free();
    return code;
}

fn curl_fail2(msg: *u8, detail: *u8, code: i64) i64 {
    var sb = StrBuf.new();
    sb.append_str(msg);
    sb.append_str(detail);
    let r = curl_fail(sb.str(), code);
    sb.free();
    return r;
}

fn curl_https() i64 {
    return curl_fail("HTTPS is not supported yet (no TLS in Magnesium's standard library)", CURL_EXIT_USAGE);
}

fn curl_note(s: *u8) {
    if !curl_verbose { return; }
    var sb = StrBuf.new();
    sb.append_str("* ");
    sb.append_str(s);
    sb.append_str("\n");
    eprint(sb.str());
    sb.free();
}

// Show a header block on stderr, each line behind `mark` ("> " or "< ").
fn curl_show_block(mark: *u8, p: *u8, n: i64) {
    var sb = StrBuf.new();
    var i = 0;
    while i < n {
        var e = i;
        while e < n && p[e] != '\n' { e += 1; }
        var stop = e;
        if stop > i && p[stop - 1] == '\r' { stop -= 1; }
        sb.append_str(mark);
        sb.append_bytes(p + i, stop - i);
        sb.append_str("\n");
        i = e + 1;
    }
    eprint(sb.str());
    sb.free();
}

// ---------------------------------------------------------------- output

// Write to the -o file (created on first use) or to standard output.
fn curl_write(p: *u8, n: i64) bool {
    if n <= 0 { return true; }
    if curl_out_path == null {
        print_bytes(p, n);
        return true;
    }
    if curl_out_fd < 0 {
        curl_out_fd = os_create(curl_out_path);
        if curl_out_fd < 0 { return false; }
    }
    return os_write_all(curl_out_fd, p, n) == n;
}

// Create the -o file now (for an empty body). False if it cannot be created.
fn curl_open_out() bool {
    if curl_out_path == null || curl_out_fd >= 0 { return true; }
    curl_out_fd = os_create(curl_out_path);
    return curl_out_fd >= 0;
}

fn curl_write_failed() i64 {
    return curl_fail2("cannot write the output file ", curl_out_path, CURL_EXIT_USAGE);
}

// ---------------------------------------------------------------- one request

struct CurlResult {
    exit: i64,              // >= 0: the exit status so far
    status: i64,
    redirect: bool,         // a redirect to follow: `location` holds it
    location: [URL_TARGET_CAP]u8,
}

fn curl_recv_error(n: i64) i64 {
    if n == -OS_EAGAIN { return curl_fail("timed out waiting for the server", CURL_EXIT_CONNECT); }
    return curl_fail2("receive failed: ", os_errno_text(n), CURL_EXIT_CONNECT);
}

// Resolve, connect, send the request, read the answer. Fills `res`.
fn curl_fetch(u: *Url, res: *CurlResult) {
    res.redirect = false;
    res.status = 0;
    res.exit = 0;
    let host = &u.host[0];

    var addrs: [CURL_MAX_ADDRS]u32;
    let na = dns_resolve(host, &addrs[0], CURL_MAX_ADDRS);
    if na < 0 {
        var sb = StrBuf.new();
        sb.append_str("could not resolve host ");
        sb.append_str(host);
        sb.append_str(": ");
        sb.append_str(dns_error_text(na));
        res.exit = curl_fail(sb.str(), CURL_EXIT_DNS);
        sb.free();
        return;
    }
    var ipbuf: [16]u8;
    if curl_verbose {
        var sb = StrBuf.new();
        sb.append_str("Resolved ");
        sb.append_str(host);
        sb.append_str(" to");
        for i in 0..na {
            net_format_ipv4(addrs[i], &ipbuf[0]);
            sb.append_str(" ");
            sb.append_str(&ipbuf[0]);
        }
        sb.append_str(" (from ");
        sb.append_str(dns_last_source());
        sb.append_str(")");
        curl_note(sb.str());
        sb.free();
    }

    // try each address in turn
    var fd = -1;
    var err = 0;
    for i in 0..na {
        net_format_ipv4(addrs[i], &ipbuf[0]);
        if curl_verbose {
            var sb = StrBuf.new();
            sb.append_str("  Trying ");
            sb.append_str(&ipbuf[0]);
            sb.append_str(":");
            sb.append_int(u.port);
            sb.append_str("...");
            curl_note(sb.str());
            sb.free();
        }
        let s = net_tcp_socket();
        if s < 0 { err = s; break; }
        net_set_timeout_ms(s, CURL_TIMEOUT_MS);
        err = net_connect(s, addrs[i], u.port);
        if err == 0 {
            fd = s;
            break;
        }
        net_close(s);
    }
    if fd < 0 {
        var sb = StrBuf.new();
        sb.append_str("could not connect to ");
        sb.append_str(host);
        sb.append_str(" port ");
        sb.append_int(u.port);
        sb.append_str(": ");
        sb.append_str(os_errno_text(err));
        res.exit = curl_fail(sb.str(), CURL_EXIT_CONNECT);
        sb.free();
        return;
    }
    defer net_close(fd);
    if curl_verbose {
        var sb = StrBuf.new();
        sb.append_str("Connected to ");
        sb.append_str(host);
        sb.append_str(" (");
        sb.append_str(&ipbuf[0]);
        sb.append_str(") port ");
        sb.append_int(u.port);
        curl_note(sb.str());
        sb.free();
    }

    // the request
    var hostport: [URL_HOST_CAP + 8]u8;
    url_host_port(u, &hostport[0], URL_HOST_CAP + 8);
    var req = StrBuf.new();
    defer req.free();
    if curl_head_only { req.append_str("HEAD "); } else { req.append_str("GET "); }
    req.append_str(&u.target[0]);
    req.append_str(" HTTP/1.1\r\nHost: ");
    req.append_str(&hostport[0]);
    req.append_str("\r\nUser-Agent: mgcurl/0.2\r\nAccept: */*\r\nConnection: close\r\n\r\n");
    if curl_verbose { curl_show_block("> ", req.str(), req.len() - 2); }
    let sent = net_send_all(fd, req.str(), req.len());
    if sent < 0 {
        res.exit = curl_fail2("send failed: ", os_errno_text(sent), CURL_EXIT_CONNECT);
        return;
    }

    // the header block; 1xx informational responses (100 Continue) are skipped
    let head: *u8 = alloc(CURL_HEAD_CAP + 1);
    defer free(head);
    var hlen = 0;
    var hend = -1;
    var status = -1;
    loop {
        hend = url_http_header_end(head, hlen);
        if hend < 0 {
            if hlen >= CURL_HEAD_CAP {
                res.exit = curl_fail("response headers too large", CURL_EXIT_CONNECT);
                return;
            }
            let n = net_recv(fd, head + hlen, CURL_HEAD_CAP - hlen);
            if n < 0 { res.exit = curl_recv_error(n); return; }
            if n == 0 {
                if hlen == 0 { res.exit = curl_fail("empty reply from server", CURL_EXIT_CONNECT); }
                else { res.exit = curl_fail("connection closed in the middle of the headers", CURL_EXIT_CONNECT); }
                return;
            }
            hlen += n;
            continue;
        }
        status = url_http_status(head, hend);
        if status < 0 {
            res.exit = curl_fail("the server did not send an HTTP response", CURL_EXIT_CONNECT);
            return;
        }
        if status >= 100 && status < 200 && status != 101 {
            if curl_verbose { curl_show_block("< ", head, hend - 2); }
            mem_copy(head, head + hend, hlen - hend);
            hlen -= hend;
            continue;
        }
        break;
    }
    res.status = status;
    if curl_verbose { curl_show_block("< ", head, hend); }

    var value: [URL_TARGET_CAP]u8;
    let redirect = status == 301 || status == 302 || status == 303 || status == 307 || status == 308;
    if curl_follow && redirect {
        let ll = url_http_header(head, hend, "location", &value[0], URL_TARGET_CAP);
        if ll == -2 {
            res.exit = curl_fail("redirect location too long", CURL_EXIT_USAGE);
            return;
        }
        if ll >= 0 {
            if curl_show_headers && !curl_write(head, hend) { res.exit = curl_write_failed(); return; }
            mem_copy(&res.location[0], &value[0], ll + 1);
            res.redirect = true;
            return;
        }
    }
    if curl_show_headers && !curl_write(head, hend) { res.exit = curl_write_failed(); return; }
    if status >= 200 && status < 300 { res.exit = 0; } else { res.exit = CURL_EXIT_HTTP; }
    if curl_head_only || status == 204 || status == 304 {
        if !curl_open_out() { res.exit = curl_write_failed(); }
        return;
    }

    // the body: chunked, Content-Length, or until the server closes
    var chunked = false;
    if url_http_header(head, hend, "transfer-encoding", &value[0], URL_TARGET_CAP) >= 0 {
        chunked = url_http_is_chunked(&value[0]);
    }
    var length = -1;
    if !chunked {
        let cl = url_http_header(head, hend, "content-length", &value[0], URL_TARGET_CAP);
        if cl >= 0 {
            length = url_http_content_length(&value[0]);
            if length < 0 {
                res.exit = curl_fail2("invalid Content-Length: ", &value[0], CURL_EXIT_CONNECT);
                return;
            }
        }
    }
    if !curl_open_out() { res.exit = curl_write_failed(); return; }

    let buf: *u8 = alloc(CURL_BUF);
    defer free(buf);
    let dec: *u8 = alloc(CURL_BUF);
    defer free(dec);
    var dc = UrlChunked.new();
    var got = 0;
    // what arrived together with the headers comes first
    var pending = hlen - hend;
    var src = head + hend;
    loop {
        if pending == 0 {
            if length >= 0 && got >= length { break; }
            let n = net_recv(fd, buf, CURL_BUF);
            if n < 0 { res.exit = curl_recv_error(n); return; }
            if n == 0 { break; }
            pending = n;
            src = buf;
        }
        while pending > 0 {
            var piece = pending;
            if piece > CURL_BUF { piece = CURL_BUF; }
            if chunked {
                var produced = 0;
                let used = url_chunked_feed(&dc, src, piece, dec, &produced);
                if !curl_write(dec, produced) { res.exit = curl_write_failed(); return; }
                if used < 0 {
                    res.exit = curl_fail("malformed chunked body", CURL_EXIT_CONNECT);
                    return;
                }
                got += produced;
                if dc.done { pending = 0; break; }
            } else {
                if length >= 0 && got + piece > length { piece = length - got; }
                if !curl_write(src, piece) { res.exit = curl_write_failed(); return; }
                got += piece;
                if length >= 0 && got >= length { pending = 0; break; }
            }
            src += piece;
            pending -= piece;
        }
        if chunked && dc.done { break; }
        if length >= 0 && got >= length { break; }
    }
    if chunked && !dc.done {
        res.exit = curl_fail("connection closed before the end of the chunked body", CURL_EXIT_CONNECT);
        return;
    }
    if length >= 0 && got < length {
        var sb = StrBuf.new();
        sb.append_str("connection closed after ");
        sb.append_int(got);
        sb.append_str(" of ");
        sb.append_int(length);
        sb.append_str(" body bytes");
        res.exit = curl_fail(sb.str(), CURL_EXIT_CONNECT);
        sb.free();
    }
}

// ---------------------------------------------------------------- main

fn curl_usage() i64 {
    eprint("usage: mgcurl [-i] [-I] [-L] [-o FILE] [-v] [--dns IP[:PORT]] URL\n");
    return CURL_EXIT_USAGE;
}

fn curl_check_scheme(u: *Url) i64 {
    if str_eq(&u.scheme[0], "https") { return curl_https(); }
    if !str_eq(&u.scheme[0], "http") {
        return curl_fail2("unsupported protocol (only http:// works): ", &u.scheme[0], CURL_EXIT_USAGE);
    }
    return 0;
}

fn main(argc: i64, argv: **u8) i64 {
    var url_arg: *u8 = null;
    var i = 1;
    while i < argc {
        let a = argv[i];
        i += 1;
        if str_eq(a, "--dns") {
            if i >= argc { return curl_usage(); }
            var ip: u32 = 0;
            var port = 53;
            if !net_parse_ipv4(argv[i], &ip) && !net_parse_hostport(argv[i], &ip, &port) {
                return curl_fail2("--dns wants IP or IP:PORT, not ", argv[i], CURL_EXIT_USAGE);
            }
            dns_add_server(ip, port);
            i += 1;
            continue;
        }
        if str_eq(a, "-h") || str_eq(a, "--help") {
            curl_usage();
            return 0;
        }
        if a[0] == '-' && a[1] != 0 {
            // single-letter flags, which may be combined: -iL
            var k = 1;
            while a[k] != 0 {
                let c = a[k];
                k += 1;
                if c == 'i' { curl_show_headers = true; }
                else if c == 'I' { curl_head_only = true; curl_show_headers = true; }
                else if c == 'L' { curl_follow = true; }
                else if c == 'v' { curl_verbose = true; }
                else if c == 'o' {
                    if a[k] != 0 { curl_out_path = a + k; }
                    else {
                        if i >= argc { return curl_usage(); }
                        curl_out_path = argv[i];
                        i += 1;
                    }
                    break;
                } else {
                    eprint("mgcurl: unknown option\n");
                    return curl_usage();
                }
            }
            continue;
        }
        if url_arg != null { return curl_usage(); }
        url_arg = a;
    }
    if url_arg == null { return curl_usage(); }

    // like curl, a URL without a scheme is http://
    var u: Url = undefined;
    var r: i64;
    if str_find(url_arg, "://") < 0 {
        var sb = StrBuf.new();
        sb.append_str("http://");
        sb.append_str(url_arg);
        r = url_parse(sb.str(), &u);
        sb.free();
    } else {
        r = url_parse(url_arg, &u);
    }
    if r < 0 { return curl_fail2("bad URL: ", url_error_text(r), CURL_EXIT_USAGE); }
    let sc = curl_check_scheme(&u);
    if sc != 0 { return sc; }

    var res: CurlResult = undefined;
    var redirects = 0;
    loop {
        curl_fetch(&u, &res);
        if !res.redirect { break; }
        if redirects >= CURL_MAX_REDIRECTS {
            var sb = StrBuf.new();
            sb.append_str("too many redirects (more than ");
            sb.append_int(CURL_MAX_REDIRECTS);
            sb.append_str(")");
            res.exit = curl_fail(sb.str(), CURL_EXIT_HTTP);
            sb.free();
            break;
        }
        redirects += 1;
        var next: Url = undefined;
        let rr = url_resolve(&u, &res.location[0], &next);
        if rr < 0 {
            res.exit = curl_fail2("bad redirect location: ", url_error_text(rr), CURL_EXIT_USAGE);
            break;
        }
        if curl_verbose {
            var text: [URL_TARGET_CAP + URL_HOST_CAP + 64]u8;
            let pre = "Following redirect to ";
            let pl = strlen(pre);
            mem_copy(&text[0], pre, pl);
            url_format(&next, &text[pl], URL_TARGET_CAP + URL_HOST_CAP + 32);
            curl_note(&text[0]);
        }
        let s2 = curl_check_scheme(&next);
        if s2 != 0 {
            res.exit = s2;
            break;
        }
        u = next;
    }
    if curl_out_fd >= 0 { os_close(curl_out_fd); }
    return res.exit;
}
