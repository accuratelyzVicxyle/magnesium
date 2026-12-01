// std/net - IPv4 TCP and UDP sockets on raw system calls (x86-64 macOS and Linux).
//
// Addresses are passed as a `u32` IPv4 address in host byte order
// (127.0.0.1 is 0x7f000001) plus an integer port; the conversion to the
// kernel's struct sockaddr_in, which differs between the systems (macOS has
// a length byte in front of the family), happens inside. Results are the
// kernel's: >= 0 on success, a negative errno on failure (see os_errno_name
// in std/os, which this module does not need).
//
// Broken connections never kill the program with SIGPIPE: sockets made by
// net_socket and net_accept get SO_NOSIGPIPE on macOS, and net_send uses
// MSG_NOSIGNAL on Linux. (Plain sys_write/os_write on a socket does not get
// that protection on Linux; use net_send.)

const NET_AF_INET = 2;
const NET_SOCK_STREAM = 1;
const NET_SOCK_DGRAM = 2;
const NET_IPPROTO_TCP = 6;
const NET_IPPROTO_UDP = 17;
const NET_INADDR_ANY: u32 = 0;
const NET_INADDR_LOOPBACK: u32 = 0x7f000001;

const NET_SOL_SOCKET = 0xffff * (OS_MACOS as i64) + 1 * (OS_LINUX as i64);
const NET_SO_REUSEADDR = 0x4 * (OS_MACOS as i64) + 2 * (OS_LINUX as i64);
const NET_SO_KEEPALIVE = 0x8 * (OS_MACOS as i64) + 9 * (OS_LINUX as i64);
const NET_SO_BROADCAST = 0x20 * (OS_MACOS as i64) + 6 * (OS_LINUX as i64);
const NET_SO_SNDTIMEO = 0x1005 * (OS_MACOS as i64) + 21 * (OS_LINUX as i64);
const NET_SO_RCVTIMEO = 0x1006 * (OS_MACOS as i64) + 20 * (OS_LINUX as i64);
const NET_SO_ERROR = 0x1007 * (OS_MACOS as i64) + 4 * (OS_LINUX as i64);
const NET_TCP_NODELAY = 1;

const NET_SHUT_RD = 0;
const NET_SHUT_WR = 1;
const NET_SHUT_RDWR = 2;

const NET_MSG_PEEK = 2;
const NET_MSG_DONTWAIT = 0x80 * (OS_MACOS as i64) + 0x40 * (OS_LINUX as i64);

// Linux system call numbers: x86-64, or the generic table on aarch64.
const NET_SYS_SOCKET = 41 * (ARCH_X86_64 as i64) + 198 * (ARCH_AARCH64 as i64);
const NET_SYS_SETSOCKOPT = 54 * (ARCH_X86_64 as i64) + 208 * (ARCH_AARCH64 as i64);
const NET_SYS_GETSOCKOPT = 55 * (ARCH_X86_64 as i64) + 209 * (ARCH_AARCH64 as i64);
const NET_SYS_FCNTL = 72 * (ARCH_X86_64 as i64) + 25 * (ARCH_AARCH64 as i64);
const NET_SYS_CONNECT = 42 * (ARCH_X86_64 as i64) + 203 * (ARCH_AARCH64 as i64);
const NET_SYS_BIND = 49 * (ARCH_X86_64 as i64) + 200 * (ARCH_AARCH64 as i64);
const NET_SYS_LISTEN = 50 * (ARCH_X86_64 as i64) + 201 * (ARCH_AARCH64 as i64);
const NET_SYS_ACCEPT4 = 288 * (ARCH_X86_64 as i64) + 242 * (ARCH_AARCH64 as i64);
const NET_SYS_GETSOCKNAME = 51 * (ARCH_X86_64 as i64) + 204 * (ARCH_AARCH64 as i64);
const NET_SYS_GETPEERNAME = 52 * (ARCH_X86_64 as i64) + 205 * (ARCH_AARCH64 as i64);
const NET_SYS_SENDTO = 44 * (ARCH_X86_64 as i64) + 206 * (ARCH_AARCH64 as i64);
const NET_SYS_RECVFROM = 45 * (ARCH_X86_64 as i64) + 207 * (ARCH_AARCH64 as i64);
const NET_SYS_SHUTDOWN = 48 * (ARCH_X86_64 as i64) + 210 * (ARCH_AARCH64 as i64);

// ---------------------------------------------------------------- byte order

fn net_htons(x: u16) u16 { return (x >> 8) | (x << 8); }
fn net_ntohs(x: u16) u16 { return (x >> 8) | (x << 8); }

fn net_htonl(x: u32) u32 {
    return (x >> 24) | ((x >> 8) & 0xff00) | ((x << 8) & 0xff0000) | (x << 24);
}
fn net_ntohl(x: u32) u32 { return net_htonl(x); }

// ---------------------------------------------------------------- addresses

// Build an IPv4 address from its four parts: net_ipv4(127, 0, 0, 1).
fn net_ipv4(a: i64, b: i64, c: i64, d: i64) u32 {
    return (((a & 255) << 24) | ((b & 255) << 16) | ((c & 255) << 8) | (d & 255)) as u32;
}

// Parse a dotted quad ("192.168.0.1"): exactly four decimal parts 0..255,
// no spaces, no leading '+'. Stores the address (host order) and returns true
// on success.
fn net_parse_ipv4(s: *u8, out: *u32) bool {
    var addr: u32 = 0;
    var i = 0;
    for part in 0..4 {
        if part > 0 {
            if s[i] != '.' { return false; }
            i += 1;
        }
        var v = 0;
        var digits = 0;
        while s[i] >= '0' && s[i] <= '9' {
            v = v * 10 + (s[i] - '0') as i64;
            digits += 1;
            i += 1;
            if digits > 3 { return false; }
        }
        if digits == 0 || v > 255 { return false; }
        addr = (addr << 8) | v as u32;
    }
    if s[i] != 0 { return false; }
    *out = addr;
    return true;
}

// Write the dotted quad for `ip` to `buf` (16 bytes is always enough),
// NUL-terminated. Returns its length.
fn net_format_ipv4(ip: u32, buf: *u8) i64 {
    var n = 0;
    var shift = 24;
    while shift >= 0 {
        let v = ((ip >> shift as u32) & 255) as i64;
        if v >= 100 { buf[n] = (v / 100) as u8 + '0'; n += 1; }
        if v >= 10 { buf[n] = (v / 10 % 10) as u8 + '0'; n += 1; }
        buf[n] = (v % 10) as u8 + '0';
        n += 1;
        if shift > 0 { buf[n] = '.'; n += 1; }
        shift -= 8;
    }
    buf[n] = 0;
    return n;
}

// Parse "a.b.c.d:port". Returns true and stores both on success.
fn net_parse_hostport(s: *u8, ip: *u32, port: *i64) bool {
    var tmp: [16]u8;
    var i = 0;
    while s[i] != ':' {
        if s[i] == 0 || i >= 15 { return false; }
        tmp[i] = s[i];
        i += 1;
    }
    tmp[i] = 0;
    if !net_parse_ipv4(&tmp[0], ip) { return false; }
    i += 1;
    var v = 0;
    var digits = 0;
    while s[i] >= '0' && s[i] <= '9' {
        v = v * 10 + (s[i] - '0') as i64;
        digits += 1;
        i += 1;
        if digits > 5 { return false; }
    }
    if digits == 0 || s[i] != 0 || v > 65535 { return false; }
    *port = v;
    return true;
}

// Fill a 16-byte struct sockaddr_in.
fn net_sockaddr(sa: *u8, ip: u32, port: i64) {
    mem_fill(sa, 0, 16);
    if OS_MACOS {
        sa[0] = 16;               // sin_len
        sa[1] = NET_AF_INET as u8;
    } else {
        *(sa as *u16) = NET_AF_INET as u16;
    }
    *((sa + 2) as *u16) = net_htons(port as u16);
    *((sa + 4) as *u32) = net_htonl(ip);
}

// Read a struct sockaddr_in back; either pointer may be null.
fn net_sockaddr_decode(sa: *u8, ip: *u32, port: *i64) {
    if ip != null { *ip = net_ntohl(*((sa + 4) as *u32)); }
    if port != null { *port = net_ntohs(*((sa + 2) as *u16)) as i64; }
}

// ---------------------------------------------------------------- sockets

// Set an integer socket option.
fn net_setsockopt_int(fd: i64, level: i64, opt: i64, value: i64) i64 {
    var v: i32 = value as i32;
    if OS_MACOS { return syscall(0x2000069, fd, level, opt, &v, 4); }
    return syscall(NET_SYS_SETSOCKOPT, fd, level, opt, &v, 4);
}

// Read an integer socket option into `value`.
fn net_getsockopt_int(fd: i64, level: i64, opt: i64, value: *i64) i64 {
    var v: i32 = 0;
    var len: u32 = 4;
    var r: i64;
    if OS_MACOS { r = syscall(0x2000076, fd, level, opt, &v, &len); }
    else { r = syscall(NET_SYS_GETSOCKOPT, fd, level, opt, &v, &len); }
    *value = v as i64;
    return r;
}

// A new socket. On macOS it is marked SO_NOSIGPIPE.
fn net_socket(domain: i64, kind: i64, protocol: i64) i64 {
    var fd: i64;
    if OS_MACOS {
        fd = syscall(0x2000061, domain, kind, protocol);
        if fd >= 0 { net_setsockopt_int(fd, NET_SOL_SOCKET, 0x1022, 1); } // SO_NOSIGPIPE
    } else {
        fd = syscall(NET_SYS_SOCKET, domain, kind | 0x80000, protocol); // SOCK_CLOEXEC
    }
    return fd;
}

fn net_tcp_socket() i64 { return net_socket(NET_AF_INET, NET_SOCK_STREAM, 0); }
fn net_udp_socket() i64 { return net_socket(NET_AF_INET, NET_SOCK_DGRAM, 0); }

// Let a server bind its port again right after a restart.
fn net_set_reuseaddr(fd: i64) i64 { return net_setsockopt_int(fd, NET_SOL_SOCKET, NET_SO_REUSEADDR, 1); }

// Send small TCP writes at once (disable Nagle's algorithm).
fn net_set_nodelay(fd: i64) i64 { return net_setsockopt_int(fd, NET_IPPROTO_TCP, NET_TCP_NODELAY, 1); }

// Make blocking receives and sends give up with -OS_EAGAIN after `ms`
// milliseconds (0: wait forever).
fn net_set_timeout_ms(fd: i64, ms: i64) i64 {
    // struct timeval is 16 bytes on both; tv_usec is 8 bytes on Linux and 4
    // (plus padding) on macOS, so storing it as 64 bits suits both.
    var tv: [2]i64;
    tv[0] = ms / 1000;
    tv[1] = (ms % 1000) * 1000;
    var r: i64;
    if OS_MACOS {
        r = syscall(0x2000069, fd, NET_SOL_SOCKET, NET_SO_RCVTIMEO, &tv, 16);
        if r == 0 { r = syscall(0x2000069, fd, NET_SOL_SOCKET, NET_SO_SNDTIMEO, &tv, 16); }
    } else {
        r = syscall(NET_SYS_SETSOCKOPT, fd, NET_SOL_SOCKET, NET_SO_RCVTIMEO, &tv, 16);
        if r == 0 { r = syscall(NET_SYS_SETSOCKOPT, fd, NET_SOL_SOCKET, NET_SO_SNDTIMEO, &tv, 16); }
    }
    return r;
}

// Switch non-blocking mode on or off (fcntl F_GETFL / F_SETFL).
fn net_set_nonblocking(fd: i64, on: bool) i64 {
    var flags: i64;
    let nonblock = 0x4 * (OS_MACOS as i64) + 0x800 * (OS_LINUX as i64);
    if OS_MACOS { flags = syscall(0x200005c, fd, 3, 0); } else { flags = syscall(NET_SYS_FCNTL, fd, 3, 0); }
    if flags < 0 { return flags; }
    if on { flags |= nonblock; } else { flags &= ~nonblock; }
    if OS_MACOS { return syscall(0x200005c, fd, 4, flags); }
    return syscall(NET_SYS_FCNTL, fd, 4, flags);
}

fn net_connect(fd: i64, ip: u32, port: i64) i64 {
    var sa: [16]u8;
    net_sockaddr(&sa[0], ip, port);
    if OS_MACOS { return syscall(0x2000062, fd, &sa, 16); }
    return syscall(NET_SYS_CONNECT, fd, &sa, 16);
}

fn net_bind(fd: i64, ip: u32, port: i64) i64 {
    var sa: [16]u8;
    net_sockaddr(&sa[0], ip, port);
    if OS_MACOS { return syscall(0x2000068, fd, &sa, 16); }
    return syscall(NET_SYS_BIND, fd, &sa, 16);
}

fn net_listen(fd: i64, backlog: i64) i64 {
    if OS_MACOS { return syscall(0x200006a, fd, backlog); }
    return syscall(NET_SYS_LISTEN, fd, backlog);
}

// Wait for a connection on a listening socket. Returns the new connected
// socket and stores the peer's address in `ip` and `port` (either may be null).
fn net_accept(fd: i64, ip: *u32, port: *i64) i64 {
    var sa: [16]u8;
    var len: u32 = 16;
    var c: i64;
    loop {
        if OS_MACOS { c = syscall(0x200001e, fd, &sa, &len); }
        else { c = syscall(NET_SYS_ACCEPT4, fd, &sa, &len, 0x80000); } // accept4(SOCK_CLOEXEC)
        if c != -4 { break; } // EINTR
    }
    if c < 0 { return c; }
    if OS_MACOS { net_setsockopt_int(c, NET_SOL_SOCKET, 0x1022, 1); }
    net_sockaddr_decode(&sa[0], ip, port);
    return c;
}

// The address a socket is bound to (find the port the kernel picked for port 0).
fn net_local_addr(fd: i64, ip: *u32, port: *i64) i64 {
    var sa: [16]u8;
    var len: u32 = 16;
    var r: i64;
    if OS_MACOS { r = syscall(0x2000020, fd, &sa, &len); } else { r = syscall(NET_SYS_GETSOCKNAME, fd, &sa, &len); }
    if r == 0 { net_sockaddr_decode(&sa[0], ip, port); }
    return r;
}

// The address of a connected socket's peer.
fn net_peer_addr(fd: i64, ip: *u32, port: *i64) i64 {
    var sa: [16]u8;
    var len: u32 = 16;
    var r: i64;
    if OS_MACOS { r = syscall(0x200001f, fd, &sa, &len); } else { r = syscall(NET_SYS_GETPEERNAME, fd, &sa, &len); }
    if r == 0 { net_sockaddr_decode(&sa[0], ip, port); }
    return r;
}

// Send up to `n` bytes with `flags` (NET_MSG_*). Returns the count sent or a negative errno.
fn net_send_flags(fd: i64, buf: *u8, n: i64, flags: i64) i64 {
    var r: i64;
    loop {
        if OS_MACOS { r = syscall(0x2000085, fd, buf, n, flags, 0, 0); }
        else { r = syscall(NET_SYS_SENDTO, fd, buf, n, flags | 0x4000, 0, 0); } // MSG_NOSIGNAL
        if r != -4 { return r; }
    }
    return r;
}

fn net_send(fd: i64, buf: *u8, n: i64) i64 { return net_send_flags(fd, buf, n, 0); }

// Send all `n` bytes; returns n or a negative errno.
fn net_send_all(fd: i64, buf: *u8, n: i64) i64 {
    var done = 0;
    while done < n {
        let r = net_send(fd, buf + done, n - done);
        if r < 0 { return r; }
        done += r;
    }
    return n;
}

// Send a NUL-terminated string completely.
fn net_send_str(fd: i64, s: *u8) i64 { return net_send_all(fd, s, strlen(s)); }

// Receive up to `n` bytes with `flags` (NET_MSG_*). 0 means the peer closed.
fn net_recv_flags(fd: i64, buf: *u8, n: i64, flags: i64) i64 {
    var r: i64;
    loop {
        if OS_MACOS { r = syscall(0x200001d, fd, buf, n, flags, 0, 0); }
        else { r = syscall(NET_SYS_RECVFROM, fd, buf, n, flags, 0, 0); }
        if r != -4 { return r; }
    }
    return r;
}

fn net_recv(fd: i64, buf: *u8, n: i64) i64 { return net_recv_flags(fd, buf, n, 0); }

// Receive until `n` bytes arrived or the peer closed. Returns the count or a negative errno.
fn net_recv_all(fd: i64, buf: *u8, n: i64) i64 {
    var done = 0;
    while done < n {
        let r = net_recv(fd, buf + done, n - done);
        if r < 0 { return r; }
        if r == 0 { break; }
        done += r;
    }
    return done;
}

// Send one datagram to ip:port (UDP).
fn net_sendto(fd: i64, buf: *u8, n: i64, ip: u32, port: i64) i64 {
    var sa: [16]u8;
    net_sockaddr(&sa[0], ip, port);
    if OS_MACOS { return syscall(0x2000085, fd, buf, n, 0, &sa, 16); }
    return syscall(NET_SYS_SENDTO, fd, buf, n, 0x4000, &sa, 16);
}

// Receive one datagram and store the sender's address (either pointer may be null).
fn net_recvfrom(fd: i64, buf: *u8, n: i64, ip: *u32, port: *i64) i64 {
    var sa: [16]u8;
    var len: u32 = 16;
    var r: i64;
    loop {
        if OS_MACOS { r = syscall(0x200001d, fd, buf, n, 0, &sa, &len); }
        else { r = syscall(NET_SYS_RECVFROM, fd, buf, n, 0, &sa, &len); }
        if r != -4 { break; }
    }
    if r >= 0 { net_sockaddr_decode(&sa[0], ip, port); }
    return r;
}

// Stop receiving (NET_SHUT_RD), sending (NET_SHUT_WR) or both.
fn net_shutdown(fd: i64, how: i64) i64 {
    if OS_MACOS { return syscall(0x2000086, fd, how); }
    return syscall(NET_SYS_SHUTDOWN, fd, how);
}

fn net_close(fd: i64) i64 { return sys_close(fd); }

// ---------------------------------------------------------------- conveniences

// A TCP socket listening on ip:port (port 0: the kernel picks one; see
// net_local_addr), with SO_REUSEADDR set. Returns it or a negative errno.
fn net_tcp_listen(ip: u32, port: i64, backlog: i64) i64 {
    let fd = net_tcp_socket();
    if fd < 0 { return fd; }
    net_set_reuseaddr(fd);
    var r = net_bind(fd, ip, port);
    if r == 0 { r = net_listen(fd, backlog); }
    if r < 0 {
        sys_close(fd);
        return r;
    }
    return fd;
}

// A TCP socket connected to ip:port, or a negative errno.
fn net_tcp_connect(ip: u32, port: i64) i64 {
    let fd = net_tcp_socket();
    if fd < 0 { return fd; }
    let r = net_connect(fd, ip, port);
    if r < 0 {
        sys_close(fd);
        return r;
    }
    return fd;
}

// A UDP socket bound to ip:port, or a negative errno.
fn net_udp_bind(ip: u32, port: i64) i64 {
    let fd = net_udp_socket();
    if fd < 0 { return fd; }
    let r = net_bind(fd, ip, port);
    if r < 0 {
        sys_close(fd);
        return r;
    }
    return fd;
}
