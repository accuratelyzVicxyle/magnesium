// std/net: address helpers, then a TCP and a UDP exchange over loopback in one process.
import "std/net";
import "std/os";
import "std/time";

fn show_parse(s: *u8) {
    var ip: u32 = 0;
    if net_parse_ipv4(s, &ip) {
        var buf: [16]u8;
        net_format_ipv4(ip, &buf[0]);
        println("parse \"", s, "\" -> ", ip as u64, " -> ", &buf[0]);
    } else {
        println("parse \"", s, "\" -> rejected");
    }
}

fn check(what: *u8, ok: bool) { println(what, ": ", ok); }

fn main() i64 {
    // ---- byte order and addresses
    print_hex(net_htons(0x1234) as u64); print(" ");
    print_hex(net_htonl(0x12345678) as u64); print(" ");
    print_hex(net_ntohl(net_htonl(0xdeadbeef)) as u64); print(" ");
    print_hex(net_ipv4(10, 0, 0, 1) as u64); println("");
    show_parse("127.0.0.1");
    show_parse("0.0.0.0");
    show_parse("255.255.255.255");
    show_parse("192.168.001.010");
    show_parse("256.1.1.1");
    show_parse("1.2.3");
    show_parse("1.2.3.4.5");
    show_parse("1..2.3");
    show_parse("1.2.3.4 ");
    show_parse("");
    var hip: u32 = 0;
    var hport = 0;
    check("host:port", net_parse_hostport("10.1.2.3:8080", &hip, &hport) && hip == net_ipv4(10, 1, 2, 3) && hport == 8080);
    check("bad port", !net_parse_hostport("10.1.2.3:65536", &hip, &hport) && !net_parse_hostport("10.1.2.3", &hip, &hport)
                       && !net_parse_hostport("10.1.2.3:", &hip, &hport));

    // ---- TCP over loopback: listen on a port the kernel picks
    let server = net_tcp_listen(NET_INADDR_LOOPBACK, 0, 8);
    check("listen", server >= 0);
    var port = 0;
    var ip: u32 = 0;
    check("local addr", net_local_addr(server, &ip, &port) == 0 && ip == NET_INADDR_LOOPBACK && port > 0);

    let client = net_tcp_connect(NET_INADDR_LOOPBACK, port);
    check("connect", client >= 0);
    var peer_ip: u32 = 0;
    var peer_port = 0;
    let conn = net_accept(server, &peer_ip, &peer_port);
    check("accept", conn >= 0 && peer_ip == NET_INADDR_LOOPBACK);
    var cport = 0;
    net_local_addr(client, null, &cport);
    check("peer port is the client's port", peer_port == cport);
    var sport = 0;
    check("client's peer is the server", net_peer_addr(client, null, &sport) == 0 && sport == port);
    check("nodelay", net_set_nodelay(client) == 0);
    var v = 0;
    check("reuseaddr was set", net_getsockopt_int(server, NET_SOL_SOCKET, NET_SO_REUSEADDR, &v) == 0 && v != 0);

    check("send", net_send_str(client, "hello, server") == 13);
    var buf: [256]u8;
    let n = net_recv_all(conn, &buf[0], 13);
    buf[n] = 0;
    println("server got: ", &buf[0]);
    net_send_str(conn, "hello, client");
    let peeked = net_recv_flags(client, &buf[0], 5, NET_MSG_PEEK);
    buf[peeked] = 0;
    print("client peeked: ", &buf[0]);
    let m = net_recv_all(client, &buf[0], 13);
    buf[m] = 0;
    println(", then got: ", &buf[0]);

    // a larger transfer
    let size = 300000;
    let big: *u8 = alloc(size);
    let back: *u8 = alloc(size);
    for i in 0..size { big[i] = (i * 31 + i / 1000) as u8; }
    // the client sends in pieces while the server reads, so neither blocks on a full buffer
    var sent = 0;
    var got = 0;
    net_set_nonblocking(client, true);
    while got < size {
        if sent < size {
            let r = net_send(client, big + sent, size - sent);
            if r > 0 { sent += r; }
        }
        let r2 = net_recv(conn, back + got, size - got);
        if r2 > 0 { got += r2; }
    }
    net_set_nonblocking(client, false);
    check("300000 bytes intact", got == size && mem_eq(big, back, size));

    // nothing to read: a non-blocking receive and a receive timeout both say EAGAIN
    net_set_nonblocking(conn, true);
    println("non-blocking recv: ", os_errno_name(net_recv(conn, &buf[0], 10)));
    net_set_nonblocking(conn, false);
    check("timeout", net_set_timeout_ms(conn, 50) == 0);
    let t0 = time_monotonic_ns();
    println("recv with timeout: ", os_errno_name(net_recv(conn, &buf[0], 10)));
    check("waited about 50 ms", time_since_ns(t0) >= 30000000);

    // half close: the server sees end of stream
    check("shutdown", net_shutdown(client, NET_SHUT_WR) == 0);
    println("after shutdown, recv returns ", net_recv(conn, &buf[0], 10));
    net_close(conn);

    // the server side is gone: sending fails without SIGPIPE killing us
    var failed = false;
    for i in 0..50 {
        if net_send(client, "x", 1) < 0 { failed = true; break; }
        os_sleep_ms(2);
    }
    check("send to a closed peer fails cleanly", failed);
    net_close(client);
    net_close(server);

    // nobody listens there any more
    println("connect to closed port: ", os_errno_name(net_tcp_connect(NET_INADDR_LOOPBACK, port)));
    let s2 = net_tcp_listen(NET_INADDR_LOOPBACK, port, 1);
    check("port can be reused at once", s2 >= 0);
    let s3 = net_tcp_listen(NET_INADDR_LOOPBACK, port, 1);
    println("second listener on the same port: ", os_errno_name(s3));
    net_close(s2);
    println("bind to a foreign address: ", os_errno_name(net_tcp_listen(net_ipv4(203, 0, 113, 9), 0, 1)));

    // ---- UDP
    let a = net_udp_bind(NET_INADDR_LOOPBACK, 0);
    let b = net_udp_bind(NET_INADDR_LOOPBACK, 0);
    var aport = 0;
    var bport = 0;
    net_local_addr(a, null, &aport);
    net_local_addr(b, null, &bport);
    check("udp sockets", a >= 0 && b >= 0 && aport != bport);
    check("sendto", net_sendto(a, "datagram one", 12, NET_INADDR_LOOPBACK, bport) == 12);
    net_sendto(a, "two", 3, NET_INADDR_LOOPBACK, bport);
    var from: u32 = 0;
    var from_port = 0;
    let d1 = net_recvfrom(b, &buf[0], 256, &from, &from_port);
    buf[d1] = 0;
    println("udp got \"", &buf[0], "\" from the right port: ", from == NET_INADDR_LOOPBACK && from_port == aport);
    let d2 = net_recvfrom(b, &buf[0], 256, null, null);
    buf[d2] = 0;
    println("udp got \"", &buf[0], "\"");
    net_close(a);
    net_close(b);
    return 0;
}
