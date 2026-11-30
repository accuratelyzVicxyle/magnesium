# std/dns and std/url

```rust
import "std/dns";
import "std/url";
```

`std/dns` turns host names into IPv4 addresses, the way the C library's resolver does, but written in Magnesium on top of [std/net](net.md) (`lib/std/dns.mg`). `std/url` parses URLs and has the pieces of HTTP/1.1 a client needs: the status line, header lookup and a decoder for chunked bodies (`lib/std/url.mg`). `examples/mgcurl.mg` puts the two together into a small curl; see [mgcurl](#mgcurl) at the end.

A lookup with `dns_resolve` tries, in order:

1. **An address literal.** A dotted quad such as `"10.0.0.7"` is returned as it is, without a lookup.
2. **`/etc/hosts`.** Every line that lists the name (in any case, with or without a trailing dot) contributes its IPv4 address.
3. **The name servers of `/etc/resolv.conf`.** Each one is asked in turn over UDP port 53, `attempts` rounds of `timeout` seconds per server, with the `search` list and `ndots` applied as glibc does. A reply with the TC (truncated) bit set is asked again over TCP.

There is **no built-in fallback resolver**: if `resolv.conf` is missing or names no IPv4 server, the lookup fails with `DNS_ERR_NO_SERVERS` instead of sending your lookups to a public service you did not choose.

```rust
var addrs: [8]u32;
let n = dns_resolve("example.com", &addrs[0], 8);
if n < 0 {
    eprint(dns_error_text(n));
    return 3;
}
var text: [16]u8;
for i in 0..n {
    net_format_ipv4(addrs[i], &text[0]);
    println(&text[0]);
}
```

Addresses are `u32` in host byte order, as everywhere in std/net, so they go straight into `net_tcp_connect`.

## Resolving

| Function | Meaning |
| --- | --- |
| `dns_resolve(host: *u8, out: *u32, max: i64) i64` | Resolve `host` and store up to `max` addresses in `out`. Returns the count (at least 1) or a negative `DNS_ERR_*` code. Reads `/etc/hosts` and `/etc/resolv.conf` on every call (there is no cache). |
| `dns_resolve1(host: *u8, out: *u32) bool` | The first address only; false on any error (call `dns_resolve` to learn which). |
| `dns_resolve_with(cfg: *DnsConfig, host, out, max) i64` | The same with a configuration you built yourself instead of the one from `resolv.conf` (the hosts file is still read). |
| `dns_error_text(code: i64) *u8` | A short English description of a `DNS_ERR_*` code. |
| `dns_last_source() *u8` | Where the last successful lookup got its answer: `"address literal"`, the hosts file's path, or `"nameserver 8.8.8.8:53"`. |

### Error codes

| Code | Value | Meaning |
| --- | --- | --- |
| `DNS_ERR_NAME` | -1 | not a valid host name (see `dns_normalize_name`) |
| `DNS_ERR_NXDOMAIN` | -2 | the name does not exist |
| `DNS_ERR_NODATA` | -3 | the name exists but has no A record (perhaps only IPv6) |
| `DNS_ERR_SERVFAIL` | -4 | the server could not answer (rcode 2) |
| `DNS_ERR_REFUSED` | -5 | the server refused (rcode 5) |
| `DNS_ERR_RCODE` | -6 | another error code (FORMERR, NOTIMP, ...) |
| `DNS_ERR_TIMEOUT` | -7 | no server answered in time |
| `DNS_ERR_TRUNCATED` | -8 | the reply was truncated and the TCP retry failed (or is turned off) |
| `DNS_ERR_MALFORMED` | -9 | the reply could not be parsed |
| `DNS_ERR_MISMATCH` | -10 | not a reply to this query; only `dns_parse_reply` returns it (the resolver ignores such packets and keeps waiting) |
| `DNS_ERR_NO_SERVERS` | -11 | no name server configured |
| `DNS_ERR_NETWORK` | -12 | a socket could not be created, or sending failed |
| `DNS_ERR_SPACE` | -13 | an output buffer is too small (`max < 1`, for example) |

When several servers are asked, an answer (addresses, `NXDOMAIN` or `NODATA`) ends the lookup at once; a timeout or a server error moves on to the next server, and the error of the last one tried is returned. With a search list, when no candidate is found, the error reported is the one for the name as you wrote it.

## Configuration

`dns_resolve` reads its configuration with `dns_load_config` on each call. These change what it reads:

| Function | Meaning |
| --- | --- |
| `dns_set_hosts_file(path: *u8)` | read hosts from `path` instead of `/etc/hosts`; `null` skips the hosts file |
| `dns_set_resolv_conf(path: *u8)` | read `path` instead of `/etc/resolv.conf`; `null` reads no file |
| `dns_add_server(ip: u32, port: i64) bool` | ask this server (and others added the same way, up to 4) instead of the file's name servers; the file's `search` and `options` still apply. False when the list is full or the port is not in 1..65535 |
| `dns_clear_servers()` | back to the file's servers |
| `dns_set_timeout(ms: i64, attempts: i64)` | override `options timeout:` (in milliseconds here) and `attempts:`; 0 keeps the file's value |
| `dns_set_tcp_fallback(on: bool)` | retry truncated replies over TCP (the default), or fail with `DNS_ERR_TRUNCATED` |

`dns_add_server` with a port other than 53 is what makes a test against a local server possible without root: `mgcurl --dns 127.0.0.1:5300 URL` uses it.

The configuration itself:

```rust
struct DnsConfig {
    servers: [DNS_MAX_SERVERS]u32,      // IPv4, host byte order
    ports: [DNS_MAX_SERVERS]i64,        // 53 for servers from resolv.conf
    nservers: i64,
    skipped: i64,                       // nameserver lines ignored: IPv6, or more than 4
    search: [DNS_MAX_SEARCH][256]u8,    // the search domains, normalized
    nsearch: i64,
    ndots: i64,                         // default 1
    timeout_ms: i64,                    // per server and try; default 5000
    attempts: i64,                      // rounds over all servers; default 2
}
```

| Function | Meaning |
| --- | --- |
| `dns_config_init(cfg: *DnsConfig)` | the defaults: no servers, no search list, ndots 1, 5 s, 2 attempts |
| `dns_parse_resolv_conf(text: *u8, len: i64, cfg: *DnsConfig)` | apply `resolv.conf` text: `nameserver` (IPv4 only, up to `DNS_MAX_SERVERS` = 4), `search` and `domain` (the last such line wins, up to `DNS_MAX_SEARCH` = 6 domains), `options ndots:N timeout:SECONDS attempts:N` (clamped to 15, 1..30 s and 1..5). Lines starting with `#` or `;` are comments; other keywords (`sortlist`, `options rotate`, ...) are ignored |
| `dns_load_config(cfg: *DnsConfig)` | what `dns_resolve` uses: `dns_config_init`, the file, then the overrides above |

**The search list.** For a name with fewer dots than `ndots` (with the default of 1: a single label such as `printer`), each search domain is tried first and then the name itself; for other names, the name itself first and then the search domains, but only after an `NXDOMAIN` or `NODATA`. A name ending in a dot (`printer.`) is never extended.

## Lower-level functions

These are what `dns_resolve` is made of. They are useful for tests, and for asking one particular server.

| Function | Meaning |
| --- | --- |
| `dns_query(server: u32, port, timeout_ms, name: *u8, out: *u32, max) i64` | ask one server for the A records of `name` (taken as fully qualified): UDP, then TCP if the reply is truncated |
| `dns_query_udp(...)`, `dns_query_tcp(...)` | the same over one transport only (same parameters) |
| `dns_build_query(buf: *u8, cap, id: u16, name: *u8, qtype) i64` | write a query (recursion desired, one question of class IN) and return its length, or `DNS_ERR_NAME`/`DNS_ERR_SPACE` |
| `dns_parse_reply(pkt: *u8, len, id: u16, name: *u8, out: *u32, max) i64` | parse a reply to the A query `id` for `name`: the addresses at the end of the CNAME chain, or an error code |
| `dns_read_name(pkt: *u8, len, start, out: *u8, cap, next: *i64) i64` | decode a possibly compressed name to lowercase dotted text; `*next` is the offset after it. `DNS_NAME_CAP` (1040) bytes are always enough |
| `dns_normalize_name(name: *u8, out: *u8, cap) i64` | check a host name and write it lowercased without a trailing dot: labels of 1 to 63 letters, digits, `-` and `_`, at most 253 bytes in all |
| `dns_hosts_lookup(text: *u8, len, host: *u8, out: *u32, max) i64` | look a name up in hosts-file text (`#` starts a comment, IPv6 lines are skipped, repeats are dropped) |
| `dns_random16() u16` | 16 random bits from the kernel (`getentropy` on macOS, `getrandom` on Linux, then `/dev/urandom`) |

Constants: `DNS_TYPE_A` (1), `DNS_TYPE_CNAME` (5), `DNS_CLASS_IN` (1), `DNS_PORT` (53), `DNS_MAX_SERVERS`, `DNS_MAX_SEARCH`, `DNS_MAX_CNAMES` (16), `DNS_NAME_CAP`, `DNS_QUERY_CAP` (300), `DNS_UDP_CAP` (4096).

Other names the module takes in the [global namespace](../language.md#one-global-namespace): the helpers `dns_get16` and `dns_put16` (big-endian 16-bit read and write at an offset), `dns_lower`, `dns_token`, `dns_line_end`, `dns_option_value`, `dns_search_add`, `dns_rcode_error`, `dns_read_rr` and its struct `DnsRR`, `dns_query_servers`, `dns_set_source`, `dns_set_source_server`; the globals `dns_hosts_path`, `dns_resolv_path`, `dns_fixed_servers`, `dns_fixed_ports`, `dns_fixed_n`, `dns_fixed_timeout_ms`, `dns_fixed_attempts`, `dns_tcp_fallback`, `dns_source`, `dns_id_counter`; and `DNS_EAGAIN`. std/dns imports std/net, std/fs and std/time.

### How replies are checked

Every packet is treated as hostile:

- **Is it the answer to our question?** A UDP reply is only accepted from the address and port that were asked; it must carry the query's id (16 random bits, new for every query, from a fresh socket and so a fresh source port), have the QR bit, opcode 0, exactly one question, and that question must be our name (in any case), type A and class IN. Anything else is ignored and the wait goes on until the timeout. This is the usual defence against off-path spoofing; it is not a cryptographic one (see the limits).
- **Every read is bounds-checked** against the packet length: a packet cut short anywhere is `DNS_ERR_MALFORMED`, never a read past the end.
- **Compression pointers must point backwards**, before every byte of the name read so far, which makes loops impossible. Names over 255 bytes, labels over 63, and the obsolete label types `0x40` and `0x80` are rejected.
- **Label bytes** other than letters, digits, `-` and `_` are decoded as `\DDD`, so a label that contains a dot (`www.example` as one label) cannot pass for two labels.
- **CNAME chains** are followed through the answer section from the question's name, up to 16 steps (a loop counts as malformed). Only A records whose owner is the end of the chain count; unrelated records in the answer are ignored. An A record with a length other than 4 makes the packet malformed.
- The authority and additional sections are not used, so nothing in them can affect the result.

`tests/cases/std_dns.mg` runs the parser on hand-built packets for each of these cases, on 20 000 randomly damaged replies, and runs whole lookups against a server in a child process that sends replies with a wrong id, from a wrong port and for a wrong question before the right one.

### Limits

- **IPv4 only.** Only A records are asked for; there is no AAAA lookup, and IPv6 name servers in `resolv.conf` are skipped (counted in `skipped`).
- **No DNSSEC.** Answers are not validated, and the AD bit is not looked at: the result is as trustworthy as the path to your name server. The id and port checks protect against blind spoofing, not against anyone who can see the traffic.
- **No EDNS0.** Queries ask for classic 512-byte UDP replies; a larger answer comes back truncated and is fetched over TCP.
- **No cache**, and the configuration files are read again for every lookup.
- **Blocking.** A lookup waits until it has an answer: in the worst case `attempts` × servers × `timeout` (20 s with the defaults and two servers). The TCP retry sets the same timeout on its socket; on Linux that also limits `connect`, while on macOS a server that does not answer the connection may hold it for the system's own connect timeout (not tested).
- **macOS.** `/etc/resolv.conf` is a compatibility file there: the system's own resolver uses the configuration that `scutil --dns` shows, which can send some domains to other servers (VPNs, `.local` over multicast DNS). std/dns only sees `resolv.conf`, which normally holds the primary servers.
- Not read: `/etc/nsswitch.conf`, `/etc/host.conf`, `options rotate`, `sortlist`, `LOCALDOMAIN`, `RES_OPTIONS`.

## std/url

```rust
struct Url {
    scheme: [16]u8,               // lowercased: "http"
    host: [URL_HOST_CAP]u8,       // lowercased, 255 bytes at most
    port: i64,                    // the explicit port, else 80 for http, 443 for https, 0 for others
    explicit_port: bool,
    target: [URL_TARGET_CAP]u8,   // path and query, always starting with "/": "/a/b?x=1"
}
```

| Function | Meaning |
| --- | --- |
| `url_parse(s: *u8, u: *Url) i64` | parse `scheme://host[:port][/path][?query][#fragment]`. The fragment is dropped, `.` and `..` segments are removed, an empty path becomes `/`, an empty port (`http://h:/`) means the default. Returns 0 or a `URL_ERR_*` code |
| `url_resolve(base: *Url, ref: *u8, out: *Url) i64` | resolve a reference (an absolute URL, `//host/path`, `/path`, `relative/path`, `?query`, `#fragment` or `""`) against `base`, following RFC 3986 section 5.2; this is what a `Location` header needs |
| `url_format(u: *Url, buf: *u8, cap) i64` | the URL as text; returns the length |
| `url_host_port(u: *Url, buf: *u8, cap) i64` | `host`, or `host:port` when the port is not the scheme's default: the value of the `Host` header |
| `url_default_port(scheme: *u8) i64` | 80, 443 or 0 |
| `url_remove_dot_segments(p: *u8, n, out: *u8, cap) i64` | RFC 3986 section 5.2.4 on an absolute path |
| `url_error_text(code) *u8` | describe a `URL_ERR_*` code |

What `url_parse` refuses, because it would be unsafe or unsupported in a request: spaces and control characters anywhere, including CR and LF (so a hostile `Location` header cannot add request headers) as `URL_ERR_CHAR`; `user:password@` as `URL_ERR_USERINFO`; `[IPv6]` hosts as `URL_ERR_IPV6`; host names with characters other than letters, digits, `-`, `.` and `_` as `URL_ERR_HOST`; ports outside 1..65535 as `URL_ERR_PORT`; a host over 255 bytes or a target over 4095 as `URL_ERR_TOO_LONG`; and anything without `scheme://` as `URL_ERR_SYNTAX` (`URL_ERR_SCHEME` for an over-long scheme). Bytes from 0x80 up in the path are percent-encoded; existing `%XX` escapes are kept as they are.

### HTTP/1.1 messages

| Function | Meaning |
| --- | --- |
| `url_http_header_end(buf: *u8, len) i64` | the offset just after the blank line that ends the header block (`\r\n\r\n`, or `\n\n`), or -1 if it has not all arrived |
| `url_http_status(head: *u8, len) i64` | the three-digit code of `HTTP/1.x NNN reason`, or -1 |
| `url_http_header(head: *u8, len, name: *u8, out: *u8, cap) i64` | the value of the first header called `name` (any case), without surrounding spaces; -1 if absent, -2 if longer than `cap - 1`. Stops at the blank line |
| `url_http_content_length(value: *u8) i64` | a `Content-Length` value: digits only, at most 18, else -1 |
| `url_http_is_chunked(value: *u8) bool` | whether a `Transfer-Encoding` value ends with the coding `chunked` |

### Chunked bodies

`UrlChunked` is a streaming decoder: create it with `UrlChunked.new()` and give it the body bytes as they arrive.

| Function | Meaning |
| --- | --- |
| `url_chunked_feed(d: *UrlChunked, src: *u8, n, dst: *u8, produced: *i64) i64` | decode `src[0..n)` into `dst` (room for `n` bytes is always enough) and store the number of decoded bytes in `*produced`. Returns the number of input bytes used: all `n`, unless the body ends inside them (then `d.done` is true and the rest belongs to whatever follows), or `URL_ERR_CHUNKED`. Chunk extensions and trailer headers are skipped; bare `\n` line ends are accepted; a size of more than 15 hex digits is an error |

std/url also defines `url_lower`, `url_scheme_len`, `url_hex_digit`, `url_append`, the decoder states `URL_CH_SIZE` to `URL_CH_DONE`, and the constants `URL_HOST_CAP` (256) and `URL_TARGET_CAP` (4096). It imports nothing beyond std/core.

## Example

This program uses no network: it looks a name up in hosts-file text, parses and resolves URLs, and decodes a chunked body that arrives in pieces.

```rust
import "std/dns";
import "std/url";

fn main() {
    let hosts = "127.0.0.1 localhost\n10.0.0.5 build build.lan  # the CI box\n10.0.0.6 build.lan\n";
    var addrs: [4]u32;
    let n = dns_hosts_lookup(hosts, strlen(hosts), "BUILD.LAN", &addrs[0], 4);
    var text: [16]u8;
    print("build.lan:");
    for i in 0..n {
        net_format_ipv4(addrs[i], &text[0]);
        print(" ", &text[0]);
    }
    println("");
    println(dns_error_text(dns_resolve("not a host name!", &addrs[0], 4)));

    var u: Url = undefined;
    url_parse("http://Example.com:8080/docs/a/../b/index.html?lang=en#top", &u);
    println(&u.host[0], " ", u.port, " ", &u.target[0]);
    var next: Url = undefined;
    var buf: [256]u8;
    for loc in ["../img/logo.png", "/login?next=%2F", "//cdn.example.net/x.js", "https://example.com/"] {
        url_resolve(&u, loc, &next);
        url_format(&next, &buf[0], 256);
        println(loc, " -> ", &buf[0]);
    }
    println(url_error_text(url_parse("http://example.com/a\r\nInjected: yes", &next)));

    let body = "4\r\nWiki\r\n5;ext=1\r\npedia\r\nB\r\n in chunks.\r\n0\r\nTrailer: x\r\n\r\n";
    var d = UrlChunked.new();
    var out: [64]u8;
    var total = 0;
    var i = 0;
    while !d.done {
        var produced = 0;
        let used = url_chunked_feed(&d, body + i, 5, &out[total], &produced);   // 5 bytes at a time
        if used < 0 { println("bad body"); return; }
        total += produced;
        i += used;
    }
    println("decoded ", total, " bytes: ", out[0..total]);
}
```

```text
build.lan: 10.0.0.5 10.0.0.6
not a valid host name
example.com 8080 /docs/b/index.html?lang=en
../img/logo.png -> http://example.com:8080/docs/img/logo.png
/login?next=%2F -> http://example.com:8080/login?next=%2F
//cdn.example.net/x.js -> http://cdn.example.net/x.js
https://example.com/ -> https://example.com/
spaces and control characters are not allowed in a URL
decoded 20 bytes: Wikipedia in chunks.
```

## mgcurl

`examples/mgcurl.mg` fetches one `http://` URL with HTTP/1.1, resolving the host with std/dns:

```sh
./magnesium build examples/mgcurl.mg -o mgcurl
./mgcurl http://example.com/                      # the body on standard output
./mgcurl -i -L http://example.com/old-page         # headers too, following redirects
./mgcurl -v -o page.html http://example.com/       # details on stderr, body in a file
./mgcurl --dns 127.0.0.1:5300 http://test.local/   # ask a local name server
```

| Option | |
| --- | --- |
| `-i` | write the response headers before the body (of every response, with `-L`) |
| `-I` | send `HEAD` and write the headers |
| `-L` | follow 301, 302, 303, 307 and 308 redirects, at most 10, including relative `Location` values |
| `-o FILE` | write to `FILE` instead of standard output |
| `-v` | on stderr: the addresses and where they came from, each connection attempt, the request (`> `) and the response headers (`< `) |
| `--dns IP[:PORT]` | ask this name server instead of those in `/etc/resolv.conf` (may be repeated) |

Single-letter options can be combined (`-iL`). A URL without `scheme://` is taken as `http://`. The request carries `Host`, `User-Agent: mgcurl/0.2`, `Accept: */*` and `Connection: close`. The body is read by `Content-Length`, decoded from `Transfer-Encoding: chunked`, or read until the server closes; `1xx` interim responses are skipped. If the URL, or a redirect, is `https://`, mgcurl stops with `mgcurl: HTTPS is not supported yet (no TLS in Magnesium's standard library)`.

| Exit status | |
| --- | --- |
| 0 | the final response is 2xx |
| 1 | any other status: an HTTP error, a redirect without `-L`, or more than 10 redirects |
| 2 | usage, a bad URL or `Location`, an unsupported scheme, HTTPS, or an output file that cannot be written |
| 3 | the host cannot be resolved |
| 4 | the connection fails, times out (15 s per receive), or the response is malformed or cut short |

Not supported: HTTPS, IPv6, proxies, `POST` and other methods, authentication, cookies, compression (none is asked for), keep-alive (one connection per request), and a connect timeout of its own (the 15 s socket timeout limits `connect` on Linux; on macOS the system's connect timeout applies).
