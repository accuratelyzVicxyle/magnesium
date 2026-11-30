# std/net

```rust
import "std/net";
```

IPv4 TCP and UDP sockets built directly on system calls for x86-64 macOS and Linux.

An address is a `u32` in **host byte order** (`127.0.0.1` is `0x7f000001`) plus an integer port; the module builds the kernel's `struct sockaddr_in`, which differs between the systems (macOS has a length byte before the family). Results are the kernel's: `>= 0` on success, a negative errno on failure; `os_errno_name` in std/os names them, but std/net does not need std/os.

`std/net` works with IPv4 addresses (dotted quads); to turn a host name into an address, use [`std/dns`](dns.md).

```rust
let fd = net_tcp_connect(net_ipv4(127, 0, 0, 1), 8080);
if fd < 0 { println("connect failed: ", fd); return 1; }
defer net_close(fd);
net_send_str(fd, "GET / HTTP/1.0\r\n\r\n");
var buf: [4096]u8;
let n = net_recv(fd, &buf[0], 4096);
print_bytes(&buf[0], n);
```

**SIGPIPE.** Sending on a connection the peer has closed normally kills the process with SIGPIPE. Here it fails with `-OS_EPIPE` (or `-OS_ECONNRESET`) instead: sockets from `net_socket` and `net_accept` carry `SO_NOSIGPIPE` on macOS, and `net_send`/`net_sendto` pass `MSG_NOSIGNAL` on Linux. Writing to a socket with plain `sys_write`/`os_write` on Linux does not get that protection; use `net_send`, or `os_ignore_signal(OS_SIGPIPE, true)` from std/os.

## Constants

| Constants | |
| --- | --- |
| `NET_AF_INET`, `NET_SOCK_STREAM`, `NET_SOCK_DGRAM`, `NET_IPPROTO_TCP`, `NET_IPPROTO_UDP` | socket kinds |
| `NET_INADDR_ANY` (0.0.0.0), `NET_INADDR_LOOPBACK` (127.0.0.1) | addresses (`u32`) |
| `NET_SOL_SOCKET`, `NET_SO_REUSEADDR`, `NET_SO_KEEPALIVE`, `NET_SO_BROADCAST`, `NET_SO_SNDTIMEO`, `NET_SO_RCVTIMEO`, `NET_SO_ERROR`, `NET_TCP_NODELAY` | options (values for the target system) |
| `NET_SHUT_RD`, `NET_SHUT_WR`, `NET_SHUT_RDWR` | for `net_shutdown` |
| `NET_MSG_PEEK`, `NET_MSG_DONTWAIT` | flags for `net_send_flags` / `net_recv_flags` |

## Byte order and addresses

| Function | Meaning |
| --- | --- |
| `net_htons(x: u16) u16`, `net_ntohs(x: u16) u16` | swap 16-bit byte order (x86-64 is little-endian, the network big-endian) |
| `net_htonl(x: u32) u32`, `net_ntohl(x: u32) u32` | swap 32-bit byte order |
| `net_ipv4(a, b, c, d) u32` | build an address: `net_ipv4(192, 168, 0, 1)` |
| `net_parse_ipv4(s: *u8, out: *u32) bool` | parse a dotted quad; exactly four parts 0..255, nothing else in the string |
| `net_format_ipv4(ip: u32, buf: *u8) i64` | write `"a.b.c.d"` (needs 16 bytes); returns the length |
| `net_parse_hostport(s: *u8, ip: *u32, port: *i64) bool` | parse `"a.b.c.d:port"` |
| `net_sockaddr(sa: *u8, ip: u32, port: i64)` | fill a 16-byte `struct sockaddr_in` for the target system |
| `net_sockaddr_decode(sa: *u8, ip: *u32, port: *i64)` | read one back (either pointer may be null) |

```rust
var ip: u32 = 0;
if net_parse_ipv4("10.0.0.7", &ip) { println(ip == net_ipv4(10, 0, 0, 7)); }   // true
```

## Sockets

| Function | Meaning |
| --- | --- |
| `net_socket(domain, kind, protocol) i64` | a new socket (close-on-exec on Linux, `SO_NOSIGPIPE` on macOS) |
| `net_tcp_socket() i64`, `net_udp_socket() i64` | IPv4 TCP / UDP sockets |
| `net_connect(fd, ip: u32, port) i64` | connect |
| `net_bind(fd, ip: u32, port) i64` | bind (port 0: the kernel picks one) |
| `net_listen(fd, backlog) i64` | listen |
| `net_accept(fd, ip: *u32, port: *i64) i64` | wait for a connection; returns the connected socket and stores the peer address (pointers may be null). Retries on `EINTR` |
| `net_local_addr(fd, ip: *u32, port: *i64) i64` | the bound address (`getsockname`), e.g. to learn the port picked for port 0 |
| `net_peer_addr(fd, ip: *u32, port: *i64) i64` | the peer's address (`getpeername`) |
| `net_shutdown(fd, how) i64` | stop reading and/or writing; the peer then reads end of stream |
| `net_close(fd) i64` | close |

## Options

| Function | Meaning |
| --- | --- |
| `net_setsockopt_int(fd, level, opt, value) i64` | set an integer option |
| `net_getsockopt_int(fd, level, opt, value: *i64) i64` | read one |
| `net_set_reuseaddr(fd) i64` | `SO_REUSEADDR`: a restarted server can bind its port at once |
| `net_set_nodelay(fd) i64` | `TCP_NODELAY`: send small writes immediately |
| `net_set_timeout_ms(fd, ms) i64` | receives and sends give up with `-OS_EAGAIN` after `ms` milliseconds (0: never) |
| `net_set_nonblocking(fd, on: bool) i64` | non-blocking mode: calls that would wait return `-OS_EAGAIN` |

## Sending and receiving

| Function | Meaning |
| --- | --- |
| `net_send(fd, buf, n) i64` | send up to `n` bytes; returns the count |
| `net_send_flags(fd, buf, n, flags) i64` | the same with `NET_MSG_*` flags |
| `net_send_all(fd, buf, n) i64` | send everything; returns `n` |
| `net_send_str(fd, s) i64` | send a whole string |
| `net_recv(fd, buf, n) i64` | receive up to `n` bytes; 0 means the peer closed |
| `net_recv_flags(fd, buf, n, flags) i64` | with flags, e.g. `NET_MSG_PEEK` |
| `net_recv_all(fd, buf, n) i64` | receive until `n` bytes or the peer closes |
| `net_sendto(fd, buf, n, ip: u32, port) i64` | send one UDP datagram |
| `net_recvfrom(fd, buf, n, ip: *u32, port: *i64) i64` | receive one datagram and its sender (pointers may be null) |

All of them retry when a signal interrupts them.

## Conveniences

| Function | Meaning |
| --- | --- |
| `net_tcp_listen(ip: u32, port, backlog) i64` | socket + `SO_REUSEADDR` + bind + listen |
| `net_tcp_connect(ip: u32, port) i64` | socket + connect |
| `net_udp_bind(ip: u32, port) i64` | UDP socket + bind |

Each closes its socket and returns the negative errno if a step fails.

```rust
// an echo server for one client
let server = net_tcp_listen(NET_INADDR_LOOPBACK, 7000, 16);
let c = net_accept(server, null, null);
var buf: [1024]u8;
loop {
    let n = net_recv(c, &buf[0], 1024);
    if n <= 0 { break; }
    net_send_all(c, &buf[0], n);
}
net_close(c);
net_close(server);
```

See also `examples/httpd.mg` (a file server) and `examples/httpget.mg` (a client).
