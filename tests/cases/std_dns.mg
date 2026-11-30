// std/dns and std/url, offline: the query builder, the reply parser on
// hand-built packets (compression, CNAME chains, loops, truncation, error
// codes, random damage), hosts and resolv.conf text, then whole lookups
// against a small DNS server in a child process on 127.0.0.1 (UDP and TCP);
// then URL parsing, relative references, HTTP header helpers and the chunked
// decoder. Nothing here uses the network or the system's configuration.
import "std/dns";
import "std/url";
import "std/os";
import "std/rand";
import "std/str";

fn show_ip(ip: u32) {
    var b: [16]u8;
    net_format_ipv4(ip, &b[0]);
    print(&b[0]);
}

fn show_result(what: *u8, r: i64, addrs: *u32) {
    print(what, ": ");
    if r < 0 {
        println(dns_error_text(r));
        return;
    }
    for i in 0..r {
        if i > 0 { print(" "); }
        show_ip(addrs[i]);
    }
    println("");
}

fn check(what: *u8, ok: bool) { println(what, ": ", ok); }

// ---------------------------------------------------------------- building packets

struct Pkt { b: [2048]u8, n: i64 }

fn Pkt.put8(self: *Pkt, v: i64) {
    self.b[self.n] = (v & 255) as u8;
    self.n += 1;
}
fn Pkt.put16(self: *Pkt, v: i64) {
    self.put8(v >> 8);
    self.put8(v);
}
fn Pkt.put32(self: *Pkt, v: i64) {
    self.put16(v >> 16);
    self.put16(v);
}
// labels of a dotted name, without the final zero
fn Pkt.labels(self: *Pkt, s: *u8) {
    var i = 0;
    while s[i] != 0 {
        var j = i;
        while s[j] != 0 && s[j] != '.' { j += 1; }
        self.put8(j - i);
        for k in i..j { self.put8(s[k] as i64); }
        i = j;
        if s[i] == '.' { i += 1; }
    }
}
fn Pkt.name(self: *Pkt, s: *u8) {
    self.labels(s);
    self.put8(0);
}
fn Pkt.ptr(self: *Pkt, off: i64) { self.put16(0xc000 | off); }
fn Pkt.header(self: *Pkt, id: i64, flags: i64, qd: i64, an: i64) {
    self.n = 0;
    self.put16(id);
    self.put16(flags);
    self.put16(qd);
    self.put16(an);
    self.put16(0);
    self.put16(0);
}
fn Pkt.question(self: *Pkt, name: *u8) {
    self.name(name);
    self.put16(DNS_TYPE_A);
    self.put16(DNS_CLASS_IN);
}
// type, class IN, TTL and rdlength, after the owner name
fn Pkt.rr(self: *Pkt, kind: i64, rdlen: i64) {
    self.put16(kind);
    self.put16(DNS_CLASS_IN);
    self.put32(300);
    self.put16(rdlen);
}
fn Pkt.a(self: *Pkt, ip: u32) {
    self.rr(DNS_TYPE_A, 4);
    self.put32(ip as i64);
}

const ID = 0x4d47;
const OK_FLAGS = 0x8180;   // a response, recursion desired and available, no error

fn parse(p: *Pkt, name: *u8, out: *u32, max: i64) i64 {
    return dns_parse_reply(&p.b[0], p.n, ID as u16, name, out, max);
}

fn parse_show(what: *u8, p: *Pkt, name: *u8) {
    var addrs: [8]u32;
    show_result(what, parse(p, name, &addrs[0], 8), &addrs[0]);
}

// a reply for www.example.com: CNAME edge.cdn.net, CNAME e1.cdn.net, with
// three addresses for e1.cdn.net (two of them before the CNAME that leads
// there) and one unrelated record, compressed throughout
fn build_chain(p: *Pkt) {
    p.header(ID, OK_FLAGS, 1, 6);
    p.question("www.example.com");          // the name is at 12
    p.ptr(12);                              // www.example.com CNAME edge.cdn.net
    p.rr(DNS_TYPE_CNAME, 14);
    let edge = p.n;
    p.name("edge.cdn.net");
    p.ptr(edge + 5);                        // cdn.net A 192.0.2.99: not part of the chain
    p.a(net_ipv4(192, 0, 2, 99));
    let e1 = p.n;                           // e1.cdn.net: a label, then a pointer to cdn.net
    p.put8(2);
    p.put8('e' as i64);
    p.put8('1' as i64);
    p.ptr(edge + 5);
    p.a(net_ipv4(198, 51, 100, 1));
    p.ptr(e1);
    p.a(net_ipv4(198, 51, 100, 2));
    p.ptr(edge);                            // edge.cdn.net CNAME e1.cdn.net, as a pointer
    p.rr(DNS_TYPE_CNAME, 2);
    p.ptr(e1);
    p.ptr(e1);
    p.a(net_ipv4(198, 51, 100, 3));
}

fn test_builder() {
    var q: [512]u8;
    let n = dns_build_query(&q[0], 512, 0xbeef, "Www.Example.COM.", DNS_TYPE_A);
    print("query (", n, " bytes):");
    for i in 0..n {
        var h: [3]u8;
        let v = q[i] as i64;
        h[0] = "0123456789abcdef"[v >> 4];
        h[1] = "0123456789abcdef"[v & 15];
        h[2] = 0;
        print(" ", &h[0]);
    }
    println("");
    check("query too small for its buffer", dns_build_query(&q[0], 20, 1, "example.com", DNS_TYPE_A) == DNS_ERR_SPACE);
    var long: [300]u8;
    for i in 0..299 { long[i] = 'a'; }
    long[299] = 0;
    long[63] = '.';
    let bad = ["", ".", "a..b", "a b", "ex@mple.com", "a.b..", "\x01x", &long[0]];
    var all_bad = true;
    for b in bad { if dns_build_query(&q[0], 512, 1, b, DNS_TYPE_A) != DNS_ERR_NAME { all_bad = false; println("accepted: ", b); } }
    check("invalid names rejected", all_bad);
    long[64] = 0;                  // 63 a's, a dot: one label of 63 is fine
    check("63-byte label accepted", dns_build_query(&q[0], 512, 1, &long[0], DNS_TYPE_A) > 0);
    long[63] = 'a';                // 64 a's: too long
    check("64-byte label rejected", dns_build_query(&q[0], 512, 1, &long[0], DNS_TYPE_A) == DNS_ERR_NAME);
    // 253 characters is the longest name
    for i in 0..253 { long[i] = 'a'; if i % 50 == 49 { long[i] = '.'; } }
    long[253] = 0;
    check("253-byte name accepted", dns_build_query(&q[0], 512, 1, &long[0], DNS_TYPE_A) == 12 + 255 + 4);
    long[253] = 'b';
    long[254] = 0;
    check("254-byte name rejected", dns_build_query(&q[0], 512, 1, &long[0], DNS_TYPE_A) == DNS_ERR_NAME);
}

fn test_names() {
    var p = Pkt { };
    var out: [DNS_NAME_CAP]u8;
    var next = 0;
    p.header(ID, OK_FLAGS, 1, 0);
    p.name("A.b-C_d.example");
    let r = dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next);
    println("name: ", &out[0], " (", r, " bytes, next at ", next, ")");
    // a label holding a dot, a space and a backslash is escaped
    p.n = 12;
    p.put8(9);
    for c in "www.ex \\m" as []u8 { p.put8(c as i64); }
    p.name("com");
    dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next);
    println("escaped: ", &out[0]);
    // the root
    p.n = 12;
    p.put8(0);
    println("root: ", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next), " bytes, next at ", next);
    // a pointer to itself, a forward pointer, two pointers to each other
    p.n = 12;
    p.ptr(12);
    check("pointer to itself", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    p.n = 12;
    p.ptr(14);
    p.name("x");
    check("forward pointer", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    p.n = 12;
    p.ptr(14);                    // 12 -> 14
    p.ptr(12);                    // 14 -> 12
    check("pointer loop from 14", dns_read_name(&p.b[0], p.n, 14, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    p.n = 12;
    p.labels("a");
    p.ptr(12);                    // a.a.a.a... through a pointer back to its own start
    check("label then pointer back to itself", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    p.n = 12;
    p.ptr(0x3fff);
    check("pointer past the end", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    p.n = 12;
    p.put8(0x41);
    p.put8(0);
    check("label type 0x40", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    p.n = 12;
    p.put8(5);
    p.put8('a' as i64);
    check("label past the end", dns_read_name(&p.b[0], p.n, 12, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    // longer than 255 bytes in all, using legal backward pointers
    p.n = 12;
    var prev = -1;
    for k in 0..5 {
        let here = p.n;
        p.put8(60);
        for j in 0..60 { p.put8('a' as i64 + k); }
        if prev < 0 { p.put8(0); } else { p.ptr(prev); }
        prev = here;
    }
    check("name over 255 bytes", dns_read_name(&p.b[0], p.n, prev, &out[0], DNS_NAME_CAP, &next) == DNS_ERR_MALFORMED);
    check("4 labels of 60 are fine", dns_read_name(&p.b[0], p.n, prev - 63, &out[0], DNS_NAME_CAP, &next) == 243);
    check("small output buffer", dns_read_name(&p.b[0], p.n, prev - 63, &out[0], 10, &next) == DNS_ERR_SPACE);
}

fn test_replies() {
    var p = Pkt { };
    var addrs: [8]u32;

    p.header(ID, OK_FLAGS, 1, 1);
    p.question("example.com");
    p.ptr(12);
    p.a(net_ipv4(93, 184, 216, 34));
    parse_show("one A record", &p, "example.com");
    parse_show("asked with other case and a dot", &p, "EXAMPLE.Com.");
    parse_show("asked for another name", &p, "example.org");
    let full = p.n;

    // every shorter packet is rejected
    var all = true;
    for cut in 0..full {
        let r = dns_parse_reply(&p.b[0], cut, ID as u16, "example.com", &addrs[0], 8);
        if r != DNS_ERR_MALFORMED { all = false; println("cut at ", cut, ": ", r); }
    }
    check("all truncated packets malformed", all);

    p.b[0] = 0x99;
    parse_show("wrong id", &p, "example.com");
    p.b[0] = (ID >> 8) as u8;
    p.b[2] = 0x01;
    parse_show("a query, not a reply", &p, "example.com");
    p.b[2] = 0x81 | 0x02;
    parse_show("TC bit", &p, "example.com");
    p.b[2] = 0x81;
    for rc in [1, 2, 3, 4, 5] {
        p.b[3] = 0x80 | rc as u8;
        var label: [16]u8;
        label[0] = 'r'; label[1] = 'c'; label[2] = 'o'; label[3] = 'd'; label[4] = 'e'; label[5] = ' ';
        label[6] = rc as u8 + '0';
        label[7] = 0;
        parse_show(&label[0], &p, "example.com");
    }
    p.b[3] = 0x80;
    p.b[full - 5] = 5;            // rdlength 5 with 4 bytes left: past the end
    parse_show("rdlength past the end", &p, "example.com");

    p.header(ID, 0x8182, 0, 0);
    parse_show("SERVFAIL without a question", &p, "example.com");
    p.header(ID, OK_FLAGS, 0, 0);
    parse_show("no question, no error", &p, "example.com");
    p.header(ID, OK_FLAGS, 2, 0);
    p.question("example.com");
    p.question("example.com");
    parse_show("two questions", &p, "example.com");

    p.header(ID, OK_FLAGS, 1, 0);
    p.question("example.com");
    p.n -= 4;
    p.put16(28);                  // AAAA
    p.put16(DNS_CLASS_IN);
    parse_show("question of another type", &p, "example.com");

    p.header(ID, 0x8183, 1, 0);
    p.question("nope.example");
    parse_show("NXDOMAIN", &p, "nope.example");
    p.header(ID, OK_FLAGS, 1, 0);
    p.question("v6only.example");
    parse_show("no answers", &p, "v6only.example");

    // several addresses; max limits how many are stored
    p.header(ID, OK_FLAGS, 1, 3);
    p.question("multi.example");
    for k in 1..4 {
        p.ptr(12);
        p.a(net_ipv4(10, 0, 0, k));
    }
    parse_show("three A records", &p, "multi.example");
    var two: [2]u32;
    show_result("with max 2", parse(&p, "multi.example", &two[0], 2), &two[0]);

    // an uncompressed owner in other case still matches
    p.header(ID, OK_FLAGS, 1, 1);
    p.question("case.example");
    p.name("CASE.Example");
    p.a(net_ipv4(10, 1, 1, 1));
    parse_show("owner in capitals", &p, "case.example");
    // an A record of the wrong size
    p.header(ID, OK_FLAGS, 1, 1);
    p.question("size.example");
    p.ptr(12);
    p.rr(DNS_TYPE_A, 3);
    p.put8(1); p.put8(2); p.put8(3);
    parse_show("A record of 3 bytes", &p, "size.example");
    // a one-label name holding a dot must not pass for two labels
    p.header(ID, OK_FLAGS, 1, 1);
    p.question("www.example");
    p.put8(11);
    for c in "www.example" as []u8 { p.put8(c as i64); }
    p.put8(0);
    p.a(net_ipv4(6, 6, 6, 6));
    parse_show("label with a dot in it", &p, "www.example");

    // CNAME chains
    build_chain(&p);
    parse_show("CNAME chain", &p, "www.example.com");
    var first: [1]u32;
    show_result("CNAME chain, max 1", parse(&p, "www.example.com", &first[0], 1), &first[0]);
    let chain_len = p.n;
    var chain = Pkt { };
    chain = p;

    p.header(ID, OK_FLAGS, 1, 1);
    p.question("alias.example");
    p.ptr(12);
    p.rr(DNS_TYPE_CNAME, 2);
    p.ptr(p.n + 2);               // a pointer forward, past itself
    parse_show("CNAME pointing forward", &p, "alias.example");

    p.header(ID, OK_FLAGS, 1, 2);
    p.question("a.loop");
    p.ptr(12);                    // a.loop CNAME b.loop
    p.rr(DNS_TYPE_CNAME, 8);
    let b = p.n;
    p.name("b.loop");
    p.ptr(b);                     // b.loop CNAME a.loop
    p.rr(DNS_TYPE_CNAME, 2);
    p.ptr(12);
    parse_show("CNAME loop", &p, "a.loop");

    p.header(ID, OK_FLAGS, 1, 1);
    p.question("only.cname");
    p.ptr(12);
    p.rr(DNS_TYPE_CNAME, 9);
    p.name("x.target");
    p.b[p.n - 11] = 10;           // rdlength: 10 bytes of name
    parse_show("CNAME without an address", &p, "only.cname");
    p.b[p.n - 11] = 11;           // one byte longer than the name
    p.put8(0);
    parse_show("CNAME with extra bytes", &p, "only.cname");

    // random damage to the chain reply must never crash or invent results
    var rng = Rng.new(53);
    var valid = true;
    var answered = 0;
    let runs = 20000;
    for run in 0..runs {
        p = chain;
        let flips = 1 + rng.below(4) as i64;
        for f in 0..flips {
            let at = rng.below(chain_len as u64) as i64;
            p.b[at] = rng.next() as u8;
        }
        var len = chain_len;
        if rng.below(4) == 0 { len = rng.below(chain_len as u64 + 1) as i64; }
        var got: [8]u32;
        let r = dns_parse_reply(&p.b[0], len, ID as u16, "www.example.com", &got[0], 8);
        if r > 8 || r == 0 || r < DNS_ERR_SPACE { valid = false; }
        if r > 0 { answered += 1; }
    }
    println("fuzz: ", runs, " damaged replies, results valid: ", valid, ", still answered: ", answered);
}

fn test_files() {
    let hosts = "# comment line\n127.0.0.1\tlocalhost\n::1 localhost ip6-localhost\n10.0.0.5  build  Build.Lan. # trailing comment\n10.0.0.6 build.lan\n10.0.0.5 build.lan\nbogus line here\n192.168.1.20 printer\n";
    var addrs: [8]u32;
    let n = strlen(hosts);
    show_result("hosts localhost", dns_hosts_lookup(hosts, n, "localhost", &addrs[0], 8), &addrs[0]);
    show_result("hosts BUILD.lan", dns_hosts_lookup(hosts, n, "BUILD.lan", &addrs[0], 8), &addrs[0]);
    show_result("hosts printer.", dns_hosts_lookup(hosts, n, "printer.", &addrs[0], 8), &addrs[0]);
    println("hosts ip6-localhost: ", dns_hosts_lookup(hosts, n, "ip6-localhost", &addrs[0], 8));
    println("hosts comment: ", dns_hosts_lookup(hosts, n, "trailing", &addrs[0], 8));
    println("hosts missing: ", dns_hosts_lookup(hosts, n, "nothere", &addrs[0], 8));
    println("hosts last line without newline: ", dns_hosts_lookup("1.2.3.4 tail", 12, "tail", &addrs[0], 8));

    var cfg: DnsConfig = undefined;
    dns_config_init(&cfg);
    let conf = "# generated\n; also a comment\ndomain old.example\nsearch corp.example lab.example\nnameserver 10.0.0.53\nnameserver fe80::1%en0\nnameserver 10.0.0.54 # second\noptions ndots:2 timeout:3 attempts:9 rotate\nnameserver 10.0.0.55\nnameserver 10.0.0.56\nnameserver 10.0.0.57\nsortlist 10.0.0.0\n";
    dns_parse_resolv_conf(conf, strlen(conf), &cfg);
    print("resolv.conf: ", cfg.nservers, " servers:");
    for i in 0..cfg.nservers { print(" "); show_ip(cfg.servers[i]); print(":", cfg.ports[i]); }
    println(", skipped ", cfg.skipped);
    print("search:");
    for i in 0..cfg.nsearch { print(" ", &cfg.search[i][0]); }
    println("; ndots ", cfg.ndots, ", timeout ", cfg.timeout_ms, " ms, attempts ", cfg.attempts);
    dns_config_init(&cfg);
    dns_parse_resolv_conf("", 0, &cfg);
    println("empty resolv.conf: ", cfg.nservers, " servers, ndots ", cfg.ndots, ", timeout ", cfg.timeout_ms, ", attempts ", cfg.attempts);
}

// ---------------------------------------------------------------- a DNS server in a child process

// One reply: the question copied from the query, then `count` A records.
fn make_reply(p: *Pkt, q: *u8, qlen: i64, flags: i64, ips: *u32, count: i64) {
    p.n = 0;
    for i in 0..qlen { p.put8(q[i] as i64); }
    dns_put16(&p.b[0], 2, flags);
    dns_put16(&p.b[0], 6, count);
    for i in 0..count {
        p.ptr(12);
        p.a(ips[i]);
    }
}

fn serve(udp: i64, tcp: i64) {
    net_set_timeout_ms(udp, 10000);
    var q: [512]u8;
    var p = Pkt { };
    var name: [DNS_NAME_CAP]u8;
    var ips: [2]u32;
    loop {
        var from: u32 = 0;
        var fport = 0;
        let n = net_recvfrom(udp, &q[0], 512, &from, &fport);
        if n < 12 { sys_exit(3); }
        var next = 0;
        if dns_read_name(&q[0], n, 12, &name[0], DNS_NAME_CAP, &next) < 0 { continue; }
        let qlen = next + 4;
        let s = &name[0];
        if str_eq(s, "quit.test") { sys_exit(0); }
        if str_eq(s, "loop.test") {
            ips[0] = net_ipv4(10, 9, 8, 7);
            // first a reply with the wrong id, a reply from another port, and a
            // reply to another question; the client must ignore all three
            make_reply(&p, &q[0], qlen, 0x8180, &ips[0], 1);
            p.b[1] ^= 0x55;
            net_sendto(udp, &p.b[0], p.n, from, fport);
            make_reply(&p, &q[0], qlen, 0x8180, &ips[0], 1);
            let other = net_udp_socket();
            net_sendto(other, &p.b[0], p.n, from, fport);
            net_close(other);
            p.b[13] = 'X';
            net_sendto(udp, &p.b[0], p.n, from, fport);
            ips[0] = net_ipv4(10, 9, 8, 7);
            make_reply(&p, &q[0], qlen, 0x8180, &ips[0], 1);
            net_sendto(udp, &p.b[0], p.n, from, fport);
        } else if str_eq(s, "loop2.test") {
            ips[0] = net_ipv4(10, 9, 8, 8);
            make_reply(&p, &q[0], qlen, 0x8180, &ips[0], 1);
            net_sendto(udp, &p.b[0], p.n, from, fport);
        } else if str_eq(s, "trunc.test") || str_eq(s, "trunc-only.test") {
            make_reply(&p, &q[0], qlen, 0x8380, &ips[0], 0);      // TC set, no answers
            net_sendto(udp, &p.b[0], p.n, from, fport);
            if str_eq(s, "trunc.test") {
                // the client asks again over TCP
                let c = net_accept(tcp, null, null);
                var lb: [2]u8;
                net_recv_all(c, &lb[0], 2);
                let tl = dns_get16(&lb[0], 0);
                var tq: [512]u8;
                net_recv_all(c, &tq[0], tl);
                ips[0] = net_ipv4(10, 0, 0, 1);
                ips[1] = net_ipv4(10, 0, 0, 2);
                make_reply(&p, &tq[0], tl, 0x8180, &ips[0], 2);
                dns_put16(&lb[0], 0, p.n);
                net_send_all(c, &lb[0], 2);
                net_send_all(c, &p.b[0], p.n);
                net_close(c);
            }
        } else if str_eq(s, "printer.corp.test") {
            ips[0] = net_ipv4(10, 1, 1, 1);
            make_reply(&p, &q[0], qlen, 0x8180, &ips[0], 1);
            net_sendto(udp, &p.b[0], p.n, from, fport);
        } else if str_eq(s, "a.b") {
            ips[0] = net_ipv4(10, 2, 2, 2);
            make_reply(&p, &q[0], qlen, 0x8180, &ips[0], 1);
            net_sendto(udp, &p.b[0], p.n, from, fport);
        } else if str_eq(s, "refused.test") {
            make_reply(&p, &q[0], qlen, 0x8185, &ips[0], 0);
            net_sendto(udp, &p.b[0], p.n, from, fport);
        } else {
            make_reply(&p, &q[0], qlen, 0x8183, &ips[0], 0);      // NXDOMAIN
            net_sendto(udp, &p.b[0], p.n, from, fport);
        }
    }
}

fn test_lookups() {
    var addrs: [8]u32;
    dns_set_hosts_file(null);
    dns_set_resolv_conf(null);

    show_result("literal", dns_resolve("192.0.2.7", &addrs[0], 8), &addrs[0]);
    println("  from ", dns_last_source());
    show_result("bad name", dns_resolve("not a name", &addrs[0], 8), &addrs[0]);
    show_result("no servers", dns_resolve("example.com", &addrs[0], 8), &addrs[0]);
    show_result("no room", dns_resolve("192.0.2.7", &addrs[0], 0), &addrs[0]);
    dns_set_hosts_file("/nonexistent/hosts");
    show_result("missing hosts file", dns_resolve("example.com", &addrs[0], 8), &addrs[0]);
    dns_set_hosts_file(null);

    // a UDP port and the same TCP port, and a UDP port that never answers
    var udp = -1;
    var tcp = -1;
    var port = 0;
    for attempt in 0..20 {
        udp = net_udp_bind(NET_INADDR_LOOPBACK, 0);
        net_local_addr(udp, null, &port);
        tcp = net_tcp_listen(NET_INADDR_LOOPBACK, port, 4);
        if tcp >= 0 { break; }
        net_close(udp);
    }
    check("server sockets", udp >= 0 && tcp >= 0);
    let silent = net_udp_bind(NET_INADDR_LOOPBACK, 0);
    var silent_port = 0;
    net_local_addr(silent, null, &silent_port);

    let child = os_fork();
    if child == 0 {
        serve(udp, tcp);
        sys_exit(4);
    }
    net_close(udp);
    net_close(tcp);

    var cfg: DnsConfig = undefined;
    dns_config_init(&cfg);
    cfg.servers[0] = NET_INADDR_LOOPBACK;
    cfg.ports[0] = port;
    cfg.nservers = 1;
    cfg.timeout_ms = 3000;
    cfg.attempts = 1;
    show_result("loop.test, after three bogus replies", dns_resolve_with(&cfg, "loop.test", &addrs[0], 8), &addrs[0]);
    check("  from the test server", str_starts_with(dns_last_source(), "nameserver 127.0.0.1:"));
    show_result("trunc.test, over TCP", dns_resolve_with(&cfg, "trunc.test", &addrs[0], 8), &addrs[0]);
    dns_set_tcp_fallback(false);
    show_result("trunc-only.test, no TCP", dns_resolve_with(&cfg, "trunc-only.test", &addrs[0], 8), &addrs[0]);
    dns_set_tcp_fallback(true);
    show_result("nx.test", dns_resolve_with(&cfg, "nx.test", &addrs[0], 8), &addrs[0]);
    show_result("refused.test", dns_resolve_with(&cfg, "refused.test", &addrs[0], 8), &addrs[0]);

    // the search list: "printer" has fewer dots than ndots, so the search
    // domain comes first; "a.b" is not found in it and is then asked as is
    let conf = "search corp.test\noptions ndots:2 timeout:3 attempts:1\nnameserver 127.0.0.1\n";
    dns_config_init(&cfg);
    dns_parse_resolv_conf(conf, strlen(conf), &cfg);
    cfg.ports[0] = port;
    show_result("printer (search list)", dns_resolve_with(&cfg, "printer", &addrs[0], 8), &addrs[0]);
    show_result("a.b (search, then as is)", dns_resolve_with(&cfg, "a.b", &addrs[0], 8), &addrs[0]);
    show_result("printer. (absolute)", dns_resolve_with(&cfg, "printer.", &addrs[0], 8), &addrs[0]);

    // a server that does not answer: time out, then ask the next one
    dns_config_init(&cfg);
    cfg.servers[0] = NET_INADDR_LOOPBACK;
    cfg.ports[0] = silent_port;
    cfg.servers[1] = NET_INADDR_LOOPBACK;
    cfg.ports[1] = port;
    cfg.nservers = 2;
    cfg.timeout_ms = 200;
    cfg.attempts = 1;
    show_result("loop2.test, first server silent", dns_resolve_with(&cfg, "loop2.test", &addrs[0], 8), &addrs[0]);
    cfg.nservers = 1;
    cfg.attempts = 2;
    show_result("only the silent server", dns_resolve_with(&cfg, "loop2.test", &addrs[0], 8), &addrs[0]);

    // dns_resolve with dns_add_server instead of a configuration
    check("add server", dns_add_server(NET_INADDR_LOOPBACK, port));
    dns_set_timeout(3000, 1);
    var one: u32 = 0;
    check("dns_resolve1 loop2.test", dns_resolve1("loop2.test", &one) && one == net_ipv4(10, 9, 8, 8));
    check("dns_resolve1 nx.test", !dns_resolve1("nx.test", &one));
    dns_clear_servers();

    var q: [DNS_QUERY_CAP]u8;
    let qn = dns_build_query(&q[0], DNS_QUERY_CAP, 1, "quit.test", DNS_TYPE_A);
    let s = net_udp_socket();
    net_sendto(s, &q[0], qn, NET_INADDR_LOOPBACK, port);
    net_close(s);
    var status: i32 = 0;
    os_waitpid(child, &status);
    println("server exit: ", os_exit_code(status));
    net_close(silent);
}

// ---------------------------------------------------------------- URLs

fn show_url(s: *u8) {
    var u: Url = undefined;
    let r = url_parse(s, &u);
    print("url ", s, " -> ");
    if r < 0 { println("error: ", url_error_text(r)); return; }
    var buf: [URL_TARGET_CAP + 300]u8;
    url_format(&u, &buf[0], URL_TARGET_CAP + 300);
    println(&u.scheme[0], " | ", &u.host[0], " | ", u.port, " | ", &u.target[0], " | ", &buf[0]);
}

fn show_ref(base: *Url, ref: *u8) {
    var out: Url = undefined;
    let r = url_resolve(base, ref, &out);
    print("  \"", ref, "\" -> ");
    if r < 0 { println("error: ", url_error_text(r)); return; }
    var buf: [URL_TARGET_CAP + 300]u8;
    url_format(&out, &buf[0], URL_TARGET_CAP + 300);
    println(&buf[0]);
}

fn test_urls() {
    show_url("http://Example.COM/a/b?x=1&y=2#frag");
    show_url("http://example.com");
    show_url("http://example.com:8080");
    show_url("HTTP://example.com:/x");
    show_url("http://example.com?q=1");
    show_url("http://example.com:80/");
    show_url("https://example.com/");
    show_url("http://h/./a/b/../../c/./d/..");
    show_url("http://h/a/%7e/\xc3\xa9");
    show_url("http://10.0.0.1:65535/x/../");
    show_url("example.com/path");
    show_url("http:/example.com/");
    show_url("http://");
    show_url("http://:80/");
    show_url("http://h:0/");
    show_url("http://h:65536/");
    show_url("http://h:8a/");
    show_url("http://user:pw@h/");
    show_url("http://[::1]:80/");
    show_url("http://h/a b");
    var inj: Url = undefined;
    check("CR LF in a URL refused", url_parse("http://h/a\r\nX-Injected: 1", &inj) == URL_ERR_CHAR);
    check("tab in a URL refused", url_parse("http://h/a\tb", &inj) == URL_ERR_CHAR);
    show_url("http://h!/");
    show_url("1http://h/");

    // RFC 3986 section 5.4, with an explicit port in the base
    var base: Url = undefined;
    url_parse("http://a:8080/b/c/d;p?q", &base);
    println("relative to http://a:8080/b/c/d;p?q");
    let refs = ["g", "./g", "g/", "/g", "//g", "?y", "g?y", "#s", "g#s", "g?y#s", ";x", "g;x", "",
                ".", "./", "..", "../", "../g", "../..", "../../", "../../g", "../../../g", "../../../../g",
                "/./g", "/../g", "g.", ".g", "g..", "..g", "./../g", "./g/.", "g/./h", "g/../h",
                "g;x=1/./y", "g;x=1/../y", "https://secure/x", "http://other:81", "//other/p?q", "g h"];
    for r in refs { show_ref(&base, r); }
    var hp: [300]u8;
    url_host_port(&base, &hp[0], 300);
    println("host header: ", &hp[0]);
}

fn test_http() {
    let head = "HTTP/1.1 301 Moved Permanently\r\nContent-Type: text/html\r\nLOCATION:   /new/place?x=1  \r\nTransfer-Encoding: gzip, Chunked\r\nContent-Length: 1234\r\nX-Empty:\r\n\r\nBody: no";
    let hl = strlen(head);
    let end = url_http_header_end(head, hl);
    println("header block ends at ", end, " of ", hl);
    println("status ", url_http_status(head, end));
    var v: [128]u8;
    println("location [", url_http_header(head, end, "location", &v[0], 128), "] ", &v[0]);
    url_http_header(head, end, "transfer-encoding", &v[0], 128);
    println("chunked: ", url_http_is_chunked(&v[0]));
    url_http_header(head, end, "content-length", &v[0], 128);
    println("content-length ", url_http_content_length(&v[0]));
    println("empty header: ", url_http_header(head, end, "x-empty", &v[0], 128));
    println("missing header: ", url_http_header(head, end, "x-nope", &v[0], 128));
    println("too small: ", url_http_header(head, end, "content-type", &v[0], 5));
    println("body is not searched: ", url_http_header(head, hl, "Body", &v[0], 128));
    println("not complete: ", url_http_header_end("HTTP/1.1 200 OK\r\nA: b\r\n", 24));
    println("bare newlines: ", url_http_header_end("HTTP/1.0 200 OK\nA: b\n\nx", 23));
    println("statuses: ", url_http_status("HTTP/1.0 404 Not Found\r\n", 24), " ", url_http_status("HTTP/1.1 200\r\n\r\n", 16), " ",
            url_http_status("HTTP/1.1 20 OK\r\n", 16), " ", url_http_status("ICY 200 OK\r\n\r\n", 14), " ", url_http_status("HTTP/1.1 2000 OK\r\n", 18));
    println("content-length: ", url_http_content_length("0"), " ", url_http_content_length("12a"), " ", url_http_content_length(""), " ",
            url_http_content_length("-1"), " ", url_http_content_length("5, 5"), " ", url_http_content_length("9999999999999999999"));
    println("chunked: ", url_http_is_chunked("chunked"), " ", url_http_is_chunked("CHUNKED "), " ", url_http_is_chunked("gzip"), " ",
            url_http_is_chunked("chunked, gzip"), " ", url_http_is_chunked("xchunked"));
}

fn decode_all(what: *u8, s: *u8, step: i64) {
    let n = strlen(s);
    var d = UrlChunked.new();
    var out: [1024]u8;
    var o = 0;
    var i = 0;
    var r = 0;
    while i < n && !d.done {
        var k = step;
        if k > n - i { k = n - i; }
        var produced = 0;
        r = url_chunked_feed(&d, s + i, k, &out[o], &produced);
        o += produced;
        if r < 0 { break; }
        i += r;
    }
    out[o] = 0;
    print(what, ": ");
    if r < 0 { println("error after \"", &out[0], "\": ", url_error_text(r)); return; }
    println("\"", &out[0], "\" done ", d.done, ", used ", i, " of ", n);
}

fn test_chunked() {
    let msg = "7\r\nMozilla\r\n11\r\nDeveloper Network\r\n0\r\n\r\n";
    decode_all("whole", msg, 1000);
    decode_all("byte by byte", msg, 1);
    decode_all("3 at a time", msg, 3);
    decode_all("extensions, trailers, upper case", "A;name=value\r\n0123456789\r\n1 ; x\r\n!\r\n0\r\nExpires: never\r\nX: y\r\n\r\nNEXT", 1000);
    decode_all("bare newlines", "3\nabc\n0\n\n", 2);
    decode_all("not finished", "5\r\nhello\r\n", 1000);
    decode_all("not hex", "zz\r\n", 1000);
    decode_all("no size", "\r\n", 1000);
    decode_all("data too long", "3\r\nabcd\r\n0\r\n\r\n", 1000);
    decode_all("huge size", "1000000000000000\r\n", 1000);
    decode_all("bad end line", "0\r\n\rx", 1000);
}

fn main() i64 {
    test_builder();
    test_names();
    test_replies();
    test_files();
    test_lookups();
    test_urls();
    test_http();
    test_chunked();
    println("done");
    return 0;
}
