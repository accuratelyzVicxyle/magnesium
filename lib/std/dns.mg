// std/dns - resolve host names to IPv4 addresses (x86-64 macOS and Linux).
//
// dns_resolve(host, out, max) looks a name up the way the C library's
// resolver does, without the C library:
//   1. a dotted quad ("10.0.0.1") is returned as it is;
//   2. /etc/hosts;
//   3. the nameservers in /etc/resolv.conf, over UDP port 53, with the
//      `search`/`domain` list and the `ndots`, `timeout` and `attempts`
//      options. A reply with the TC (truncated) bit set is asked again over
//      TCP. There is no built-in fallback resolver: with no nameserver
//      configured the lookup fails with DNS_ERR_NO_SERVERS.
// Only A records (IPv4) are asked for; CNAME chains in the answer are
// followed. Every reply is treated as untrusted input: each read is checked
// against the packet length, compression pointers must point backwards
// (which rules out loops), and a reply is only accepted if it comes from the
// server that was asked, carries the random id of the query and repeats its
// question.
//
// Results: a count >= 1 of addresses (host byte order, like std/net), or one
// of the negative DNS_ERR_* codes below; dns_error_text names them.
import "std/net";
import "std/fs";
import "std/time";

const DNS_ERR_NAME = -1;        // not a valid host name
const DNS_ERR_NXDOMAIN = -2;    // the name does not exist
const DNS_ERR_NODATA = -3;      // the name exists but has no IPv4 address
const DNS_ERR_SERVFAIL = -4;    // the server failed to answer (rcode 2)
const DNS_ERR_REFUSED = -5;     // the server refused the query (rcode 5)
const DNS_ERR_RCODE = -6;       // another error code (FORMERR, NOTIMP, ...)
const DNS_ERR_TIMEOUT = -7;     // no reply in time
const DNS_ERR_TRUNCATED = -8;   // the reply was truncated and the TCP retry failed
const DNS_ERR_MALFORMED = -9;   // the reply could not be parsed
const DNS_ERR_MISMATCH = -10;   // not a reply to this query (id or question differ)
const DNS_ERR_NO_SERVERS = -11; // no nameserver configured
const DNS_ERR_NETWORK = -12;    // a socket could not be created or used
const DNS_ERR_SPACE = -13;      // an output buffer is too small

const DNS_TYPE_A = 1;
const DNS_TYPE_CNAME = 5;
const DNS_CLASS_IN = 1;
const DNS_PORT = 53;

const DNS_MAX_SERVERS = 4;
const DNS_MAX_SEARCH = 6;
const DNS_MAX_CNAMES = 16;      // longest CNAME chain followed
const DNS_NAME_CAP = 1040;      // a decoded name: 253 bytes, each possibly escaped as \DDD
const DNS_QUERY_CAP = 300;      // 12 header + 255 name + 4 + 2 for the TCP length
const DNS_UDP_CAP = 4096;

const DNS_EAGAIN = 35 * (OS_MACOS as i64) + 11 * (OS_LINUX as i64);

// ---------------------------------------------------------------- configuration

struct DnsConfig {
    servers: [DNS_MAX_SERVERS]u32,
    ports: [DNS_MAX_SERVERS]i64,
    nservers: i64,
    skipped: i64,                         // nameserver lines that were not IPv4 (IPv6) or over the limit
    search: [DNS_MAX_SEARCH][256]u8,
    nsearch: i64,
    ndots: i64,
    timeout_ms: i64,
    attempts: i64,
}

var dns_hosts_path: *u8 = "/etc/hosts";
var dns_resolv_path: *u8 = "/etc/resolv.conf";
var dns_fixed_servers: [DNS_MAX_SERVERS]u32;
var dns_fixed_ports: [DNS_MAX_SERVERS]i64;
var dns_fixed_n: i64;
var dns_fixed_timeout_ms: i64;
var dns_fixed_attempts: i64;
var dns_tcp_fallback = true;
var dns_source: [64]u8;               // what answered the last successful dns_resolve
var dns_id_counter: u64;

// Read hosts from `path` instead of /etc/hosts (null: no hosts file).
fn dns_set_hosts_file(path: *u8) { dns_hosts_path = path; }

// Read the configuration from `path` instead of /etc/resolv.conf.
fn dns_set_resolv_conf(path: *u8) { dns_resolv_path = path; }

// Ask this server (and others added the same way) instead of the nameservers
// of resolv.conf; `port` is normally DNS_PORT. False when the list is full.
fn dns_add_server(ip: u32, port: i64) bool {
    if dns_fixed_n >= DNS_MAX_SERVERS || port <= 0 || port > 65535 { return false; }
    dns_fixed_servers[dns_fixed_n] = ip;
    dns_fixed_ports[dns_fixed_n] = port;
    dns_fixed_n += 1;
    return true;
}

// Go back to the nameservers of resolv.conf.
fn dns_clear_servers() { dns_fixed_n = 0; }

// Override resolv.conf's `options timeout:` (per try, in milliseconds) and
// `attempts:`; 0 keeps the configured value.
fn dns_set_timeout(ms: i64, attempts: i64) {
    dns_fixed_timeout_ms = ms;
    dns_fixed_attempts = attempts;
}

// Retry truncated replies over TCP (the default) or report DNS_ERR_TRUNCATED.
fn dns_set_tcp_fallback(on: bool) { dns_tcp_fallback = on; }

// Where the last successful dns_resolve got its answer: "address literal",
// "/etc/hosts" (the path used) or "nameserver a.b.c.d:port".
fn dns_last_source() *u8 { return &dns_source[0]; }

fn dns_error_text(code: i64) *u8 {
    match code {
        DNS_ERR_NAME => { return "not a valid host name"; },
        DNS_ERR_NXDOMAIN => { return "no such host (NXDOMAIN)"; },
        DNS_ERR_NODATA => { return "the name has no IPv4 address"; },
        DNS_ERR_SERVFAIL => { return "the name server failed (SERVFAIL)"; },
        DNS_ERR_REFUSED => { return "the name server refused the query"; },
        DNS_ERR_RCODE => { return "the name server returned an error"; },
        DNS_ERR_TIMEOUT => { return "no reply from the name servers (timed out)"; },
        DNS_ERR_TRUNCATED => { return "the reply was truncated and could not be fetched over TCP"; },
        DNS_ERR_MALFORMED => { return "malformed reply from the name server"; },
        DNS_ERR_MISMATCH => { return "the reply does not match the query"; },
        DNS_ERR_NO_SERVERS => { return "no name server configured (no nameserver line in /etc/resolv.conf)"; },
        DNS_ERR_NETWORK => { return "network error while asking the name server"; },
        DNS_ERR_SPACE => { return "buffer too small"; },
        else => { },
    }
    if code >= 0 { return "success"; }
    return "unknown error";
}

// ---------------------------------------------------------------- small helpers

fn dns_lower(c: u8) u8 {
    if c >= 'A' && c <= 'Z' { return c + 32; }
    return c;
}

fn dns_get16(p: *u8, off: i64) i64 { return ((p[off] as i64) << 8) | p[off + 1] as i64; }

fn dns_put16(p: *u8, off: i64, v: i64) {
    p[off] = ((v >> 8) & 255) as u8;
    p[off + 1] = (v & 255) as u8;
}

fn dns_set_source(s: *u8) {
    var i = 0;
    while s[i] != 0 && i < 63 {
        dns_source[i] = s[i];
        i += 1;
    }
    dns_source[i] = 0;
}

fn dns_set_source_server(ip: u32, port: i64) {
    var buf: [64]u8;
    let pre = "nameserver ";
    var n = 0;
    while pre[n] != 0 { buf[n] = pre[n]; n += 1; }
    n += net_format_ipv4(ip, &buf[n]);
    buf[n] = ':';
    n += 1;
    var digits: [8]u8;
    var d = 0;
    var p = port;
    loop {
        digits[d] = (p % 10) as u8 + '0';
        d += 1;
        p /= 10;
        if p == 0 { break; }
    }
    while d > 0 { d -= 1; buf[n] = digits[d]; n += 1; }
    buf[n] = 0;
    dns_set_source(&buf[0]);
}

// 16 random bits from the kernel (getentropy on macOS, getrandom on Linux),
// with /dev/urandom and then the clock as fallbacks.
fn dns_random16() u16 {
    var b: [2]u8;
    var r: i64;
    if OS_MACOS { r = syscall(0x20001f4, &b, 2); }
    else if ARCH_AARCH64 { r = syscall(278, &b, 2, 0); }
    else { r = syscall(318, &b, 2, 0); }
    if r < 0 {
        let fd = sys_open("/dev/urandom", 0, 0);
        r = -1;
        if fd >= 0 {
            r = sys_read(fd, &b[0], 2);
            sys_close(fd);
        }
        if r != 2 {
            dns_id_counter += 0x9e3779b97f4a7c15;
            let x = (time_monotonic_ns() as u64 ^ dns_id_counter) * 0xbf58476d1ce4e5b9;
            b[0] = (x >> 40) as u8;
            b[1] = (x >> 48) as u8;
        }
    }
    return ((b[0] as u16) << 8) | b[1] as u16;
}

// ---------------------------------------------------------------- names

// Check a host name and write it lowercased, without a trailing dot, to
// `out` (`cap` bytes, 254 is always enough). Labels are 1 to 63 bytes of
// letters, digits, '-' and '_'; the whole name at most 253. Returns the
// length or DNS_ERR_NAME (DNS_ERR_SPACE if `out` is too small).
fn dns_normalize_name(name: *u8, out: *u8, cap: i64) i64 {
    var n = 0;
    var label = 0;
    var i = 0;
    while name[i] != 0 {
        let c = name[i];
        if c == '.' {
            if label == 0 { return DNS_ERR_NAME; }
            if name[i + 1] == 0 { break; }         // one trailing dot: an absolute name
            label = 0;
        } else {
            let ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
            if !ok { return DNS_ERR_NAME; }
            label += 1;
            if label > 63 { return DNS_ERR_NAME; }
        }
        if n >= 253 { return DNS_ERR_NAME; }
        if n + 1 >= cap { return DNS_ERR_SPACE; }
        out[n] = dns_lower(c);
        n += 1;
        i += 1;
    }
    if n == 0 { return DNS_ERR_NAME; }
    out[n] = 0;
    return n;
}

// Decode the (possibly compressed) name at offset `start` of a packet of
// `len` bytes into dotted, lowercased text in `out` (`cap` bytes;
// DNS_NAME_CAP is always enough). Bytes other than letters, digits, '-'
// and '_' inside a label are written as \DDD, so the text of a hostile name
// can never equal a valid host name it is not. `*next` receives the offset
// just after the name where it starts (after the first pointer, if any).
// Returns the text length (0 for the root), or DNS_ERR_MALFORMED for
// anything out of bounds, a pointer that does not point backwards (that is
// how loops are refused), an unknown label type, or a name over 255 bytes.
fn dns_read_name(pkt: *u8, len: i64, start: i64, out: *u8, cap: i64, next: *i64) i64 {
    var pos = start;
    var limit = start;        // a pointer must point before the bytes read so far
    var jumped = false;
    var wire = 1;             // the final zero byte
    var n = 0;
    loop {
        if pos < 0 || pos >= len { return DNS_ERR_MALFORMED; }
        let c = pkt[pos] as i64;
        if c == 0 {
            if !jumped { *next = pos + 1; }
            break;
        }
        if c & 0xc0 == 0xc0 {
            if pos + 1 >= len { return DNS_ERR_MALFORMED; }
            let target = ((c & 0x3f) << 8) | pkt[pos + 1] as i64;
            if !jumped {
                *next = pos + 2;
                jumped = true;
            }
            if target >= limit { return DNS_ERR_MALFORMED; }
            limit = target;
            pos = target;
            continue;
        }
        if c & 0xc0 != 0 { return DNS_ERR_MALFORMED; }   // 0x40 and 0x80: obsolete label types
        if pos + 1 + c > len { return DNS_ERR_MALFORMED; }
        wire += c + 1;
        if wire > 255 { return DNS_ERR_MALFORMED; }
        if n > 0 {
            if n + 1 >= cap { return DNS_ERR_SPACE; }
            out[n] = '.';
            n += 1;
        }
        for k in 0..c {
            let b = dns_lower(pkt[pos + 1 + k]);
            let plain = (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '-' || b == '_';
            if plain {
                if n + 1 >= cap { return DNS_ERR_SPACE; }
                out[n] = b;
                n += 1;
            } else {
                if n + 4 >= cap { return DNS_ERR_SPACE; }
                out[n] = '\\';
                out[n + 1] = b / 100 + '0';
                out[n + 2] = b / 10 % 10 + '0';
                out[n + 3] = b % 10 + '0';
                n += 4;
            }
        }
        pos += 1 + c;
    }
    if n >= cap { return DNS_ERR_SPACE; }
    out[n] = 0;
    return n;
}

// ---------------------------------------------------------------- queries

// Build a standard query (recursion desired, one question of type `qtype`,
// class IN) for `name` with id `id` into `buf`. Returns its length, or
// DNS_ERR_NAME / DNS_ERR_SPACE.
fn dns_build_query(buf: *u8, cap: i64, id: u16, name: *u8, qtype: i64) i64 {
    var norm: [256]u8;
    let nl = dns_normalize_name(name, &norm[0], 256);
    if nl < 0 { return nl; }
    let total = 12 + nl + 2 + 4;
    if total > cap { return DNS_ERR_SPACE; }
    mem_fill(buf, 0, 12);
    dns_put16(buf, 0, id as i64);
    buf[2] = 0x01;                // RD
    dns_put16(buf, 4, 1);         // QDCOUNT
    var w = 12;
    var i = 0;
    while i < nl {
        var j = i;
        while j < nl && norm[j] != '.' { j += 1; }
        buf[w] = (j - i) as u8;
        w += 1;
        mem_copy(buf + w, &norm[i], j - i);
        w += j - i;
        i = j + 1;
    }
    buf[w] = 0;
    w += 1;
    dns_put16(buf, w, qtype);
    dns_put16(buf, w + 2, DNS_CLASS_IN);
    return w + 4;
}

fn dns_rcode_error(rcode: i64) i64 {
    match rcode {
        2 => { return DNS_ERR_SERVFAIL; },
        3 => { return DNS_ERR_NXDOMAIN; },
        5 => { return DNS_ERR_REFUSED; },
        else => { },
    }
    return DNS_ERR_RCODE;
}

// One resource record's fixed part, read by dns_read_rr.
struct DnsRR { kind: i64, class: i64, rdata: i64, rdlen: i64, end: i64 }

// Read the record at `pos`: its owner name into `owner` and the rest into
// `rr`. DNS_ERR_MALFORMED if any of it lies outside the packet.
fn dns_read_rr(pkt: *u8, len: i64, pos: i64, owner: *u8, rr: *DnsRR) i64 {
    var p = 0;
    let r = dns_read_name(pkt, len, pos, owner, DNS_NAME_CAP, &p);
    if r < 0 { return r; }
    if p + 10 > len { return DNS_ERR_MALFORMED; }
    rr.kind = dns_get16(pkt, p);
    rr.class = dns_get16(pkt, p + 2);
    rr.rdlen = dns_get16(pkt, p + 8);
    rr.rdata = p + 10;
    rr.end = rr.rdata + rr.rdlen;
    if rr.end > len { return DNS_ERR_MALFORMED; }
    return 0;
}

// Parse a reply to the A query with id `id` for `name`. Stores up to `max`
// addresses of the name (after following CNAME records in the answer
// section) in `out` and returns how many there are (at most `max`), or:
// DNS_ERR_MISMATCH if it is not a reply to that query; DNS_ERR_TRUNCATED if
// the TC bit is set; DNS_ERR_NXDOMAIN, DNS_ERR_SERVFAIL, DNS_ERR_REFUSED or
// DNS_ERR_RCODE for an error code; DNS_ERR_NODATA if no A record is left;
// DNS_ERR_MALFORMED for a damaged packet or a CNAME chain longer than
// DNS_MAX_CNAMES (a CNAME loop).
fn dns_parse_reply(pkt: *u8, len: i64, id: u16, name: *u8, out: *u32, max: i64) i64 {
    if len < 12 { return DNS_ERR_MALFORMED; }
    if dns_get16(pkt, 0) != id as i64 { return DNS_ERR_MISMATCH; }
    let flags = dns_get16(pkt, 2);
    if flags & 0x8000 == 0 || (flags >> 11) & 15 != 0 { return DNS_ERR_MISMATCH; }  // QR, opcode QUERY
    let rcode = flags & 15;
    let qd = dns_get16(pkt, 4);
    let an = dns_get16(pkt, 6);

    var want: [256]u8;
    let wl = dns_normalize_name(name, &want[0], 256);
    if wl < 0 { return wl; }

    if qd != 1 {
        // some servers leave the question out of an error reply
        if qd == 0 && rcode != 0 { return dns_rcode_error(rcode); }
        return DNS_ERR_MISMATCH;
    }
    var owner: [DNS_NAME_CAP]u8;
    var pos = 0;
    let q = dns_read_name(pkt, len, 12, &owner[0], DNS_NAME_CAP, &pos);
    if q < 0 { return q; }
    if pos + 4 > len { return DNS_ERR_MALFORMED; }
    if !str_eq(&owner[0], &want[0]) || dns_get16(pkt, pos) != DNS_TYPE_A || dns_get16(pkt, pos + 2) != DNS_CLASS_IN {
        return DNS_ERR_MISMATCH;
    }
    if flags & 0x0200 != 0 { return DNS_ERR_TRUNCATED; }
    if rcode != 0 { return dns_rcode_error(rcode); }
    let answers = pos + 4;

    // follow the CNAME chain from the question's name
    var cur: [DNS_NAME_CAP]u8;
    mem_copy(&cur[0], &want[0], wl + 1);
    var target: [DNS_NAME_CAP]u8;
    var rr = DnsRR { };
    var hops = 0;
    loop {
        var found = false;
        var p = answers;
        for i in 0..an {
            let r = dns_read_rr(pkt, len, p, &owner[0], &rr);
            if r < 0 { return r; }
            if rr.kind == DNS_TYPE_CNAME && rr.class == DNS_CLASS_IN && str_eq(&owner[0], &cur[0]) {
                var after = 0;
                let t = dns_read_name(pkt, len, rr.rdata, &target[0], DNS_NAME_CAP, &after);
                if t < 0 { return t; }
                if after != rr.end || t == 0 { return DNS_ERR_MALFORMED; }
                found = true;
                break;
            }
            p = rr.end;
        }
        if !found { break; }
        hops += 1;
        if hops > DNS_MAX_CNAMES { return DNS_ERR_MALFORMED; }
        mem_copy(&cur[0], &target[0], strlen(&target[0]) + 1);
    }

    // the A records of the last name
    var count = 0;
    var p = answers;
    for i in 0..an {
        let r = dns_read_rr(pkt, len, p, &owner[0], &rr);
        if r < 0 { return r; }
        if rr.kind == DNS_TYPE_A && rr.class == DNS_CLASS_IN && str_eq(&owner[0], &cur[0]) {
            if rr.rdlen != 4 { return DNS_ERR_MALFORMED; }
            if count < max {
                let d = rr.rdata;
                out[count] = ((pkt[d] as u32) << 24) | ((pkt[d + 1] as u32) << 16) | ((pkt[d + 2] as u32) << 8) | pkt[d + 3] as u32;
                count += 1;
            }
        }
        p = rr.end;
    }
    if count == 0 { return DNS_ERR_NODATA; }
    return count;
}

// Ask one server over UDP and wait up to `timeout_ms` for the reply.
// Datagrams from other addresses and replies that do not match the query
// are ignored. Returns what dns_parse_reply returns, DNS_ERR_TIMEOUT or
// DNS_ERR_NETWORK.
fn dns_query_udp(server: u32, port: i64, timeout_ms: i64, name: *u8, out: *u32, max: i64) i64 {
    var q: [DNS_QUERY_CAP]u8;
    let id = dns_random16();
    let qlen = dns_build_query(&q[0], DNS_QUERY_CAP, id, name, DNS_TYPE_A);
    if qlen < 0 { return qlen; }
    let fd = net_udp_socket();
    if fd < 0 { return DNS_ERR_NETWORK; }
    defer net_close(fd);
    if net_sendto(fd, &q[0], qlen, server, port) != qlen { return DNS_ERR_NETWORK; }
    let deadline = time_monotonic_ns() + timeout_ms * 1000000;
    var buf: [DNS_UDP_CAP]u8;
    loop {
        let left = (deadline - time_monotonic_ns()) / 1000000;
        if left <= 0 { return DNS_ERR_TIMEOUT; }
        net_set_timeout_ms(fd, left);
        var from: u32 = 0;
        var from_port = 0;
        let n = net_recvfrom(fd, &buf[0], DNS_UDP_CAP, &from, &from_port);
        if n == -DNS_EAGAIN { return DNS_ERR_TIMEOUT; }
        if n < 0 { return DNS_ERR_NETWORK; }
        if from != server || from_port != port { continue; }
        let r = dns_parse_reply(&buf[0], n, id, name, out, max);
        if r != DNS_ERR_MISMATCH { return r; }
    }
    return DNS_ERR_TIMEOUT;
}

// Ask one server over TCP (for replies too large for UDP).
fn dns_query_tcp(server: u32, port: i64, timeout_ms: i64, name: *u8, out: *u32, max: i64) i64 {
    var q: [DNS_QUERY_CAP]u8;
    let id = dns_random16();
    let qlen = dns_build_query(&q[2], DNS_QUERY_CAP - 2, id, name, DNS_TYPE_A);
    if qlen < 0 { return qlen; }
    dns_put16(&q[0], 0, qlen);
    let fd = net_tcp_socket();
    if fd < 0 { return DNS_ERR_NETWORK; }
    defer net_close(fd);
    net_set_timeout_ms(fd, timeout_ms);
    let c = net_connect(fd, server, port);
    if c == -DNS_EAGAIN { return DNS_ERR_TIMEOUT; }
    if c < 0 { return DNS_ERR_NETWORK; }
    if net_send_all(fd, &q[0], qlen + 2) != qlen + 2 { return DNS_ERR_NETWORK; }
    var lenbuf: [2]u8;
    let got = net_recv_all(fd, &lenbuf[0], 2);
    if got == -DNS_EAGAIN { return DNS_ERR_TIMEOUT; }
    if got < 0 { return DNS_ERR_NETWORK; }
    if got != 2 { return DNS_ERR_MALFORMED; }
    let rlen = dns_get16(&lenbuf[0], 0);
    if rlen < 12 { return DNS_ERR_MALFORMED; }
    let buf: *u8 = alloc(rlen);
    defer free(buf);
    let n = net_recv_all(fd, buf, rlen);
    if n == -DNS_EAGAIN { return DNS_ERR_TIMEOUT; }
    if n < 0 { return DNS_ERR_NETWORK; }
    if n != rlen { return DNS_ERR_MALFORMED; }
    let r = dns_parse_reply(buf, n, id, name, out, max);
    if r == DNS_ERR_MISMATCH { return DNS_ERR_MALFORMED; }
    return r;
}

// Ask one server: UDP first, TCP when the UDP reply is truncated.
fn dns_query(server: u32, port: i64, timeout_ms: i64, name: *u8, out: *u32, max: i64) i64 {
    let r = dns_query_udp(server, port, timeout_ms, name, out, max);
    if r != DNS_ERR_TRUNCATED || !dns_tcp_fallback { return r; }
    let t = dns_query_tcp(server, port, timeout_ms, name, out, max);
    if t > 0 || t == DNS_ERR_NXDOMAIN || t == DNS_ERR_NODATA { return t; }
    return DNS_ERR_TRUNCATED;
}

// ---------------------------------------------------------------- configuration files

// The next whitespace-separated word of text[*pos..end) into `tok` (`cap`
// bytes). Returns its length, 0 at the end of the line, or -1 for a word
// that does not fit (it is skipped).
fn dns_token(text: *u8, end: i64, pos: *i64, tok: *u8, cap: i64) i64 {
    var i = *pos;
    while i < end && (text[i] == ' ' || text[i] == '\t' || text[i] == '\r') { i += 1; }
    let start = i;
    while i < end && text[i] != ' ' && text[i] != '\t' && text[i] != '\r' { i += 1; }
    *pos = i;
    let n = i - start;
    if n >= cap { return -1; }
    mem_copy(tok, text + start, n);
    tok[n] = 0;
    return n;
}

// The end of the line that starts at `start` (the offset of its '\n' or `len`).
fn dns_line_end(text: *u8, len: i64, start: i64) i64 {
    var i = start;
    while i < len && text[i] != '\n' { i += 1; }
    return i;
}

// A small decimal number after "name:" in an option, or -1.
fn dns_option_value(tok: *u8, prefix: *u8) i64 {
    let pl = strlen(prefix);
    if !mem_eq(tok, prefix, pl) { return -1; }
    var v = 0;
    var i = pl;
    if tok[i] == 0 { return -1; }
    while tok[i] != 0 {
        if tok[i] < '0' || tok[i] > '9' || v > 1000 { return -1; }
        v = v * 10 + (tok[i] - '0') as i64;
        i += 1;
    }
    return v;
}

// The defaults: no servers, no search list, ndots 1, 5 s per try, 2 tries.
fn dns_config_init(cfg: *DnsConfig) {
    mem_fill(cfg as *u8, 0, sizeof(DnsConfig));
    cfg.ndots = 1;
    cfg.timeout_ms = 5000;
    cfg.attempts = 2;
}

fn dns_search_add(cfg: *DnsConfig, dom: *u8) {
    if cfg.nsearch >= DNS_MAX_SEARCH { return; }
    if dns_normalize_name(dom, &cfg.search[cfg.nsearch][0], 256) > 0 { cfg.nsearch += 1; }
}

// Parse resolv.conf text into `cfg` (which dns_config_init has prepared):
// `nameserver` (IPv4 addresses, up to DNS_MAX_SERVERS; others are counted
// in `skipped`), `search` and `domain` (the last one wins), and `options`
// ndots:N, timeout:SECONDS and attempts:N. Comment lines start with # or ;.
// Unknown lines are ignored.
fn dns_parse_resolv_conf(text: *u8, len: i64, cfg: *DnsConfig) {
    var tok: [256]u8;
    var line = 0;
    while line < len {
        let end = dns_line_end(text, len, line);
        var pos = line;
        let kl = dns_token(text, end, &pos, &tok[0], 256);
        if kl > 0 && tok[0] != '#' && tok[0] != ';' {
            if str_eq(&tok[0], "nameserver") {
                if dns_token(text, end, &pos, &tok[0], 256) > 0 {
                    var ip: u32 = 0;
                    if net_parse_ipv4(&tok[0], &ip) && cfg.nservers < DNS_MAX_SERVERS {
                        cfg.servers[cfg.nservers] = ip;
                        cfg.ports[cfg.nservers] = DNS_PORT;
                        cfg.nservers += 1;
                    } else {
                        cfg.skipped += 1;
                    }
                }
            } else if str_eq(&tok[0], "search") || str_eq(&tok[0], "domain") {
                let only_one = str_eq(&tok[0], "domain");
                cfg.nsearch = 0;
                loop {
                    let n = dns_token(text, end, &pos, &tok[0], 256);
                    if n == 0 { break; }
                    if n < 0 { continue; }
                    if tok[0] == '#' || tok[0] == ';' { break; }
                    dns_search_add(cfg, &tok[0]);
                    if only_one { break; }
                }
            } else if str_eq(&tok[0], "options") {
                loop {
                    let n = dns_token(text, end, &pos, &tok[0], 256);
                    if n == 0 { break; }
                    if n < 0 { continue; }
                    var v = dns_option_value(&tok[0], "ndots:");
                    if v >= 0 { if v > 15 { v = 15; } cfg.ndots = v; }
                    v = dns_option_value(&tok[0], "timeout:");
                    if v >= 0 { if v < 1 { v = 1; } if v > 30 { v = 30; } cfg.timeout_ms = v * 1000; }
                    v = dns_option_value(&tok[0], "attempts:");
                    if v >= 0 { if v < 1 { v = 1; } if v > 5 { v = 5; } cfg.attempts = v; }
                }
            }
        }
        line = end + 1;
    }
}

// The configuration dns_resolve uses: resolv.conf (or the file given to
// dns_set_resolv_conf), with the servers and timeouts set by
// dns_add_server and dns_set_timeout taking precedence. A missing file
// gives the defaults with no servers.
fn dns_load_config(cfg: *DnsConfig) {
    dns_config_init(cfg);
    if dns_resolv_path != null {
        var len = 0;
        let text = read_file(dns_resolv_path, &len);
        if text != null {
            dns_parse_resolv_conf(text, len, cfg);
            free(text);
        }
    }
    if dns_fixed_n > 0 {
        for i in 0..dns_fixed_n {
            cfg.servers[i] = dns_fixed_servers[i];
            cfg.ports[i] = dns_fixed_ports[i];
        }
        cfg.nservers = dns_fixed_n;
    }
    if dns_fixed_timeout_ms > 0 { cfg.timeout_ms = dns_fixed_timeout_ms; }
    if dns_fixed_attempts > 0 { cfg.attempts = dns_fixed_attempts; }
}

// Look `host` up in hosts-file text ("address name aliases...", # starts a
// comment). Names compare without regard to case or a trailing dot. Stores
// the IPv4 addresses of every matching line (up to `max`, without
// repeats) and returns how many; IPv6 lines are skipped. DNS_ERR_NAME if
// `host` is not a valid name.
fn dns_hosts_lookup(text: *u8, len: i64, host: *u8, out: *u32, max: i64) i64 {
    var want: [256]u8;
    if dns_normalize_name(host, &want[0], 256) < 0 { return DNS_ERR_NAME; }
    var tok: [256]u8;
    var norm: [256]u8;
    var count = 0;
    var line = 0;
    while line < len {
        var end = dns_line_end(text, len, line);
        let next = end + 1;
        var k = line;
        while k < end && text[k] != '#' { k += 1; }
        end = k;
        var pos = line;
        var ip: u32 = 0;
        if dns_token(text, end, &pos, &tok[0], 256) > 0 && net_parse_ipv4(&tok[0], &ip) {
            loop {
                let n = dns_token(text, end, &pos, &tok[0], 256);
                if n == 0 { break; }
                if n < 0 { continue; }
                if dns_normalize_name(&tok[0], &norm[0], 256) > 0 && str_eq(&norm[0], &want[0]) {
                    var seen = false;
                    for j in 0..count { if out[j] == ip { seen = true; } }
                    if !seen && count < max {
                        out[count] = ip;
                        count += 1;
                    }
                    break;
                }
            }
        }
        line = next;
    }
    return count;
}

// ---------------------------------------------------------------- resolving

// Ask the configured servers about one fully qualified name: every server
// in turn, `attempts` rounds. An answer (addresses, NXDOMAIN or NODATA)
// ends the search; a timeout or a server error moves on to the next server.
fn dns_query_servers(cfg: *DnsConfig, name: *u8, out: *u32, max: i64) i64 {
    var last = DNS_ERR_TIMEOUT;
    for attempt in 0..cfg.attempts {
        for s in 0..cfg.nservers {
            let r = dns_query(cfg.servers[s], cfg.ports[s], cfg.timeout_ms, name, out, max);
            if r > 0 { dns_set_source_server(cfg.servers[s], cfg.ports[s]); }
            if r > 0 || r == DNS_ERR_NXDOMAIN || r == DNS_ERR_NODATA || r == DNS_ERR_NAME { return r; }
            last = r;
        }
    }
    return last;
}

// Resolve `host` to up to `max` IPv4 addresses (host byte order) in `out`.
// Returns how many were stored (>= 1) or a negative DNS_ERR_* code; see the
// top of this file for the order of the sources. The configuration comes
// from dns_load_config.
fn dns_resolve(host: *u8, out: *u32, max: i64) i64 {
    var cfg: DnsConfig = undefined;
    dns_load_config(&cfg);
    return dns_resolve_with(&cfg, host, out, max);
}

// dns_resolve with a configuration of your own (dns_config_init, then
// dns_parse_resolv_conf or filling in the fields), instead of the one from
// resolv.conf. The hosts file is still the one dns_set_hosts_file chose.
fn dns_resolve_with(cfg: *DnsConfig, host: *u8, out: *u32, max: i64) i64 {
    if max < 1 { return DNS_ERR_SPACE; }
    var ip: u32 = 0;
    if net_parse_ipv4(host, &ip) {
        out[0] = ip;
        dns_set_source("address literal");
        return 1;
    }
    var norm: [256]u8;
    let nl = dns_normalize_name(host, &norm[0], 256);
    if nl < 0 { return nl; }
    let absolute = host[strlen(host) - 1] == '.';

    if dns_hosts_path != null {
        var hlen = 0;
        let text = read_file(dns_hosts_path, &hlen);
        if text != null {
            let c = dns_hosts_lookup(text, hlen, &norm[0], out, max);
            free(text);
            if c > 0 {
                dns_set_source(dns_hosts_path);
                return c;
            }
        }
    }
    if cfg.nservers <= 0 { return DNS_ERR_NO_SERVERS; }

    var dots = 0;
    for i in 0..nl { if norm[i] == '.' { dots += 1; } }
    // the name as given first when it has enough dots, else the search list first
    let bare_first = absolute || dots >= cfg.ndots;
    var bare_err = 0;
    if bare_first {
        let r = dns_query_servers(cfg, &norm[0], out, max);
        if r > 0 || absolute { return r; }
        if r != DNS_ERR_NXDOMAIN && r != DNS_ERR_NODATA { return r; }
        bare_err = r;
    }
    var cand: [512]u8;
    for s in 0..cfg.nsearch {
        let dom = &cfg.search[s][0];
        let dl = strlen(dom);
        if nl + 1 + dl > 253 { continue; }
        mem_copy(&cand[0], &norm[0], nl);
        cand[nl] = '.';
        mem_copy(&cand[nl + 1], dom, dl + 1);
        let r = dns_query_servers(cfg, &cand[0], out, max);
        if r > 0 { return r; }
        if r != DNS_ERR_NXDOMAIN && r != DNS_ERR_NODATA {
            if bare_err != 0 { return bare_err; }
            return r;
        }
    }
    if bare_first { return bare_err; }
    return dns_query_servers(cfg, &norm[0], out, max);
}

// The first address of `host`, or false (use dns_resolve for the reason).
fn dns_resolve1(host: *u8, out: *u32) bool {
    var addrs: [1]u32;
    if dns_resolve(host, &addrs[0], 1) < 1 { return false; }
    *out = addrs[0];
    return true;
}
