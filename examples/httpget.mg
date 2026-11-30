// httpget: fetch one path over HTTP/1.0 and print the response.
//     magnesium run examples/httpget.mg 127.0.0.1:8080 /index.html
//     magnesium run examples/httpget.mg -b 127.0.0.1:8080 /      (body only)
// The server is given as an IPv4 address and port; for host names and URLs, see mgcurl.mg.
// Exit status: 0 for a 2xx answer, 1 for any other answer, 2 if no answer.
import "std/net";
import "std/os";

fn fail(what: *u8, err: i64) i64 {
    flush();
    eprint("httpget: ");
    eprint(what);
    if err < 0 {
        eprint(": ");
        eprint(os_errno_text(err));
    }
    eprint("\n");
    return 2;
}

fn main(argc: i64, argv: **u8) i64 {
    var arg = 1;
    var body_only = false;
    if argc > 1 && str_eq(argv[1], "-b") {
        body_only = true;
        arg = 2;
    }
    if argc - arg < 1 || argc - arg > 2 {
        eprint("usage: httpget [-b] IP:PORT [PATH]\n");
        return 2;
    }
    var ip: u32 = 0;
    var port = 0;
    if !net_parse_hostport(argv[arg], &ip, &port) { return fail("expected IP:PORT, like 127.0.0.1:8080", 0); }
    var path = "/";
    if argc - arg == 2 { path = argv[arg + 1]; }

    let fd = net_tcp_connect(ip, port);
    if fd < 0 { return fail("connect", fd); }
    defer net_close(fd);
    net_set_timeout_ms(fd, 10000);

    var host: [16]u8;
    net_format_ipv4(ip, &host[0]);
    net_send_str(fd, "GET ");
    net_send_str(fd, path);
    net_send_str(fd, " HTTP/1.0\r\nHost: ");
    net_send_str(fd, &host[0]);
    net_send_str(fd, "\r\nUser-Agent: magnesium-httpget\r\nConnection: close\r\n\r\n");

    // HTTP/1.0 with Connection: close: the response ends when the server closes.
    var buf: [16384]u8;
    var status = -1;
    var head: [64]u8;  // the first bytes, to find the status code
    var head_len = 0;
    var in_body = !body_only;
    var matched = 0;   // how much of "\r\n\r\n" was seen
    var total = 0;
    loop {
        let n = net_recv(fd, &buf[0], 16384);
        if n < 0 { return fail("receive", n); }
        if n == 0 { break; }
        total += n;
        var i = 0;
        while head_len < 63 && i < n {
            head[head_len] = buf[i];
            head_len += 1;
            i += 1;
        }
        if in_body {
            print_bytes(&buf[0], n);
            continue;
        }
        // skip the headers
        var k = 0;
        while k < n && !in_body {
            let c = buf[k];
            if (matched == 0 || matched == 2) && c == '\r' { matched += 1; }
            else if (matched == 1 || matched == 3) && c == '\n' { matched += 1; }
            else if c == '\r' { matched = 1; }
            else { matched = 0; }
            k += 1;
            if matched == 4 { in_body = true; }
        }
        if in_body { print_bytes(&buf[k], n - k); }
    }
    if total == 0 { return fail("empty response", 0); }
    // "HTTP/1.x NNN ..."
    head[head_len] = 0;
    var sp = 0;
    while sp < head_len && head[sp] != ' ' { sp += 1; }
    if sp < head_len { status = parse_int(&head[sp + 1]); }
    if status >= 200 && status < 300 { return 0; }
    return 1;
}
