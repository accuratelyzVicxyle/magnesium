// std/core - the Magnesium runtime, written in Magnesium and loaded automatically.
//
// There is no C library underneath: everything here is built on the
// `syscall` primitive and talks to the kernel directly.

const STDIN = 0;
const STDOUT = 1;
const STDERR = 2;

// ---------------------------------------------------------------- system calls
// Each returns the kernel's result; errors come back as negative numbers.

fn sys_read(fd: i64, buf: *u8, len: i64) i64 {
    if OS_MACOS { return syscall(0x2000003, fd, buf, len); }
    return syscall(0, fd, buf, len);
}

fn sys_write(fd: i64, buf: *u8, len: i64) i64 {
    if OS_MACOS { return syscall(0x2000004, fd, buf, len); }
    return syscall(1, fd, buf, len);
}

// flags: 0 = read only, 1 = write only, 2 = read/write
fn sys_open(path: *u8, flags: i64, mode: i64) i64 {
    if OS_MACOS { return syscall(0x2000005, path, flags, mode); }
    return syscall(2, path, flags, mode);
}

fn sys_close(fd: i64) i64 {
    if OS_MACOS { return syscall(0x2000006, fd); }
    return syscall(3, fd);
}

fn sys_exit(code: i64) {
    if OS_MACOS { syscall(0x2000001, code); } else { syscall(231, code); }
}

// Map `len` bytes of fresh, zeroed, readable and writable memory. Null on failure.
fn sys_mmap(len: i64) *void {
    var r: i64;
    if OS_MACOS { r = syscall(0x20000c5, 0, len, 3, 0x1002, -1, 0); }
    else { r = syscall(9, 0, len, 3, 0x22, -1, 0); }
    if r < 0 && r > -4096 { return null; }
    return r as *void;
}

fn sys_munmap(p: *void, len: i64) i64 {
    if OS_MACOS { return syscall(0x2000049, p, len); }
    return syscall(11, p, len);
}

// ---------------------------------------------------------------- process

// Flush pending output and end the program.
fn exit(code: i64) {
    flush();
    sys_exit(code);
    loop { }
}

// Report a fatal error on stderr and exit with status 1.
fn panic(msg: *u8) {
    flush();
    sys_write(STDERR, "panic: ", 7);
    sys_write(STDERR, msg, strlen(msg));
    sys_write(STDERR, "\n", 1);
    sys_exit(1);
    loop { }
}

// ---------------------------------------------------------------- failed run-time checks
//
// Called by compiler-generated code, not by programs: when an index or slice
// bounds check or an `assert` fails, the compiler stores the details in the
// rt_fail_* variables and calls one of the rt_*_fail functions with the name
// of the source file. They report on stderr and exit with status 1.

var rt_fail_a: i64;    // the index / the slice start
var rt_fail_b: i64;    // the length / the slice end
var rt_fail_c: i64;    // the length of the sliced object, -1 for a raw pointer
var rt_fail_line: i64;

const RT_MSG_CAP = 256;
var rt_msg: [RT_MSG_CAP]u8;
var rt_msg_len: i64;

fn rt_msg_str(s: *u8) {
    var i = 0;
    while s[i] != 0 && rt_msg_len < RT_MSG_CAP - 1 {
        rt_msg[rt_msg_len] = s[i];
        rt_msg_len += 1;
        i += 1;
    }
}

fn rt_msg_int(x: i64) {
    var digits: [24]u8 = undefined;
    var n = 0;
    var v = x as u64;
    if x < 0 { v = 0 - v; }
    loop {
        digits[n] = (v % 10) as u8 + '0';
        n += 1;
        v /= 10;
        if v == 0 { break; }
    }
    if x < 0 {
        digits[n] = '-';
        n += 1;
    }
    while n > 0 && rt_msg_len < RT_MSG_CAP - 1 {
        n -= 1;
        rt_msg[rt_msg_len] = digits[n];
        rt_msg_len += 1;
    }
}

// Finish the message with " at file:line", write it out and end the program.
fn rt_fail_exit(file: *u8) {
    rt_msg_str(" at ");
    rt_msg_str(file);
    rt_msg_str(":");
    rt_msg_int(rt_fail_line);
    rt_msg[rt_msg_len] = '\n';
    flush();
    sys_write(STDERR, &rt_msg, rt_msg_len + 1);
    sys_exit(1);
    loop { }
}

fn rt_index_fail(file: *u8) {
    rt_msg_len = 0;
    rt_msg_str("panic: index ");
    rt_msg_int(rt_fail_a);
    rt_msg_str(" out of range for length ");
    rt_msg_int(rt_fail_b);
    rt_fail_exit(file);
}

fn rt_slice_fail(file: *u8) {
    rt_msg_len = 0;
    rt_msg_str("panic: slice [");
    rt_msg_int(rt_fail_a);
    rt_msg_str("..");
    rt_msg_int(rt_fail_b);
    if rt_fail_c < 0 {
        rt_msg_str("] ends before it starts");
    } else {
        rt_msg_str("] out of range for length ");
        rt_msg_int(rt_fail_c);
    }
    rt_fail_exit(file);
}

fn rt_assert_fail(file: *u8) {
    rt_msg_len = 0;
    rt_msg_str("panic: assertion failed");
    rt_fail_exit(file);
}

// ---------------------------------------------------------------- strings and memory

fn strlen(s: *u8) i64 {
    var n = 0;
    while s[n] != 0 { n += 1; }
    return n;
}

fn str_eq(a: *u8, b: *u8) bool {
    var i = 0;
    while a[i] == b[i] {
        if a[i] == 0 { return true; }
        i += 1;
    }
    return false;
}

fn mem_eq(a: *u8, b: *u8, n: i64) bool {
    for i in 0..n {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// Parse a decimal integer with an optional sign; stops at the first other character.
fn parse_int(s: *u8) i64 {
    var i = 0;
    var neg = false;
    if s[0] == '-' { neg = true; i = 1; } else if s[0] == '+' { i = 1; }
    var v = 0;
    while s[i] >= '0' && s[i] <= '9' {
        v = v * 10 + (s[i] - '0') as i64;
        i += 1;
    }
    if neg { return -v; }
    return v;
}

// ---------------------------------------------------------------- buffered output

const OUT_CAP = 8192;
var out_buf: [OUT_CAP]u8;
var out_len: i64;

// Write buffered output to stdout now. Happens automatically at exit and before reading input.
fn flush() {
    if out_len > 0 {
        sys_write(STDOUT, &out_buf, out_len);
        out_len = 0;
    }
}

fn print_bytes(s: *u8, n: i64) {
    if n > OUT_CAP - out_len {
        flush();
        if n >= OUT_CAP {
            sys_write(STDOUT, s, n);
            return;
        }
    }
    mem_copy(&out_buf[out_len], s, n);
    out_len += n;
}

fn print_char(c: u8) {
    if out_len == OUT_CAP { flush(); }
    out_buf[out_len] = c;
    out_len += 1;
}

fn print_str(s: *u8) { print_bytes(s, strlen(s)); }

fn print_uint(x: u64) {
    var buf: [24]u8 = undefined;
    var i = 24;
    var v = x;
    loop {
        let q = v / 10;
        i -= 1;
        buf[i] = (v - q * 10) as u8 + '0';
        v = q;
        if v == 0 { break; }
    }
    print_bytes(&buf[i], 24 - i);
}

fn print_int(x: i64) {
    if x < 0 {
        print_char('-');
        print_uint(0 - x as u64);
    } else {
        print_uint(x as u64);
    }
}

fn print_hex(x: u64) {
    var buf: [18]u8 = undefined;
    var i = 18;
    var v = x;
    loop {
        let d = (v & 15) as u8;
        i -= 1;
        if d < 10 { buf[i] = d + '0'; } else { buf[i] = d - 10 + 'a'; }
        v >>= 4;
        if v == 0 { break; }
    }
    buf[i - 1] = 'x';
    buf[i - 2] = '0';
    print_bytes(&buf[i - 2], 20 - i);
}

fn print_bool(b: bool) {
    if b { print_bytes("true", 4); } else { print_bytes("false", 5); }
}

// Print `x` with exactly `digits` digits after the decimal point (0 to 18).
fn print_fixed(x: f64, digits: i64) {
    var nd = digits; // the fraction is built in a 64-bit integer: 18 digits is the most that fits
    if nd > 18 { nd = 18; }
    if nd < 0 { nd = 0; }
    if x != x {
        print_bytes("nan", 3);
        return;
    }
    var v = x;
    if v < 0.0 {
        print_char('-');
        v = -v;
    }
    if v > 1.7976931348623157e308 {
        print_bytes("inf", 3);
        return;
    }
    var exponent = 0;
    while v >= 18446744073709551616.0 { // too large for a 64-bit integer: switch to scientific notation
        v /= 10.0;
        exponent += 1;
    }
    var scale: u64 = 1;
    for i in 0..nd { scale *= 10; }
    var whole = v as u64;
    var frac = ((v - whole as f64) * scale as f64 + 0.5) as u64;
    if frac >= scale {
        whole += 1;
        frac -= scale;
    }
    print_uint(whole);
    if nd > 0 {
        var buf: [20]u8 = undefined;
        var i = nd;
        while i > 0 {
            let q = frac / 10;
            i -= 1;
            buf[i] = (frac - q * 10) as u8 + '0';
            frac = q;
        }
        print_char('.');
        print_bytes(&buf, nd);
    }
    if exponent > 0 {
        print_char('e');
        print_int(exponent);
    }
}

// Print `x` with up to 6 decimals, dropping trailing zeros: 2, 0.5, 3.141593.
// Values of 1e15 and above use scientific notation: 1.5e20.
fn print_float(x: f64) {
    if x != x {
        print_bytes("nan", 3);
        return;
    }
    var v = x;
    if v < 0.0 {
        print_char('-');
        v = -v;
    }
    if v > 1.7976931348623157e308 {
        print_bytes("inf", 3);
        return;
    }
    var exponent = 0;
    if v >= 1.0e15 {
        while v >= 10.0 {
            v /= 10.0;
            exponent += 1;
        }
    }
    var whole = v as u64;
    var frac = ((v - whole as f64) * 1000000.0 + 0.5) as u64;
    if frac >= 1000000 {
        whole += 1;
        frac -= 1000000;
    }
    print_uint(whole);
    if frac != 0 {
        var buf: [6]u8 = undefined;
        var len = 6;
        var i = 6;
        while i > 0 {
            let q = frac / 10;
            i -= 1;
            buf[i] = (frac - q * 10) as u8 + '0';
            frac = q;
        }
        while buf[len - 1] == '0' { len -= 1; }
        print_char('.');
        print_bytes(&buf, len);
    }
    if exponent > 0 {
        print_char('e');
        print_int(exponent);
    }
}

// Unbuffered message on stderr.
fn eprint(s: *u8) {
    flush();
    sys_write(STDERR, s, strlen(s));
}

// ---------------------------------------------------------------- buffered input

const IN_CAP = 8192;
var in_buf: [IN_CAP]u8;
var in_pos: i64;
var in_len: i64;

// Next byte of stdin, or -1 at end of input.
fn read_byte() i64 {
    if in_pos == in_len {
        flush();
        in_len = sys_read(STDIN, &in_buf, IN_CAP);
        in_pos = 0;
        if in_len <= 0 {
            in_len = 0;
            return -1;
        }
    }
    let c = in_buf[in_pos];
    in_pos += 1;
    return c as i64;
}

// Read one line into `buf` (at most cap-1 bytes, NUL-terminated, newline dropped).
// Returns its length, or -1 at end of input.
fn read_line(buf: *u8, cap: i64) i64 {
    var n = 0;
    loop {
        let c = read_byte();
        if c < 0 {
            if n == 0 { return -1; }
            break;
        }
        if c == '\n' { break; }
        if n < cap - 1 {
            buf[n] = c as u8;
            n += 1;
        }
    }
    buf[n] = 0;
    return n;
}

// ---------------------------------------------------------------- heap
//
// A small size-class allocator. Every block is a power of two in size and
// starts with a 16-byte header holding its class; freed blocks go on a
// per-class free list. Memory comes from the kernel in 1 MiB chunks, and
// blocks of 1 MiB or more are mapped and unmapped individually.

const HEAP_CHUNK = 1 << 20;
const HEAP_HEADER = 16;
var heap_free: [48]*void;
var heap_cur: *u8;
var heap_end: *u8;

// Allocate `size` bytes (16-byte aligned). Never returns null: panics when out of memory.
fn alloc(size: i64) *void {
    var cls = 5;
    while (1 << cls) < size + HEAP_HEADER { cls += 1; }
    let bytes = 1 << cls;
    var blk = heap_free[cls] as *i64;
    if blk != null {
        heap_free[cls] = *(blk as **void);
    } else if bytes >= HEAP_CHUNK {
        blk = sys_mmap(bytes);
        if blk == null { panic("out of memory"); }
    } else {
        if heap_end - heap_cur < bytes {
            heap_cur = sys_mmap(HEAP_CHUNK);
            if heap_cur == null { panic("out of memory"); }
            heap_end = heap_cur + HEAP_CHUNK;
        }
        blk = heap_cur as *i64;
        heap_cur += bytes;
    }
    blk[0] = cls;
    return blk as *u8 + HEAP_HEADER;
}

// Like `alloc`, but the memory is zero-filled.
fn alloc_zeroed(size: i64) *void {
    let p: *u8 = alloc(size);
    mem_fill(p, 0, size);
    return p;
}

// Release a block obtained from `alloc`. Freeing null does nothing.
fn free(p: *void) {
    if p == null { return; }
    let blk = (p as *u8 - HEAP_HEADER) as *i64;
    let cls = blk[0];
    if (1 << cls) >= HEAP_CHUNK {
        sys_munmap(blk, 1 << cls);
        return;
    }
    *(blk as **void) = heap_free[cls];
    heap_free[cls] = blk;
}

// Grow or shrink a block, keeping its contents. `realloc(null, n)` allocates.
fn realloc(p: *void, size: i64) *void {
    if p == null { return alloc(size); }
    let blk = (p as *u8 - HEAP_HEADER) as *i64;
    let have = (1 << blk[0]) - HEAP_HEADER;
    if size <= have { return p; }
    let q: *u8 = alloc(size);
    mem_copy(q, p as *u8, have);
    free(p);
    return q;
}
