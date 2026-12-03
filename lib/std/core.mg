// std/core - the Magnesium runtime, written in Magnesium and loaded automatically.
//
// There is no C library underneath: everything here is built on the
// `syscall` primitive and talks to the kernel directly.

const STDIN = 0;
const STDOUT = 1;
const STDERR = 2;

// ---------------------------------------------------------------- system calls
// Each returns the kernel's result; errors come back as negative numbers.
// System call numbers: macOS uses the same (BSD) numbers on both architectures;
// Linux on aarch64 uses the generic table (contracts in docs/internals.md), where
// several calls only exist in their *at form (openat instead of open, ...).

fn sys_read(fd: i64, buf: *u8, len: i64) i64 {
    if OS_MACOS { return syscall(0x2000003, fd, buf, len); }
    if ARCH_AARCH64 { return syscall(63, fd, buf, len); }
    return syscall(0, fd, buf, len);
}

fn sys_write(fd: i64, buf: *u8, len: i64) i64 {
    if OS_MACOS { return syscall(0x2000004, fd, buf, len); }
    if ARCH_AARCH64 { return syscall(64, fd, buf, len); }
    return syscall(1, fd, buf, len);
}

// flags: 0 = read only, 1 = write only, 2 = read/write
fn sys_open(path: *u8, flags: i64, mode: i64) i64 {
    if OS_MACOS { return syscall(0x2000005, path, flags, mode); }
    if ARCH_AARCH64 { return syscall(56, -100, path, flags, mode); } // openat(AT_FDCWD, ...)
    return syscall(2, path, flags, mode);
}

fn sys_close(fd: i64) i64 {
    if OS_MACOS { return syscall(0x2000006, fd); }
    if ARCH_AARCH64 { return syscall(57, fd); }
    return syscall(3, fd);
}

fn sys_exit(code: i64) {
    if OS_MACOS { syscall(0x2000001, code); } else if ARCH_AARCH64 { syscall(94, code); } else { syscall(231, code); }
}

// Map `len` bytes of fresh, zeroed, readable and writable memory. Null on failure.
fn sys_mmap(len: i64) *void {
    var r: i64;
    if OS_MACOS { r = syscall(0x20000c5, 0, len, 3, 0x1002, -1, 0); }
    else if ARCH_AARCH64 { r = syscall(222, 0, len, 3, 0x22, -1, 0); }
    else { r = syscall(9, 0, len, 3, 0x22, -1, 0); }
    if r < 0 && r > -4096 { return null; }
    return r as *void;
}

fn sys_munmap(p: *void, len: i64) i64 {
    if OS_MACOS { return syscall(0x2000049, p, len); }
    if ARCH_AARCH64 { return syscall(215, p, len); }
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

// ================================================================ heap: Ribbon
//
// Ribbon is the allocator behind alloc, alloc_zeroed, realloc and free. It is
// single-threaded (Magnesium has no threads). docs/heap.md describes the
// design in full; this comment is the map.
//
// Tiers, chosen by the requested size n (each block also carries an 8-byte
// canary, so n + 8 bytes are needed):
//
//   slabs       n + 8 <= 16 KiB: 176 size classes; a slab is a run of pages
//               cut into equal slots. Nothing is stored in front of a block:
//               its size is known from the page it is in ("big bag of
//               pages", BiBOP), so an overflow cannot reach allocator data.
//   page runs   up to 1 MiB: 4 MiB chunks are divided into runs of 4 KiB
//               pages; each block is a run of its own (96 more size classes
//               above 16 KiB round the run length).
//   huge        above 1 MiB: one mapping per block, with guard pages.
//
// The 272 size classes: 16-byte steps up to 2 KiB, then 16 classes per power
// of two (each at most 1/17 = 5.9% bigger than the request it serves) up to
// 1 MiB. rb_class_of computes a class with a shift or one table lookup.
//
// Twelve kinds of bin, each with one job (docs/heap.md has the table, the
// counterparts in glibc, and the life of a block through them):
//
//   speed        front cache, full slabs, empty slabs, unsorted runs,
//                retained huge, zeroed
//   memory       partial slabs (fullest first), run bins (best fit,
//                coalescing), decommitted runs, tiny bitmap
//   safety       quarantine, condemned (and tiny bitmap: no in-band list)
//
// All metadata (the allocator state, chunk descriptors, run records, the
// address map) lives in separate mappings, never next to user data. The only
// things stored inside blocks are the canary after the user's bytes (with the
// requested size, protected by a keyed hash), the encoded next pointer of a
// free slot, and poison bytes in freed blocks. Each is checked, so damage to
// it is reported instead of trusted.
//
// The heap's pages are 4 KiB everywhere; the kernel's may be 16 or 64 KiB.
// Everything the heap asks of the kernel covers whole kernel pages, and is
// checked to ("heap: system calls").
//
// What it catches, and what it does not, is in docs/heap.md: this is allocator
// hardening, not memory safety. Raw pointers stay raw.

// ---------------------------------------------------------------- heap: public API

// Modes for heap_set_mode (and the MG_HEAP environment variable). Fast is the default.
const HEAP_FAST = 0;
const HEAP_STRICT = 1;      // full canaries and poison, big quarantine, junk fill, periodic heap_check
const HEAP_PARANOID = 3;    // strict, and heap_check() before every operation
const HEAP_CONTINUE = 4;    // report heap errors and keep going (damaged blocks are condemned)

// How one kind of bin is doing: what it holds now, and how often it was used.
struct HeapBin {
    count: i64,   // blocks, slabs, runs or mappings in the bin now
    bytes: i64,   // bytes they cover
    hits: i64,    // times the bin did its job (docs/heap.md says what counts for each kind)
}

struct HeapStats {
    in_use: i64,          // bytes requested by the live blocks
    allocated: i64,       // bytes of the slots, runs and mappings holding them
    live: i64,            // number of live blocks
    mapped: i64,          // readable and writable bytes mapped from the kernel, metadata included
    metadata: i64,        // of which metadata (allocator state, chunk descriptors, records, address map)
    reserved: i64,        // inaccessible address space: guard pages and alignment of huge blocks
    peak_mapped: i64,     // the highest `mapped` so far
    clean: i64,           // bytes of free chunk pages that hold no memory (decommitted or never touched)
    fragmentation: i64,   // percent of the memory behind the heap (mapped - metadata - clean) not holding requested bytes
    allocs: i64,          // calls of alloc and alloc_zeroed (and realloc that moves)
    frees: i64,
    reallocs: i64,
    mmaps: i64,           // system calls that mapped memory
    munmaps: i64,         // system calls that unmapped memory
    decommits: i64,       // runs of pages handed back to the kernel
    chunks: i64,          // 4 MiB chunks mapped
    slabs: i64,           // slabs in use
    slabs_created: i64,   // slabs made from fresh pages so far
    large: i64,           // live page-run blocks
    huge: i64,            // live huge blocks
    guarded: i64,         // huge mappings (live or retained) with guard pages
    errors: i64,          // heap errors reported (only grows in continue mode)
    zero_skipped: i64,    // bytes alloc_zeroed did not have to clear
    mode: i64,            // HEAP_* flags in effect
    kernel_secret: bool,  // the per-process secret came from the kernel (false: weak fallback)
    page: i64,            // the kernel's page size: every request to the kernel covers whole pages of it
    kernel_page: i64,     // the same, unless heap_set_page or MG_HEAP_PAGE simulates bigger pages than the kernel's
    misaligned: i64,      // requests to the kernel refused because they were not whole pages (a heap bug: always 0)
    front: HeapBin,       // per-class front caches; hits: allocations served
    partial: HeapBin,     // slabs with some free slots; hits: chosen as a class's current slab
    full: HeapBin,        // slabs without free slots; hits: slabs that filled up
    empty: HeapBin,       // completely free slabs kept for reuse; hits: reused
    tiny: HeapBin,        // 16- and 32-byte slabs allocated by bitmap; hits: blocks from it
    unsorted: HeapBin,    // recently freed page runs; hits: exact-size reuses
    runs: HeapBin,        // free page runs with memory behind them; hits: best fits
    decommitted: HeapBin, // free page runs handed back to the kernel; hits: reused
    retained: HeapBin,    // freed huge mappings kept; hits: reused without mmap
    zeroed: HeapBin,      // slabs with known-zero slots; hits: alloc_zeroed that skipped clearing
    quarantine: HeapBin,  // freed blocks waiting; hits: blocks that left it
    condemned: HeapBin,   // damaged blocks taken out of use for good; hits: blocks condemned
}

struct HeapClassStats {
    size: i64,            // slot size of the class (for page-run classes: the rounded block size)
    slab_pages: i64,      // pages per slab (page-run classes: pages per block)
    slots: i64,           // slots per slab (page-run classes: 1)
    slabs: i64,           // slabs of the class in use
    live: i64,            // live blocks of the class
    avail: i64,           // slots that can be handed out (free lists, never-used slots)
    front: i64,           // blocks in its front cache
    partial: i64,         // slabs on its partial, full and empty lists
    full: i64,
    empty: i64,
    zero: i64,            // never-used slots known to be zero
}

// ---------------------------------------------------------------- heap: constants

const RB_PAGE = 4096;                   // the heap's own page, whatever the kernel's (rb.os_page) is
const RB_PAGE_SHIFT = 12;
const RB_CHUNK_SHIFT = 22;
const RB_CHUNK = 1 << 22;               // 4 MiB, aligned to its size
const RB_CHUNK_PAGES = 1024;
const RB_GRAN_SHIFT = 4;                // the state map has 2 bits per 16-byte granule
const RB_STATE_WORDS = 8192;            // 262144 granules * 2 bits / 64

const RB_NCLASS = 272;                  // 128 classes of 16..2048, then 16 per power of two up to 1 MiB
const RB_NSLAB = 176;                   // the first 176 (up to 16 KiB) are slab classes
const RB_FINE = 128;
const RB_SMALL_MAX = 16384;             // largest slab slot
const RB_LARGE_MAX = 1 << 20;           // largest page-run block; above it, blocks are huge
const RB_CANARY = 8;                    // bytes after every block: fill and the trailer
const RB_TINY_MAX = 32;                 // slabs of 16- and 32-byte slots use the bitmap
const RB_FC_CAP = 16;                   // front cache entries per class (at most) ...
const RB_FC_CLASS_BYTES = 32768;        // ... and at most this many bytes per class ...
const RB_FC_TOTAL = 1048576;            // ... and in all
const RB_QMAX = 4096;                   // quarantine ring size (strict mode uses all of it)
const RB_QFAST = 64;                    // fast mode: quarantine of 64 blocks ...
const RB_QFAST_BYTES = 1048576;         // ... or 1 MiB
const RB_QSTRICT_BYTES = 16777216;      // strict mode: 4096 blocks or 16 MiB
const RB_POISON_FAST = 64;              // fast mode poisons and checks the first 64 bytes
const RB_JUNK: u8 = 0xa5;               // strict mode fills new blocks with this ...
const RB_JUNK_MAX = 65536;              // ... up to this many bytes of each (page runs and huge blocks)
const RB_EMPTY_PER_CLASS = 4;           // empty slabs kept per class ...
const RB_EMPTY_BYTES = 4194304;         // ... and in all
const RB_UNSORTED_MAX = 16;             // runs in the unsorted bin
const RB_DIRTY_KEEP = 256;              // free pages with memory behind them never purged (1 MiB)
const RB_DIRTY_CAP = 4096;              // ... purged at once above 16 MiB plus a quarter of the heap
const RB_DECAY_FREES = 262144;          // one decay epoch: this many calls of free
const RB_KEEP_CHUNKS = 1;               // completely free chunks kept mapped
const RB_RETAIN_N = 4;                  // freed huge mappings kept ...
const RB_RETAIN_BYTES = 33554432;       // ... and their total size (32 MiB)
const RB_GUARD_MAX = 1024;              // huge mappings with guard pages (3 kernel mappings each)
const RB_NCOND = 64;                    // condemned blocks remembered by address (more are counted)
const RB_CHECK_SLACK = 1024;            // strict mode: heap_check at least 1024 operations apart
const RB_MODE_SET = 0x100;              // rb_mode_req: heap_set_mode was called
const RB_PAGE_REQ = 16;                 // rb_mode_req >> 16: the page size heap_set_page asked for (0: none)

// Feature switches for the bins that exist to save time or memory: set one to
// false to measure what it buys (docs/heap.md, "Costs"). The safety bins
// (quarantine, condemned) and the tiers themselves are not optional.
const RB_USE_FRONT = true;              // front cache
const RB_USE_FULLEST = true;            // partial slabs: pick the fullest, not the first
const RB_USE_FULL = true;               // keep full slabs off the partial list
const RB_USE_EMPTY = true;              // empty-slab bin
const RB_USE_TINY = true;               // bitmap slabs for 16- and 32-byte slots
const RB_USE_UNSORTED = true;           // unsorted bin for freed page runs
const RB_USE_RETAIN = true;             // retained huge mappings
const RB_USE_ZEROED = true;             // let alloc_zeroed skip memory known to be zero
const RB_USE_DECOMMIT = true;           // hand free pages back to the kernel

// block states in the state map (2 bits per 16-byte granule of a chunk)
const RB_S_NONE: u64 = 0;               // not the start of a block (interior, never used, free page)
const RB_S_FREE: u64 = 1;               // a slot its slab can hand out: on the free list, or free in the tiny bitmap
const RB_S_LIVE: u64 = 2;               // allocated
const RB_S_HELD: u64 = 3;               // freed but held: quarantine, front cache, or condemned

// run kinds
const RB_RUN_FREE = 1;                  // in the run bins or the decommitted bins
const RB_RUN_UNSORTED = 2;
const RB_RUN_SLAB = 3;
const RB_RUN_LARGE = 4;

// which list a run is on
const RB_L_NONE = 0;
const RB_L_CUR = 1;
const RB_L_PARTIAL = 2;
const RB_L_FULL = 3;
const RB_L_EMPTY = 4;
const RB_L_DIRTY = 5;
const RB_L_CLEAN = 6;
const RB_L_UNSORTED = 7;

// what an address-map entry points at (the first field of both records)
const RB_META_CHUNK = 0x6b6e756863627221;
const RB_META_HUGE = 0x6567756862627221;

// huge block states
const RB_H_LIVE = 1;
const RB_H_RETAINED = 2;
const RB_H_CONDEMNED = 3;

// ---------------------------------------------------------------- heap: data structures

// A run of pages inside a chunk: a slab, a large block, or free pages.
// Records come from a pool in their own mapping.
struct RbRun {
    next: *RbRun,          // links of the list the run is on
    prev: *RbRun,
    chunk: *RbChunk,
    start: *u8,            // first byte (page aligned)
    npages: i64,
    kind: i64,             // RB_RUN_*
    where: i64,            // RB_L_*
    zero: bool,            // slab: never-used slots are known to be zero
    tiny: bool,            // slab: allocated through the state bitmap, no free list
    cls: i64,              // slab: size class
    slot: i64,             // slab: slot size
    nslots: i64,
    avail: i64,            // slab: slots that can be handed out now
    nlist: i64,            // slab: slots on the in-band free list
    free: *u8,             // slab: first slot of the free list (kept here, out of line)
    fresh: i64,            // slab: never-used slots handed out so far
    pkey: u64,             // slab: key of the permutation that orders never-used slots
    pbits: i64,            // slab: the permutation works on pbits-bit numbers
    lost: i64,             // slab: slots cut off a corrupted free list (continue mode)
}

struct RbList {
    head: *RbRun,
    tail: *RbRun,
    n: i64,
}

// The descriptor of one 4 MiB chunk, in its own mapping.
struct RbChunk {
    kind: i64,                          // RB_META_CHUNK
    base: *u8,
    next: *RbChunk,
    prev: *RbChunk,
    empty: bool,                        // all 1024 pages are one free run
    page: [RB_CHUNK_PAGES]*RbRun,       // every page of a run in use; first and last page of a free run
    dirty: [16]u64,                     // pages that may hold non-zero bytes
    state: [RB_STATE_WORDS]u64,         // 2 bits per granule: RB_S_*
}

// A huge block: its own mapping, normally with a guard page on each side.
struct RbHuge {
    kind: i64,              // RB_META_HUGE
    next: *RbHuge,
    prev: *RbHuge,
    map: *u8,               // the whole mapping
    map_len: i64,
    base: *u8,              // the first 4 MiB boundary in it: registered in the address map
    reg_len: i64,
    data: *u8,              // readable and writable pages (after the leading guard page)
    data_len: i64,
    user: *u8,              // the block, placed so that it ends right before the trailing guard
    size: i64,              // requested size
    state: i64,             // RB_H_*
    guarded: bool,
}

struct RbHList {
    head: *RbHuge,
    tail: *RbHuge,
    n: i64,
}

// A pool of fixed-size metadata records.
struct RbPool {
    free: *u8,
    cur: *u8,
    end: *u8,
    size: i64,
}

struct RbClass {
    size: i64,             // slot size
    pages: i64,            // pages per slab (page-run classes: per block)
    nslots: i64,
    fc_max: i64,           // front cache capacity for this class
    cur: *RbRun,           // the slab allocations come from
    partial: RbList,
    full: RbList,
    empty: RbList,
    fc_n: i64,
    fc: [RB_FC_CAP]*u8,
    live: i64,
    slabs: i64,
}

// All of the allocator's state. It lives in a mapping of its own, made on the
// first allocation, so a program that never allocates carries none of it.
struct Ribbon {
    mode: i64,
    strict: bool,
    paranoid: bool,
    cont: bool,
    checks: bool,          // strict or paranoid: rb_op_check runs on every operation
    checking: bool,        // inside heap_check (it must not recurse)
    weak_secret: bool,     // the kernel gave no random bytes
    secret: u64,
    rng: u64,
    pbyte: u8,             // poison byte
    pword: u64,
    fbyte: u8,             // canary fill byte
    fword: u64,
    qcap: i64,
    qmaxb: i64,
    ops: i64,              // strict mode: operations since the last heap_check
    // the kernel's pages ("heap: system calls")
    os_page: i64,          // every request to the kernel covers whole pages of this size
    os_pages: i64,         // the same in RB_PAGE units
    kpage: i64,            // the kernel's real page size (smaller than os_page when bigger pages are simulated)
    misaligned: i64,       // requests refused by rb_aligned
    // results passed out of the inner functions
    took_fresh: bool,
    got_zero: bool,
    run_recycled: bool,
    b_kind: i64,
    b_run: *RbRun,
    b_chunk: *RbChunk,
    b_huge: *RbHuge,
    b_slot: i64,
    b_size: i64,
    b_corrupt: bool,
    ck_problems: i64,
    ck_live: i64,
    // floor(log2(x)) + 11 for x < 512: rb_class_of looks up the power of two here
    k_of: [512]u8,
    // the address map: 2048 tables of 16384 entries, one per 4 MiB of address space
    radix: [2048]**i64,
    cls: [RB_NCLASS]RbClass,
    // page runs
    dirty_bins: [RB_CHUNK_PAGES + 1]RbList,
    dirty_mask: [17]u64,
    clean_bins: [RB_CHUNK_PAGES + 1]RbList,
    clean_mask: [17]u64,
    dirty_pages: i64,
    clean_pages: i64,
    dirty_low: i64,        // the fewest dirty free pages since the last decay epoch
    unsorted: RbList,
    unsorted_pages: i64,
    chunks: *RbChunk,
    nchunks: i64,
    empty_chunks: i64,
    keep_chunks: i64,
    run_pool: RbPool,
    huge_pool: RbPool,
    // huge blocks
    huge_live: RbHList,
    retained: RbHList,
    retained_bytes: i64,
    guarded: i64,
    // quarantine ring and condemned blocks
    q: [RB_QMAX]*u8,
    qhead: i64,
    qn: i64,
    qbytes: i64,
    cond: [RB_NCOND]*u8,
    ncond: i64,
    cond_bytes: i64,
    // statistics
    live: i64,
    in_use: i64,
    allocated: i64,
    mapped: i64,
    meta: i64,
    reserved: i64,
    peak: i64,
    allocs: i64,
    frees: i64,
    reallocs: i64,
    mmaps: i64,
    munmaps: i64,
    decommits: i64,
    slabs: i64,
    slabs_created: i64,
    large: i64,
    huge: i64,
    errors: i64,
    fc_total: i64,
    fc_bytes: i64,
    empty_slabs: i64,
    empty_bytes: i64,
    h_front: i64,
    h_partial: i64,
    h_full: i64,
    h_empty: i64,
    h_tiny: i64,
    h_unsorted: i64,
    h_runs: i64,
    h_clean: i64,
    h_retain: i64,
    h_zeroed: i64,
    zeroed_bytes: i64,
    h_quar: i64,
    h_cond: i64,
}

var rb: *Ribbon;           // null until the first allocation
var rb_mode_req: i64;      // heap_set_mode's choice, with RB_MODE_SET; heap_set_page's << RB_PAGE_REQ

// The entry stub stores its stack pointer here (the compiler does so only when
// this variable is used): [0] is argc, then argv, a null, the environment, a
// null, and on Linux the auxiliary vector.
var rt_entry_sp: *i64;

// ---------------------------------------------------------------- heap: system calls
//
// The heap's own page is 4 KiB (RB_PAGE) on every system: slabs and page runs
// are made of those. The kernel's page may be bigger: 16 KiB for arm64
// programs on macOS and on some Linux systems (Raspberry Pi 5, Asahi), 64 KiB
// on others. A request about memory the heap already has (munmap, mprotect,
// madvise, mmap over it) must cover whole kernel pages: Linux and xnu refuse a
// start that is not aligned to one, and round a length up to whole pages,
// which would reach into the neighbouring memory (madvise would zero a block in
// use). rb.os_page is the kernel's page size: from the auxiliary vector on
// Linux (AT_PAGESZ), 16 KiB for arm64 and 4 KiB for x86-64 on macOS (which
// has no auxiliary vector). Every request is checked against it before it is
// made (rb_aligned), so a mistake is refused instead of corrupting memory.
//
// Bigger pages can be tried on a machine with small ones: heap_set_page or
// MG_HEAP_PAGE makes os_page bigger than the kernel's real page (rb.kpage).
// The heap then aligns everything it asks for to os_page, rb_mmap gives it
// mappings aligned to os_page as such a kernel would, and a request that is
// not aligned is reported in every mode, so tests show it.

// The kernel's page size (above). AT_PAGESZ is type 6 in the (type, value)
// pairs after the environment; a value that is not a power of two from 4 KiB
// to 4 MiB is ignored (there is no such kernel).
fn rb_kernel_page() i64 {
    if OS_MACOS {
        if ARCH_AARCH64 { return 16384; }
        return RB_PAGE;
    }
    var v = rt_entry_sp;
    if v == null { return RB_PAGE; }
    v = v + v[0] + 2;                   // the environment
    while v[0] != 0 { v = v + 1; }
    v = v + 1;                          // the auxiliary vector, ended by type 0
    while v[0] != 0 {
        if v[0] == 6 {
            let n = v[1];
            if n > RB_PAGE && n <= RB_CHUNK && n & (n - 1) == 0 { return n; }
            return RB_PAGE;
        }
        v = v + 2;
    }
    return RB_PAGE;
}

// Can the heap work with pages of `size` bytes on a kernel whose pages are
// `kpage` bytes? A power of two, a multiple of the kernel's, at most a chunk.
fn rb_page_ok(size: i64, kpage: i64) bool {
    return size >= kpage && size <= RB_CHUNK && size & (size - 1) == 0;
}

fn rb_round_page(n: i64) i64 { return (n + rb.os_page - 1) & ~(rb.os_page - 1); }

// The first page (an RB_PAGE index in a chunk) at or after page i, and at or
// before it, where a kernel page starts. With 4 KiB kernel pages, i itself.
fn rb_kp_up(i: i64) i64 { return (i + rb.os_pages - 1) & ~(rb.os_pages - 1); }
fn rb_kp_down(i: i64) i64 { return i & ~(rb.os_pages - 1); }

// Is [p, p + len) whole kernel pages? A request that is not is a bug in the
// heap: it is not made, and it is counted (heap_stats().misaligned); strict
// and paranoid modes report it as a heap error, and so does every mode when
// bigger pages are simulated (heap_set_page, MG_HEAP_PAGE).
fn rb_aligned(p: *u8, len: i64, op: *u8) bool {
    if ((p as i64) | len) & (rb.os_page - 1) == 0 && len > 0 { return true; }
    rb.misaligned += 1;
    if rb.checks || rb.os_page > rb.kpage {
        rb_err_begin();
        rt_msg_str(op);
        rt_msg_str(" of a range that is not whole pages of the kernel's (");
        rt_msg_int(rb.os_page);
        rt_msg_str(" bytes) was refused (a bug in the heap)");
        rb_err_end(null);
    }
    return false;
}

// The system calls themselves, unchecked. mmap of anonymous private memory;
// with `fixed`, it replaces whatever is at `addr` (which is how pages are
// handed back on macOS). Null on failure.
fn rb_sys_mmap(addr: *u8, len: i64, prot: i64, fixed: bool) *u8 {
    var r: i64;
    if OS_MACOS {
        var fl = 0x1002;                // MAP_ANON | MAP_PRIVATE
        if fixed { fl |= 0x10; }        // MAP_FIXED
        r = syscall(0x20000c5, addr, len, prot, fl, -1, 0);
    } else {
        var fl = 0x22;                  // MAP_PRIVATE | MAP_ANONYMOUS
        if fixed { fl |= 0x10; }
        if ARCH_AARCH64 { r = syscall(222, addr, len, prot, fl, -1, 0); }
        else { r = syscall(9, addr, len, prot, fl, -1, 0); }
    }
    if r < 0 && r > -4096 { return null; }
    return r as *u8;
}

fn rb_sys_munmap(p: *u8, len: i64) {
    if OS_MACOS { syscall(0x2000049, p, len); } else if ARCH_AARCH64 { syscall(215, p, len); } else { syscall(11, p, len); }
}

// mmap, checked: `len` whole pages, and with `fixed`, `addr` aligned to one.
// With simulated bigger pages, a new mapping is aligned to them (by mapping
// more and cutting off the ends), as a kernel with such pages would give it.
fn rb_mmap(addr: *u8, len: i64, prot: i64, fixed: bool) *u8 {
    if !rb_aligned(addr, len, "mmap") { return null; }
    if fixed || rb.os_page == rb.kpage { return rb_sys_mmap(addr, len, prot, fixed); }
    let extra = rb.os_page - rb.kpage;
    let raw = rb_sys_mmap(null, len + extra, prot, false);
    if raw == null { return null; }
    let p = (((raw as u64) + ((rb.os_page - 1) as u64)) & ~((rb.os_page - 1) as u64)) as *u8;
    if p > raw { rb_sys_munmap(raw, p - raw); }
    if raw + extra > p { rb_sys_munmap(p + len, (raw + extra) - p); }
    return p;
}

fn rb_munmap(p: *u8, len: i64) {
    if !rb_aligned(p, len, "munmap") { return; }
    rb_sys_munmap(p, len);
    rb.munmaps += 1;
}

fn rb_mprotect(p: *u8, len: i64, prot: i64) bool {
    if !rb_aligned(p, len, "mprotect") { return false; }
    if OS_MACOS { return syscall(0x200004a, p, len, prot) == 0; }
    if ARCH_AARCH64 { return syscall(226, p, len, prot) == 0; }
    return syscall(10, p, len, prot) == 0;
}

fn rb_note_mapped(len: i64) {
    rb.mmaps += 1;
    rb.mapped += len;
    if rb.mapped > rb.peak { rb.peak = rb.mapped; }
}

// Fresh, zeroed, readable and writable memory for metadata (`len` rounded up
// to whole kernel pages, which rb_round_page gives callers that unmap it
// later); panics when there is none.
fn rb_map_meta(len: i64) *u8 {
    let n = rb_round_page(len);
    let p = rb_mmap(null, n, 3, false);
    if p == null { panic("out of memory"); }
    rb_note_mapped(n);
    rb.meta += n;
    return p;
}

fn rb_unmap(p: *u8, len: i64) {
    rb_munmap(p, len);
    rb.mapped -= len;
}

// Map `len` bytes (a multiple of 4 MiB) aligned to 4 MiB: map 4 MiB more and
// cut off the misaligned ends (whole kernel pages: the mapping starts at a
// kernel page and 4 MiB is a multiple of one). The cuts are not counted in the
// statistics (how many are needed depends on where the kernel put the
// mapping, and the counts are meant to be the same on every run); null on
// failure.
fn rb_map_aligned(len: i64, prot: i64) *u8 {
    let raw = rb_mmap(null, len + RB_CHUNK, prot, false);
    if raw == null { return null; }
    let base = (((raw as u64) + (RB_CHUNK - 1)) & ~((RB_CHUNK - 1) as u64)) as *u8;
    let lead = base - raw;
    if lead > 0 && rb_aligned(raw, lead, "munmap") { rb_sys_munmap(raw, lead); }
    if rb_aligned(base + len, RB_CHUNK - lead, "munmap") { rb_sys_munmap(base + len, RB_CHUNK - lead); }
    return base;
}

// Hand pages back to the kernel but keep the address range: the next touch
// gets fresh zero pages. Linux: madvise(MADV_DONTNEED), which for private
// anonymous memory frees the pages at once and guarantees zeros after.
// macOS: its MADV_DONTNEED and MADV_FREE may keep the contents, so the range
// is replaced by a new anonymous mapping (mmap MAP_FIXED), which does both.
// Either call works on whole kernel pages, so the range must be whole pages
// (rb_purge hands back only the kernel pages that lie wholly in a free run).
// tests/cases/heap_decommit.mg checks both systems with mincore.
fn rb_decommit(p: *u8, len: i64) bool {
    if !rb_aligned(p, len, "decommit") { return false; }
    var ok: bool;
    if OS_MACOS { ok = rb_sys_mmap(p, len, 3, true) == p; }
    else if ARCH_AARCH64 { ok = syscall(233, p, len, 4) == 0; }
    else { ok = syscall(28, p, len, 4) == 0; }
    if ok { rb.decommits += 1; }
    return ok;
}

// Random bytes from the kernel: getrandom on Linux (syscall 318, aarch64 278, with
// GRND_NONBLOCK, so a process started before the kernel's pool is seeded gets
// the fallback instead of waiting), getentropy on macOS (SYS_getentropy = 500
// in <sys/syscall.h>; at most 256 bytes; returns 0).
fn rb_entropy(buf: *u8, n: i64) bool {
    if OS_MACOS { return syscall(0x20001f4, buf, n) == 0; }
    if ARCH_AARCH64 { return syscall(278, buf, n, 1) == n; }
    return syscall(318, buf, n, 1) == n;
}

// ---------------------------------------------------------------- heap: small helpers

// splitmix64's finalizer: a good 64-bit mixing function.
fn rb_mix64(x: u64) u64 {
    var z = x + 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) * 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

// xorshift64: slot permutation keys and the tiny bitmap's starting points.
fn rb_rand() u64 {
    var x = rb.rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rb.rng = x;
    return x;
}

// The number of trailing zero bits of x (x != 0): the lowest set bit, converted
// to a double, has the bit number as its exponent.
fn rb_ctz(x: u64) i64 {
    var f = (x & (0 - x)) as f64;
    let bits = *(&f as *u64);
    return ((bits >> 52) as i64) - 1023;
}

fn rb_min(a: i64, b: i64) i64 {
    if a < b { return a; }
    return b;
}

// Do any of the bits s .. s+n-1 of `words` equal 1?
fn rb_bits_any(words: *u64, s: i64, n: i64) bool {
    var i = s;
    let e = s + n;
    while i < e {
        let b = i & 63;
        var len = 64 - b;
        if len > e - i { len = e - i; }
        var m: u64 = 0xffffffffffffffff;
        if len < 64 { m = ((1 as u64) << len) - 1; }
        if (words[i >> 6] >> b) & m != 0 { return true; }
        i += len;
    }
    return false;
}

fn rb_bits_set(words: *u64, s: i64, n: i64, v: bool) {
    var i = s;
    let e = s + n;
    while i < e {
        let b = i & 63;
        var len = 64 - b;
        if len > e - i { len = e - i; }
        var m: u64 = 0xffffffffffffffff;
        if len < 64 { m = ((1 as u64) << len) - 1; }
        if v { words[i >> 6] |= m << b; } else { words[i >> 6] &= ~(m << b); }
        i += len;
    }
}

// ---------------------------------------------------------------- heap: lists

fn rb_list_push(l: *RbList, r: *RbRun, where: i64) {
    r.prev = null;
    r.next = l.head;
    if l.head != null { l.head.prev = r; } else { l.tail = r; }
    l.head = r;
    l.n += 1;
    r.where = where;
}

fn rb_list_remove(l: *RbList, r: *RbRun) {
    if r.prev != null { r.prev.next = r.next; } else { l.head = r.next; }
    if r.next != null { r.next.prev = r.prev; } else { l.tail = r.prev; }
    r.next = null;
    r.prev = null;
    l.n -= 1;
    r.where = RB_L_NONE;
}

fn rb_hlist_push(l: *RbHList, h: *RbHuge) {
    h.prev = null;
    h.next = l.head;
    if l.head != null { l.head.prev = h; } else { l.tail = h; }
    l.head = h;
    l.n += 1;
}

fn rb_hlist_remove(l: *RbHList, h: *RbHuge) {
    if h.prev != null { h.prev.next = h.next; } else { l.head = h.next; }
    if h.next != null { h.next.prev = h.prev; } else { l.tail = h.prev; }
    h.next = null;
    h.prev = null;
    l.n -= 1;
}

// Fixed-size records, carved from 64 KiB metadata mappings and reused through
// a free list. Pools never shrink: they stay at the program's peak.
fn rb_pool_take(pool: *RbPool) *u8 {
    let r = pool.free;
    if r != null {
        pool.free = *(r as **u8);
        mem_fill(r, 0, pool.size);
        return r;
    }
    if pool.end - pool.cur < pool.size {
        let n = rb_round_page(65536);
        pool.cur = rb_map_meta(n);
        pool.end = pool.cur + n;
    }
    let q = pool.cur;
    pool.cur += pool.size;
    return q;
}

fn rb_pool_give(pool: *RbPool, r: *u8) {
    *(r as **u8) = pool.free;
    pool.free = r;
}

// ---------------------------------------------------------------- heap: error reports
//
// Messages are built in the runtime's fixed message buffer (no allocation) and
// written in one system call, like the bounds-check failures. By default the
// program then exits with status 1; in continue mode it goes on, and the
// damaged block is condemned. Messages name size classes and offsets, never
// addresses, so they are the same on every run. To stop in a debugger at the
// moment of the error, break on rb_err_end.

fn rb_err_begin() {
    rt_msg_len = 0;
    if rb.cont { rt_msg_str("heap error: "); } else { rt_msg_str("panic: heap: "); }
}

fn rb_err_end(by: *u8) {
    if by != null {
        rt_msg_str(", found by ");
        rt_msg_str(by);
    }
    rt_msg[rt_msg_len] = '\n';
    flush();
    sys_write(STDERR, &rt_msg, rt_msg_len + 1);
    rb.errors += 1;
    if !rb.cont {
        sys_exit(1);
        loop { }
    }
}

// " a block in the 48-byte class", " a 20-page block", " a huge block of 3000000 bytes"
fn rb_err_block(kind: i64, slot: i64) {
    if kind == RB_RUN_SLAB {
        rt_msg_str(" a block in the ");
        rt_msg_int(slot);
        rt_msg_str("-byte class");
    } else if kind == RB_RUN_LARGE {
        rt_msg_str(" a ");
        rt_msg_int(slot >> RB_PAGE_SHIFT);
        rt_msg_str("-page block");
    } else {
        rt_msg_str(" a huge block of ");
        rt_msg_int(slot);
        rt_msg_str(" bytes");
    }
}

fn rb_err_not_ours(op: *u8) {
    rb_err_begin();
    rt_msg_str(op);
    rt_msg_str(" of a pointer the heap did not allocate");
    rb_err_end(null);
}

// p is inside a chunk, in pages that hold no block: freed and released, or never used
fn rb_err_released(op: *u8) {
    rb_err_begin();
    rt_msg_str(op);
    rt_msg_str(" of a pointer into free heap memory (freed earlier, or never allocated)");
    rb_err_end(null);
}

fn rb_err_double(op: *u8, kind: i64, slot: i64) {
    rb_err_begin();
    rt_msg_str("double free:");
    if !str_eq(op, "free") {
        rt_msg_str(" ");
        rt_msg_str(op);
        rt_msg_str(" of");
    }
    rb_err_block(kind, slot);
    rt_msg_str(" that was already freed");
    rb_err_end(null);
}

fn rb_err_interior(op: *u8, off: i64, kind: i64, slot: i64) {
    rb_err_begin();
    rt_msg_str(op);
    rt_msg_str(" of a pointer ");
    rt_msg_int(off);
    rt_msg_str(" bytes inside");
    rb_err_block(kind, slot);
    rb_err_end(null);
}

fn rb_err_unallocated(op: *u8, kind: i64, slot: i64) {
    rb_err_begin();
    rt_msg_str(op);
    rt_msg_str(" of");
    rb_err_block(kind, slot);
    rt_msg_str(" that is not allocated");
    rb_err_end(null);
}

// size < 0: the trailer itself was overwritten, so the requested size is unknown
fn rb_err_overflow(size: i64, kind: i64, slot: i64, by: *u8) {
    rb_err_begin();
    rt_msg_str("heap corruption: the canary after");
    if size >= 0 {
        rt_msg_str(" a ");
        rt_msg_int(size);
        rt_msg_str("-byte block in");
        if kind == RB_RUN_SLAB {
            rt_msg_str(" the ");
            rt_msg_int(slot);
            rt_msg_str("-byte class");
        } else if kind == RB_RUN_LARGE {
            rt_msg_str(" a ");
            rt_msg_int(slot >> RB_PAGE_SHIFT);
            rt_msg_str("-page run");
        } else {
            rt_msg_str(" a huge mapping");
        }
    } else {
        rb_err_block(kind, slot);
    }
    rt_msg_str(" was overwritten (buffer overflow)");
    rb_err_end(by);
}

fn rb_err_uaf(kind: i64, slot: i64, at: i64, by: *u8) {
    rb_err_begin();
    rt_msg_str("heap corruption: freed");
    rb_err_block(kind, slot);
    rt_msg_str(" was written at byte ");
    rt_msg_int(at);
    rt_msg_str(" (use after free)");
    rb_err_end(by);
}

fn rb_err_list(slot: i64, by: *u8) {
    rb_err_begin();
    rt_msg_str("heap corruption: the free list of the ");
    rt_msg_int(slot);
    rt_msg_str("-byte class points at something that is not a free slot (overwritten free-list pointer)");
    rb_err_end(by);
}

fn rb_err_internal(what: *u8) {
    rb_err_begin();
    rt_msg_str("heap corruption: ");
    rt_msg_str(what);
    rb_err_end("heap_check");
}

// ---------------------------------------------------------------- heap: start-up and modes

// Choose the mode before the first allocation (later calls change nothing and
// return false). Flags: HEAP_FAST, HEAP_STRICT, HEAP_PARANOID, HEAP_CONTINUE.
// A call here wins over the MG_HEAP environment variable.
fn heap_set_mode(mode: i64) bool {
    if rb != null { return false; }
    rb_mode_req = (rb_mode_req & ~0x1ff) | (mode & 0xff) | RB_MODE_SET;
    return true;
}

// A test hook: make the heap treat the kernel's pages as `size` bytes, to try
// on a machine with 4 KiB pages what a kernel with 16 KiB or 64 KiB pages
// requires (docs/heap.md, "Page sizes"). `size` must be a power of two, at
// least the kernel's page size and at most 4 MiB. Before the first allocation
// only; returns false if it is too late or `size` is not allowed. A call here
// wins over the MG_HEAP_PAGE environment variable.
fn heap_set_page(size: i64) bool {
    if rb != null || !rb_page_ok(size, rb_kernel_page()) { return false; }
    rb_mode_req = (rb_mode_req & 0x1ff) | (size << RB_PAGE_REQ);
    return true;
}

// MG_HEAP_PAGE=N: the same as heap_set_page(N); N in bytes, or with k for KiB
// (16k, 64k). Returns 0 if the variable is not set or N is not allowed (with a
// warning).
fn rb_env_page(kpage: i64) i64 {
    let sp = rt_entry_sp;
    if sp == null { return 0; }
    let env = (sp + sp[0] + 2) as **u8;
    var i = 0;
    while env[i] != null {
        let e = env[i];
        i += 1;
        if !mem_eq(e, "MG_HEAP_PAGE=", 13) { continue; }
        var v = 0;
        var k = 13;
        while e[k] >= '0' && e[k] <= '9' && v <= RB_CHUNK {
            v = v * 10 + (e[k] - '0') as i64;
            k += 1;
        }
        if e[k] == 'k' || e[k] == 'K' {
            v *= 1024;
            k += 1;
        }
        if e[k] == 0 && rb_page_ok(v, kpage) { return v; }
        rt_msg_len = 0;
        rt_msg_str("heap: MG_HEAP_PAGE=");
        rt_msg_str(e + 13);
        rt_msg_str(" ignored (it must be a power of two from the kernel's page size, ");
        rt_msg_int(kpage);
        rt_msg_str(", to 4194304; 16k and 64k work too)\n");
        flush();
        sys_write(STDERR, &rt_msg, rt_msg_len);
        return 0;
    }
    return 0;
}

// MG_HEAP=word,word,...: fast, strict, paranoid, continue
fn rb_read_env() {
    let sp = rt_entry_sp;
    if sp == null { return; }
    let env = (sp + sp[0] + 2) as **u8;
    var i = 0;
    while env[i] != null {
        let e = env[i];
        i += 1;
        if !(e[0] == 'M' && e[1] == 'G' && e[2] == '_' && e[3] == 'H' && e[4] == 'E' && e[5] == 'A' && e[6] == 'P' && e[7] == '=') {
            continue;
        }
        var s = e + 8;
        loop {
            var n = 0;
            while s[n] != 0 && s[n] != ',' { n += 1; }
            if n == 4 && mem_eq(s, "fast", 4) { rb.mode = HEAP_FAST; }
            else if n == 6 && mem_eq(s, "strict", 6) { rb.mode |= HEAP_STRICT; }
            else if n == 8 && mem_eq(s, "paranoid", 8) { rb.mode |= HEAP_PARANOID; }
            else if n == 8 && mem_eq(s, "continue", 8) { rb.mode |= HEAP_CONTINUE; }
            else if n > 0 {
                eprint("heap: unknown MG_HEAP option `");
                sys_write(STDERR, s, n);
                eprint("` (the options are fast, strict, paranoid, continue)\n");
            }
            if s[n] == 0 { break; }
            s = s + n + 1;
        }
    }
}

fn rb_init() {
    // the kernel's page size, or a bigger one to simulate
    let kpage = rb_kernel_page();
    var page = rb_mode_req >> RB_PAGE_REQ;
    if page == 0 { page = rb_env_page(kpage); }
    if page < kpage { page = kpage; }
    // the allocator's own state, in a mapping of its own (never unmapped)
    let len = (sizeof(Ribbon) + page - 1) & ~(page - 1);
    let st = rb_sys_mmap(null, len, 3, false);
    if st == null { panic("out of memory"); }
    rb = st as *Ribbon;
    rb.os_page = page;
    rb.os_pages = page >> RB_PAGE_SHIFT;
    rb.kpage = kpage;
    rb_note_mapped(len);
    rb.meta = len;

    if rb_mode_req & RB_MODE_SET != 0 { rb.mode = rb_mode_req & 0xff; } else { rb_read_env(); }
    rb.strict = rb.mode & HEAP_STRICT != 0;
    rb.paranoid = rb.mode & 2 != 0;
    rb.cont = rb.mode & HEAP_CONTINUE != 0;
    rb.checks = rb.strict || rb.paranoid;

    // the per-process secret: keys the canaries, the free-list encoding and the
    // slot permutations; poison and fill bytes are drawn from it too
    var seed: [4]u64 = undefined;
    if !rb_entropy(&seed[0] as *u8, 32) {
        // no randomness from the kernel: fall back on what address-space layout
        // randomization gives (stack, state and mmap addresses) and the process
        // id. Much weaker: heap_stats().kernel_secret is false and heap_dump says so.
        rb.weak_secret = true;
        var pid: i64;
        if OS_MACOS { pid = syscall(0x2000014); } else if ARCH_AARCH64 { pid = syscall(172); } else { pid = syscall(39); }
        seed[0] = (&seed[0] as u64) ^ ((rb as u64) << 7);
        seed[1] = (rt_entry_sp as u64) ^ (pid as u64);
        seed[2] = (&rb_mode_req as u64) * 0x9e3779b97f4a7c15;
        seed[3] = 0x52696262_6f6e2121;
    }
    rb.secret = rb_mix64(seed[0] ^ rb_mix64(seed[1] ^ rb_mix64(seed[2] ^ rb_mix64(seed[3]))));
    rb.rng = rb_mix64(rb.secret ^ 0x5851f42d4c957f2d) | 1;
    rb.pbyte = (0x81 + (rb.secret >> 8) % 0x7d) as u8;      // 0x81..0xfd
    rb.fbyte = (0x11 + (rb.secret >> 16) % 0x6d) as u8;     // 0x11..0x7d: never 0, never the poison
    rb.pword = (rb.pbyte as u64) * 0x0101010101010101;
    rb.fword = (rb.fbyte as u64) * 0x0101010101010101;

    if rb.strict {
        rb.qcap = RB_QMAX;
        rb.qmaxb = RB_QSTRICT_BYTES;
    } else {
        rb.qcap = RB_QFAST;
        rb.qmaxb = RB_QFAST_BYTES;
    }
    rb.keep_chunks = RB_KEEP_CHUNKS;
    rb.run_pool.size = sizeof(RbRun);
    rb.huge_pool.size = sizeof(RbHuge);

    for x in 1..512 {
        var k = 0;
        while (2 << k) <= x { k += 1; }
        rb.k_of[x] = (11 + k) as u8;
    }

    // size classes: 16-byte steps up to 2 KiB, then 16 classes per power of two
    for i in 0..RB_NCLASS {
        let c = &rb.cls[i];
        var size = 16 * (i + 1);
        if i >= RB_FINE {
            let j = i - RB_FINE;
            let k = 11 + j / 16;
            size = (1 << k) + (j % 16 + 1) * (1 << (k - 4));
        }
        c.size = size;
        if i >= RB_NSLAB {
            // a page-run class: the block is the class size rounded up to pages
            c.pages = (size + RB_PAGE - 1) >> RB_PAGE_SHIFT;
            c.nslots = 1;
            continue;
        }
        // slab size: at least 4 pages and 8 slots (4 above 4 KiB); among up to
        // half as many pages again, the one that wastes the smallest fraction
        // at its end (p pages waste (p * 4096) % size)
        var minslots = 8;
        if size > 4096 { minslots = 4; }
        var pmin = (minslots * size + RB_PAGE - 1) / RB_PAGE;
        if pmin < 4 { pmin = 4; }
        var best = pmin;
        for p in pmin..=pmin + pmin / 2 {
            if (p * RB_PAGE) % size * best < (best * RB_PAGE) % size * p { best = p; }
        }
        if RB_USE_TINY && size <= RB_TINY_MAX { best = 4; }   // the bitmap scan covers exactly 32 state words
        c.pages = best;
        c.nslots = best * RB_PAGE / size;
        c.fc_max = rb_min(RB_FC_CAP, RB_FC_CLASS_BYTES / size);
    }
}

// The class of a block of `need` bytes (data and canary, 8 to 1 MiB): 16-byte
// steps to 2048, then for need in (2^k, 2^(k+1)] one of 16 steps of 2^(k-4).
// Constant time: a shift, or one table lookup for k.
fn rb_class_of(need: i64) i64 {
    if need <= 2048 { return ((need + 15) >> 4) - 1; }
    let m = need - 1;
    let k = rb.k_of[m >> 11] as i64;
    return RB_FINE + ((k - 11) << 4) + ((m - (1 << k)) >> (k - 4));
}

// Strict and paranoid modes: a full heap_check before every operation
// (paranoid), or every so often (strict): when the operations since the last
// one outnumber the live blocks plus the quarantine's bytes / 64 (plus 1024).
// A heap_check costs about that many block operations (it checks every slot
// and every byte of poison in the quarantine), so this keeps its cost
// constant per operation on average.
fn rb_op_check() {
    if rb.paranoid {
        heap_check();
        return;
    }
    rb.ops += 1;
    if rb.ops > rb.live + (rb.qbytes >> 6) + RB_CHECK_SLACK {
        rb.ops = 0;
        heap_check();
    }
}

// ---------------------------------------------------------------- heap: the address map
//
// Every 4 MiB of address space has an entry: null, a chunk descriptor or a huge
// block record. Two levels (2048 x 16384) cover the 47-bit user address space;
// second-level tables are mapped on first use. Looking up an address never
// touches the address itself, so free(&local) is reported, not a crash.

fn rb_lookup(p: *u8) *i64 {
    let g = (p as u64) >> RB_CHUNK_SHIFT;
    if g >= (1 << 25) { return null; }
    let t = rb.radix[(g >> 14) as i64];
    if t == null { return null; }
    return t[(g & 16383) as i64] as *i64;
}

fn rb_radix_set(base: *u8, len: i64, v: *i64) {
    var g = (base as u64) >> RB_CHUNK_SHIFT;
    let e = g + ((len as u64) >> RB_CHUNK_SHIFT);
    while g < e {
        let l1 = (g >> 14) as i64;
        if rb.radix[l1] == null {
            if v == null { g += 1; continue; }
            rb.radix[l1] = rb_map_meta(16384 * 8) as **i64;
        }
        rb.radix[l1][(g & 16383) as i64] = v;
        g += 1;
    }
}

// ---------------------------------------------------------------- heap: the state map
//
// Two bits per 16-byte granule of a chunk, out of line, in the chunk's
// descriptor. Only the first granule of a block ever has a state other than
// NONE, so "the state is LIVE" proves both that p is allocated and that it is
// the start of its block.

fn rb_state(ch: *RbChunk, p: *u8) u64 {
    let g = (p - ch.base) >> RB_GRAN_SHIFT;
    return (ch.state[g >> 5] >> ((g & 31) * 2)) & 3;
}

fn rb_set_state(ch: *RbChunk, p: *u8, v: u64) {
    let g = (p - ch.base) >> RB_GRAN_SHIFT;
    let w = &ch.state[g >> 5];
    let sh = (g & 31) * 2;
    *w = (*w & ~((3 as u64) << sh)) | (v << sh);
}

fn rb_page_index(r: *RbRun) i64 { return (r.start - r.chunk.base) >> RB_PAGE_SHIFT; }

fn rb_run_of(p: *u8) *RbRun {
    let ch = rb_lookup(p) as *RbChunk;
    return ch.page[(p - ch.base) >> RB_PAGE_SHIFT];
}

// ---------------------------------------------------------------- heap: canaries and poison
//
// Every block is followed by at least 8 bytes of canary, which end at the end
// of its slot. The last 8 bytes of the slot are the trailer: the requested
// size in the low 32 bits and a keyed hash of (address, size) in the high 32
// (huge blocks: the whole word is the hash; their size is in their record).
// The bytes between the data and the trailer are a fill byte; fast mode
// writes and checks the first 8 of them, strict mode all. An overflow of even
// one byte changes a fill byte or the trailer, and the hash makes a changed
// trailer detectable rather than a source of wrong sizes.

fn rb_mac(p: *u8, size: i64) u64 {
    var h = ((p as u64) ^ rb.secret) * 0x9e3779b97f4a7c15;
    h ^= (size as u64) + (h >> 29);
    h *= 0xbf58476d1ce4e5b9;
    return h ^ (h >> 32);
}

fn rb_canary_set(p: *u8, size: i64, end: *u8, huge: bool) {
    let q = p + size;
    *(q as *u64) = rb.fword;        // may run into the trailer, which is written next
    if rb.strict { mem_fill(q, rb.fbyte, (end - 8) - q); }
    if huge { *((end - 8) as *u64) = rb_mac(p, size); }
    else { *((end - 8) as *u64) = (size as u64) | (rb_mac(p, size) & 0xffffffff00000000); }
}

// The requested size recorded in the trailer, or -1 if the trailer is damaged.
fn rb_canary_size(p: *u8, end: *u8) i64 {
    let t = *((end - 8) as *u64);
    let size = (t & 0xffffffff) as i64;
    if size > (end - p) - 8 { return -1; }
    if t >> 32 != rb_mac(p, size) >> 32 { return -1; }
    return size;
}

// Are the fill bytes between the data and the trailer intact? The first 8 are
// always checked, the rest in strict mode (the only mode that writes them).
fn rb_canary_fill_ok(p: *u8, size: i64, end: *u8) bool {
    let q = p + size;
    let gap = (end - 8) - q;
    if gap <= 0 { return true; }
    var w = *(q as *u64) ^ rb.fword;
    if gap < 8 { w &= ((1 as u64) << (gap * 8)) - 1; }
    if w != 0 { return false; }
    if rb.strict {
        for i in 8..gap {
            if q[i] != rb.fbyte { return false; }
        }
    }
    return true;
}

// Write the poison: word stores for the short fast-mode window, rep stosb above it.
fn rb_poison_fill(p: *u8, n: i64) {
    if n > RB_POISON_FAST {
        mem_fill(p, rb.pbyte, n);
        return;
    }
    let w = p as *u64;
    var i = 0;
    while i * 8 < n {
        w[i] = rb.pword;
        i += 1;
    }
}

// How much of a freed slot is poisoned: 64 bytes in fast mode, all of it in strict mode.
fn rb_poison_len(slot: i64) i64 {
    if rb.strict { return slot; }
    return rb_min(slot, RB_POISON_FAST);
}

// The offset of the first byte in [from, to) that is not poison, or -1.
fn rb_poison_bad(p: *u8, from: i64, to: i64) i64 {
    var i = from;
    while i + 8 <= to {
        if *((p + i) as *u64) != rb.pword {
            for j in 0..8 {
                if p[i + j] != rb.pbyte { return i + j; }
            }
        }
        i += 8;
    }
    while i < to {
        if p[i] != rb.pbyte { return i; }
        i += 1;
    }
    return -1;
}

// The free-list next pointer, encoded with the secret and the slot's own
// address (like glibc's safe-linking, but keyed): a pointer written over it by
// a use after free or an overflow decodes to garbage, which the checks reject.
fn rb_encode(at: *u8, next: *u8) u64 {
    return (next as u64) ^ rb.secret ^ ((at as u64) * 0x9e3779b97f4a7c15);
}

fn rb_decode(at: *u8) *u8 {
    return ((*(at as *u64)) ^ rb.secret ^ ((at as u64) * 0x9e3779b97f4a7c15)) as *u8;
}

// ---------------------------------------------------------------- heap: chunks and page runs

fn rb_chunk_new() {
    let base = rb_map_aligned(RB_CHUNK, 3);
    if base == null { panic("out of memory"); }
    rb_note_mapped(RB_CHUNK);
    let meta_len = rb_round_page(sizeof(RbChunk));
    let ch = rb_map_meta(meta_len) as *RbChunk;
    ch.kind = RB_META_CHUNK;
    ch.base = base;
    ch.next = rb.chunks;
    if rb.chunks != null { rb.chunks.prev = ch; }
    rb.chunks = ch;
    rb.nchunks += 1;
    rb_radix_set(base, RB_CHUNK, ch as *i64);
    // the whole chunk is one free run; its pages have never been touched
    let r = rb_pool_take(&rb.run_pool) as *RbRun;
    r.chunk = ch;
    r.start = base;
    r.npages = RB_CHUNK_PAGES;
    r.kind = RB_RUN_FREE;
    ch.page[0] = r;
    ch.page[RB_CHUNK_PAGES - 1] = r;
    ch.empty = true;
    rb.empty_chunks += 1;
    rb_bin_insert(r);
}

fn rb_chunk_release(ch: *RbChunk) {
    let r = ch.page[0];
    rb_bin_remove(r);
    rb_pool_give(&rb.run_pool, r as *u8);
    rb_radix_set(ch.base, RB_CHUNK, null);
    if ch.prev != null { ch.prev.next = ch.next; } else { rb.chunks = ch.next; }
    if ch.next != null { ch.next.prev = ch.prev; }
    rb.nchunks -= 1;
    rb.empty_chunks -= 1;
    rb_unmap(ch.base, RB_CHUNK);
    let meta_len = rb_round_page(sizeof(RbChunk));
    rb.meta -= meta_len;
    rb_unmap(ch as *u8, meta_len);
}

// A free, coalesced run goes into the run bins if any of its pages may hold
// memory that can be handed back, otherwise into the decommitted bins. Bins
// are exact page counts (1 to 1024) with a bitmap of the non-empty ones, so
// best fit is a few word scans.
//
// Only the kernel pages that lie wholly in the run can be handed back (its
// interior, rb_kp_up to rb_kp_down): with kernel pages bigger than 4 KiB, the
// first and last pages of a run may share a kernel page with a neighbour in
// use (free neighbours are always merged with it), and stay as they are until
// that neighbour is freed too. With 4 KiB kernel pages the interior is the
// whole run.
fn rb_bin_insert(r: *RbRun) {
    let n = r.npages;
    let s = rb_page_index(r);
    let a = rb_kp_up(s);
    let e = rb_kp_down(s + n);
    if a < e && rb_bits_any(&r.chunk.dirty[0], a, e - a) {
        rb_list_push(&rb.dirty_bins[n], r, RB_L_DIRTY);
        rb.dirty_mask[n >> 6] |= (1 as u64) << (n & 63);
        rb.dirty_pages += n;
    } else {
        rb_list_push(&rb.clean_bins[n], r, RB_L_CLEAN);
        rb.clean_mask[n >> 6] |= (1 as u64) << (n & 63);
        rb.clean_pages += n;
    }
}

fn rb_bin_remove(r: *RbRun) {
    let n = r.npages;
    if r.where == RB_L_DIRTY {
        rb_list_remove(&rb.dirty_bins[n], r);
        if rb.dirty_bins[n].n == 0 { rb.dirty_mask[n >> 6] &= ~((1 as u64) << (n & 63)); }
        rb.dirty_pages -= n;
        if rb.dirty_pages < rb.dirty_low { rb.dirty_low = rb.dirty_pages; }
    } else {
        rb_list_remove(&rb.clean_bins[n], r);
        if rb.clean_bins[n].n == 0 { rb.clean_mask[n >> 6] &= ~((1 as u64) << (n & 63)); }
        rb.clean_pages -= n;
    }
}

// The smallest non-empty bin of at least n pages, or 0.
fn rb_bin_find(mask: *u64, n: i64) i64 {
    var w = n >> 6;
    var bits = mask[w] & ((0xffffffffffffffff as u64) << (n & 63));
    while bits == 0 {
        w += 1;
        if w > 16 { return 0; }
        bits = mask[w];
    }
    return w * 64 + rb_ctz(bits);
}

// The pages of `run` stop being in use: coalesce with free neighbours and put
// the result in a bin. A chunk that becomes completely free is unmapped,
// unless it is the one kept (RB_KEEP_CHUNKS). Free pages with memory behind
// them are decommitted by the decay epochs (rb_decay), or at once when there
// are far too many.
fn rb_free_run(run: *RbRun) {
    var r = run;
    let ch = r.chunk;
    var s = rb_page_index(r);
    var n = r.npages;
    for i in s..s + n { ch.page[i] = null; }
    r.kind = RB_RUN_FREE;
    if s > 0 {
        let l = ch.page[s - 1];
        if l != null && l.kind == RB_RUN_FREE {
            rb_bin_remove(l);
            ch.page[s - 1] = null;
            l.npages += n;
            rb_pool_give(&rb.run_pool, r as *u8);
            r = l;
            s = rb_page_index(r);
            n = r.npages;
        }
    }
    if s + n < RB_CHUNK_PAGES {
        let rr = ch.page[s + n];
        if rr != null && rr.kind == RB_RUN_FREE {
            rb_bin_remove(rr);
            ch.page[s + n] = null;
            r.npages += rr.npages;
            n = r.npages;
            rb_pool_give(&rb.run_pool, rr as *u8);
        }
    }
    ch.page[s] = r;
    ch.page[s + n - 1] = r;
    rb_bin_insert(r);
    if n == RB_CHUNK_PAGES {
        ch.empty = true;
        rb.empty_chunks += 1;
        if rb.empty_chunks > rb.keep_chunks {
            rb_chunk_release(ch);
            return;
        }
    }
    let cap = RB_DIRTY_CAP + (rb.allocated >> (RB_PAGE_SHIFT + 2));
    if RB_USE_DECOMMIT && rb.dirty_pages > cap { rb_purge(cap / 2); }
}

// Hysteresis for handing pages back, measured in calls of free rather than in
// time (there is no clock to spare): at the end of each epoch, the pages that
// stayed free and dirty through all of it (the epoch's low-water mark, less
// the 1 MiB always kept) were not needed, so that many are decommitted,
// largest runs first. A program that frees and reallocates the same memory in
// bursts keeps it; memory it stops using goes back within one or two epochs.
fn rb_decay() {
    let excess = rb.dirty_low - RB_DIRTY_KEEP;
    if RB_USE_DECOMMIT && excess > 0 { rb_purge(rb.dirty_pages - excess); }
    rb.dirty_low = rb.dirty_pages;
}

// Decommit free runs, largest first, until at most `keep` dirty free pages
// remain. Each run's interior (the kernel pages wholly inside it, which
// rb_bin_insert made sure has dirty pages) is handed back, and only those
// pages become known to be zero; the run then goes to the decommitted bins.
fn rb_purge(keep: i64) {
    var b = RB_CHUNK_PAGES;
    while rb.dirty_pages > keep && b > 0 {
        let r = rb.dirty_bins[b].head;
        if r == null {
            b -= 1;
            continue;
        }
        rb_bin_remove(r);
        let s = rb_page_index(r);
        let a = rb_kp_up(s);
        let e = rb_kp_down(s + r.npages);
        if rb_decommit(r.start + (a - s) * RB_PAGE, (e - a) * RB_PAGE) {
            rb_bits_set(&r.chunk.dirty[0], a, e - a, false);
            rb_bin_insert(r);
        } else {
            rb_bin_insert(r);
            return;
        }
    }
}

// Sort the oldest unsorted run into the bins.
fn rb_unsorted_sort_one() {
    let u = rb.unsorted.tail;
    rb_list_remove(&rb.unsorted, u);
    rb.unsorted_pages -= u.npages;
    rb_free_run(u);
}

// Find np free pages: an exact fit in the unsorted bin (sorting the others into
// the bins on the way, as glibc does), else the best fit in the run bins, else
// in the decommitted bins, else a new chunk. The run is marked in use, but its
// pages are not marked dirty yet: rb_run_commit does that.
fn rb_run_alloc(np: i64) *RbRun {
    var r: *RbRun = null;
    rb.run_recycled = false;
    while RB_USE_UNSORTED && rb.unsorted.n > 0 && r == null {
        let u = rb.unsorted.tail;
        if u.npages == np {
            rb_list_remove(&rb.unsorted, u);
            rb.unsorted_pages -= np;
            r = u;
            rb.run_recycled = true;
            rb.h_unsorted += 1;
        } else {
            rb_unsorted_sort_one();
        }
    }
    if r == null {
        var b = rb_bin_find(&rb.dirty_mask[0], np);
        if b > 0 {
            rb.h_runs += 1;
            r = rb.dirty_bins[b].head;
        } else {
            b = rb_bin_find(&rb.clean_mask[0], np);
            if b == 0 {
                rb_chunk_new();
                b = RB_CHUNK_PAGES;
            } else {
                rb.h_clean += 1;
            }
            r = rb.clean_bins[b].head;
        }
        rb_bin_remove(r);
        let ch = r.chunk;
        if r.npages == RB_CHUNK_PAGES {
            ch.empty = false;
            rb.empty_chunks -= 1;
        }
        if r.npages > np {
            // split: the rest stays free (its left neighbour is now in use and its
            // right neighbour was not free, so there is nothing to coalesce)
            let rest = rb_pool_take(&rb.run_pool) as *RbRun;
            rest.chunk = ch;
            rest.start = r.start + np * RB_PAGE;
            rest.npages = r.npages - np;
            rest.kind = RB_RUN_FREE;
            let s = rb_page_index(rest);
            ch.page[s] = rest;
            ch.page[s + rest.npages - 1] = rest;
            r.npages = np;
            rb_bin_insert(rest);
        }
    }
    let ch = r.chunk;
    let s = rb_page_index(r);
    for i in s..s + np { ch.page[i] = r; }
    r.zero = !rb_bits_any(&ch.dirty[0], s, np);
    r.kind = RB_RUN_LARGE;
    r.where = RB_L_NONE;
    return r;
}

// The run's pages are about to be written: mark them dirty. With `zero`, clear
// the ones that may hold old bytes first (the others are known to be zero:
// the zeroed bin at page granularity).
fn rb_run_commit(r: *RbRun, zero: bool, size: i64) {
    let ch = r.chunk;
    let s = rb_page_index(r);
    if zero {
        var skipped = 0;
        for i in 0..r.npages {
            if (ch.dirty[(s + i) >> 6] >> ((s + i) & 63)) & 1 != 0 || !RB_USE_ZEROED {
                mem_fill(r.start + i * RB_PAGE, 0, RB_PAGE);
            } else {
                skipped += RB_PAGE;
            }
        }
        if skipped > 0 {
            rb.zeroed_bytes += rb_min(skipped, size);
            rb.h_zeroed += 1;
        }
    }
    rb_bits_set(&ch.dirty[0], s, r.npages, true);
}

// ---------------------------------------------------------------- heap: slabs

// A keyed permutation of the numbers below 2^bits (multiplication by an odd
// number, xor with a constant and xor-shifts are each invertible). Never-used
// slots are handed out in the order it gives (cycle-walking past numbers >=
// nslots), so consecutive allocations land at unpredictable, non-adjacent
// addresses without touching the slab's memory to shuffle it.
fn rb_perm(x: u64, key: u64, bits: i64) u64 {
    let mask = ((1 as u64) << bits) - 1;
    let sh = (bits + 1) / 2;
    var v = (x * (key | 1)) & mask;
    v ^= (key >> 24) & mask;
    v ^= v >> sh;
    v = (v * ((key >> 32) | 1)) & mask;
    v ^= v >> sh;
    return v;
}

fn rb_slab_new(ci: i64) *RbRun {
    let c = &rb.cls[ci];
    let r = rb_run_alloc(c.pages);
    rb_run_commit(r, false, 0);
    r.kind = RB_RUN_SLAB;
    r.cls = ci;
    r.slot = c.size;
    r.nslots = c.nslots;
    r.avail = c.nslots;
    r.nlist = 0;
    r.free = null;
    r.fresh = 0;
    r.lost = 0;
    let ch = r.chunk;
    let w0 = (r.start - ch.base) >> 9;
    let nw = r.npages * 8;
    r.tiny = RB_USE_TINY && c.size <= RB_TINY_MAX;
    if r.tiny {
        // every slot is free and poisoned from the start: the bitmap needs no
        // "never used" state, and the poison check needs no exception
        var pat: u64 = 0x5555555555555555;
        if c.size == 32 { pat = 0x1111111111111111; }
        for i in 0..nw { ch.state[w0 + i] = pat; }
        mem_fill(r.start, rb.pbyte, r.npages * RB_PAGE);
        r.zero = false;
    } else {
        for i in 0..nw { ch.state[w0 + i] = 0; }
        r.pkey = rb_rand();
        r.pbits = 1;
        while (1 << r.pbits) < r.nslots { r.pbits += 1; }
    }
    c.slabs += 1;
    rb.slabs += 1;
    rb.slabs_created += 1;
    return r;
}

fn rb_slab_destroy(r: *RbRun) {
    let c = &rb.cls[r.cls];
    c.slabs -= 1;
    rb.slabs -= 1;
    rb_free_run(r);
}

// r has just become completely free: keep it in the empty-slab bin, or give
// its pages back to the page layer.
fn rb_slab_emptied(r: *RbRun) {
    let c = &rb.cls[r.cls];
    if r.where == RB_L_PARTIAL { rb_list_remove(&c.partial, r); }
    else if r.where == RB_L_FULL { rb_list_remove(&c.full, r); }
    let bytes = r.npages * RB_PAGE;
    if RB_USE_EMPTY && c.empty.n < RB_EMPTY_PER_CLASS && rb.empty_bytes + bytes <= RB_EMPTY_BYTES {
        rb_list_push(&c.empty, r, RB_L_EMPTY);
        rb.empty_slabs += 1;
        rb.empty_bytes += bytes;
    } else {
        rb_slab_destroy(r);
    }
}

// A slot goes back to its slab (its state is already FREE).
fn rb_slab_put(r: *RbRun, p: *u8) {
    if !r.tiny {
        *(p as *u64) = rb_encode(p, r.free);
        r.free = p;
        r.nlist += 1;
    }
    r.avail += 1;
    if r.where == RB_L_FULL {
        let c = &rb.cls[r.cls];
        rb_list_remove(&c.full, r);
        rb_list_push(&c.partial, r, RB_L_PARTIAL);
    }
    if r.avail == r.nslots && r.where != RB_L_CUR { rb_slab_emptied(r); }
}

// The tiny bin: find a FREE (binary 01) state among the slab's 32 state words,
// starting at a random word, so there is no in-band free list for a small
// overflow to corrupt, and allocation order is randomized on every call.
fn rb_tiny_take(r: *RbRun) *u8 {
    let ch = r.chunk;
    let w0 = (r.start - ch.base) >> 9;
    let k = rb_rand() as i64;
    for t in 0..32 {
        let wi = w0 + ((k + t) & 31);
        let w = ch.state[wi];
        let f = w & ~(w >> 1) & 0x5555555555555555;
        if f != 0 {
            let g = (wi << 5) + (rb_ctz(f) >> 1);
            r.avail -= 1;
            rb.h_tiny += 1;
            return ch.base + (g << RB_GRAN_SHIFT);
        }
    }
    return null;
}

// Take a slot from slab r, or null if it has none. Recycled slots come from the
// free list; never-used ones in permutation order (first, for alloc_zeroed,
// when they are known to be zero). Sets rb.took_fresh.
fn rb_slab_take(r: *RbRun, zero: bool) *u8 {
    rb.took_fresh = false;
    if r.avail == 0 { return null; }
    if r.tiny { return rb_tiny_take(r); }
    let ch = r.chunk;
    let want_fresh = zero && RB_USE_ZEROED && r.zero && r.fresh < r.nslots;
    if r.free != null && !want_fresh {
        let p = r.free;
        let next = rb_decode(p);
        let end = r.start + r.nslots * r.slot;
        if next != null && (next < r.start || next >= end || (next as u64) & 15 != 0 || rb_state(ch, next) != RB_S_FREE) {
            rb_err_list(r.slot, "alloc");
            // continue mode: cut the list off after p; the rest is lost, not reused
            r.lost += r.nlist - 1;
            r.avail -= r.nlist - 1;
            r.nlist = 1;
            r.free = null;
        } else {
            r.free = next;
        }
        r.nlist -= 1;
        r.avail -= 1;
        return p;
    }
    if r.fresh < r.nslots {
        var x = rb_perm(r.fresh as u64, r.pkey, r.pbits);
        while x >= r.nslots as u64 { x = rb_perm(x, r.pkey, r.pbits); }
        r.fresh += 1;
        r.avail -= 1;
        rb.took_fresh = true;
        return r.start + (x as i64) * r.slot;
    }
    return null;
}

// The class's current slab has nothing left: retire it to the full (or
// partial) list and pick the next one: the fullest partial slab among the
// first 16 (fewest free slots, so the emptier ones get a chance to drain and
// be released), else an empty slab from the bin, else a new slab.
fn rb_refill(c: *RbClass, ci: i64) *RbRun {
    let old = c.cur;
    if old != null {
        c.cur = null;
        if old.avail == old.nslots {
            old.where = RB_L_NONE;
            rb_slab_emptied(old);
        } else if old.avail == 0 && RB_USE_FULL {
            rb_list_push(&c.full, old, RB_L_FULL);
            rb.h_full += 1;
        } else {
            rb_list_push(&c.partial, old, RB_L_PARTIAL);
        }
    }
    var r: *RbRun = null;
    var q = c.partial.head;
    var k = 0;
    while q != null {
        if q.avail > 0 && (r == null || q.avail < r.avail) { r = q; }
        if r != null && (!RB_USE_FULLEST || k >= 16) { break; }
        q = q.next;
        k += 1;
    }
    if r != null {
        rb_list_remove(&c.partial, r);
        rb.h_partial += 1;
    } else if c.empty.n > 0 {
        r = c.empty.head;
        rb_list_remove(&c.empty, r);
        rb.empty_slabs -= 1;
        rb.empty_bytes -= r.npages * RB_PAGE;
        rb.h_empty += 1;
    } else {
        r = rb_slab_new(ci);
    }
    r.where = RB_L_CUR;
    c.cur = r;
    return r;
}

// A damaged block is taken out of use for good (continue mode): its memory is
// never handed out again.
fn rb_condemn(p: *u8, bytes: i64) {
    if rb.ncond < RB_NCOND { rb.cond[rb.ncond] = p; }
    rb.ncond += 1;
    rb.cond_bytes += bytes;
    rb.h_cond += 1;
}

// ---------------------------------------------------------------- heap: allocation

fn rb_alloc_small(size: i64, zero: bool) *u8 {
    let ci = rb_class_of(size + RB_CANARY);
    let c = &rb.cls[ci];
    var p: *u8 = null;
    var r: *RbRun = null;
    var fresh = false;
    loop {
        var from = 8;
        // the front cache, unless alloc_zeroed can have a known-zero slot instead
        if RB_USE_FRONT && c.fc_n > 0 && !(zero && RB_USE_ZEROED && c.cur != null && c.cur.zero && c.cur.fresh < c.cur.nslots) {
            c.fc_n -= 1;
            rb.fc_total -= 1;
            rb.fc_bytes -= c.size;
            p = c.fc[c.fc_n];
            r = rb_run_of(p);
            rb.h_front += 1;
            from = 0;
            fresh = false;
        } else {
            r = c.cur;
            p = null;
            if r != null { p = rb_slab_take(r, zero); }
            while p == null {
                r = rb_refill(c, ci);
                p = rb_slab_take(r, zero);
            }
            fresh = rb.took_fresh;
            if r.tiny { from = 0; }
        }
        if fresh { break; }
        // a recycled slot: the poison written when it was freed must be intact
        // (from a free list, its first 8 bytes are the encoded next pointer)
        let bad = rb_poison_bad(p, from, rb_poison_len(c.size));
        if bad < 0 { break; }
        rb_err_uaf(RB_RUN_SLAB, c.size, bad, "alloc");
        rb_set_state(r.chunk, p, RB_S_HELD);
        rb_condemn(p, c.size);
    }
    rb_set_state(r.chunk, p, RB_S_LIVE);
    rb.got_zero = fresh && r.zero;
    if rb.strict && !zero { mem_fill(p, RB_JUNK, size); }
    rb_canary_set(p, size, p + c.size, false);
    c.live += 1;
    rb.live += 1;
    rb.in_use += size;
    rb.allocated += c.size;
    return p;
}

// Pages for a page-run block of `need` bytes: the class size rounded up to pages.
fn rb_run_pages(need: i64) i64 {
    if need <= RB_SMALL_MAX { return (need + RB_PAGE - 1) >> RB_PAGE_SHIFT; }
    return rb.cls[rb_class_of(need)].pages;
}

fn rb_alloc_large(size: i64, zero: bool) *u8 {
    let np = rb_run_pages(size + RB_CANARY);
    var r: *RbRun;
    loop {
        r = rb_run_alloc(np);
        if !rb.run_recycled { break; }
        // an exact fit from the unsorted bin is a recently freed block: check its poison
        let bad = rb_poison_bad(r.start, 0, rb_poison_len(np * RB_PAGE));
        if bad < 0 { break; }
        rb_err_uaf(RB_RUN_LARGE, np * RB_PAGE, bad, "alloc");
        r.kind = RB_RUN_LARGE;
        rb_set_state(r.chunk, r.start, RB_S_HELD);
        rb_condemn(r.start, np * RB_PAGE);
    }
    rb_run_commit(r, zero, size);
    let p = r.start;
    rb_set_state(r.chunk, p, RB_S_LIVE);
    rb.got_zero = zero;
    if rb.strict && !zero { mem_fill(p, RB_JUNK, rb_min(size, RB_JUNK_MAX)); }
    rb_canary_set(p, size, p + np * RB_PAGE, false);
    rb.live += 1;
    rb.large += 1;
    rb.in_use += size;
    rb.allocated += np * RB_PAGE;
    return p;
}

// A huge block gets its own mapping: [guard page][data pages][guard ...],
// with the data starting one page after a 4 MiB boundary, so that the block
// owns its address-map entries. The block is placed at the end of the data
// pages, so a linear overflow of more than the (at most 23) slack bytes runs
// into the trailing guard page and faults at once. These pages are the
// kernel's (rb.os_page): the guards and the data must be whole kernel pages.
//
// Each guarded block costs three kernel mappings (Linux allows 65530 per
// process by default): after RB_GUARD_MAX of them, new huge blocks get a
// single mapping without guards (heap_stats().guarded counts the others).
fn rb_alloc_huge(size: i64, zero: bool) *u8 {
    if size > (1 << 46) { panic("out of memory"); }
    let pg = rb.os_page;
    let total = (size + RB_CANARY + 15) & ~15;
    let data_len = (total + pg - 1) & ~(pg - 1);
    var h: *RbHuge = null;
    var fresh = false;
    if RB_USE_RETAIN {
        // the retained bin: a freed mapping that fits without wasting more than half
        var e = rb.retained.head;
        while e != null {
            if e.data_len >= data_len && e.data_len - data_len <= data_len {
                h = e;
                break;
            }
            e = e.next;
        }
        if h != null {
            rb_hlist_remove(&rb.retained, h);
            rb.retained_bytes -= h.data_len;
            rb.h_retain += 1;
            if rb.strict {
                rb_mprotect(h.data, h.data_len, 3);
            } else {
                let bad = rb_poison_bad(h.user, 0, rb_min(RB_POISON_FAST, h.size + RB_CANARY));
                if bad >= 0 {
                    rb_err_uaf(0, h.size, bad, "alloc");
                    h.state = RB_H_CONDEMNED;
                    rb_condemn(h.user, h.data_len);
                    h = null;
                }
            }
        }
    }
    if h == null {
        h = rb_pool_take(&rb.huge_pool) as *RbHuge;
        h.kind = RB_META_HUGE;
        h.data_len = data_len;
        if rb.guarded < RB_GUARD_MAX {
            // reserve inaccessible address space, then open the data pages in it
            let reg_len = (data_len + 2 * pg + RB_CHUNK - 1) & ~(RB_CHUNK - 1);
            let map_len = reg_len + RB_CHUNK;
            let map = rb_mmap(null, map_len, 0, false);
            if map == null { panic("out of memory"); }
            let base = (((map as u64) + (RB_CHUNK - 1)) & ~((RB_CHUNK - 1) as u64)) as *u8;
            if !rb_mprotect(base + pg, data_len, 3) { panic("out of memory"); }
            h.map = map;
            h.map_len = map_len;
            h.base = base;
            h.reg_len = reg_len;
            h.data = base + pg;
            h.guarded = true;
            rb.guarded += 1;
            rb.reserved += map_len - data_len;
        } else {
            let base = rb_map_aligned((data_len + RB_CHUNK - 1) & ~(RB_CHUNK - 1), 3);
            if base == null { panic("out of memory"); }
            // keep only the data pages
            let reg_len = (data_len + RB_CHUNK - 1) & ~(RB_CHUNK - 1);
            if reg_len > data_len { rb_munmap(base + data_len, reg_len - data_len); }
            h.map = base;
            h.map_len = data_len;
            h.base = base;
            h.reg_len = reg_len;
            h.data = base;
        }
        rb_note_mapped(data_len);
        rb_radix_set(h.base, h.reg_len, h as *i64);
        fresh = true;
    }
    let end = h.data + h.data_len;
    let p = end - total;
    h.user = p;
    h.size = size;
    h.state = RB_H_LIVE;
    rb_hlist_push(&rb.huge_live, h);
    if zero {
        if fresh && RB_USE_ZEROED {
            rb.h_zeroed += 1;
            rb.zeroed_bytes += size;
        } else {
            mem_fill(p, 0, size);
        }
    }
    rb.got_zero = zero;
    if rb.strict && !zero { mem_fill(p, RB_JUNK, rb_min(size, RB_JUNK_MAX)); }
    rb_canary_set(p, size, end, true);
    rb.live += 1;
    rb.huge += 1;
    rb.in_use += size;
    rb.allocated += h.data_len;
    return p;
}

fn rb_alloc(size: i64, zero: bool) *u8 {
    if size < 0 { panic("heap: alloc of a negative size"); }
    if rb == null { rb_init(); }
    if rb.checks { rb_op_check(); }
    rb.allocs += 1;
    if size <= RB_SMALL_MAX - RB_CANARY {
        let p = rb_alloc_small(size, zero);
        if zero {
            if rb.got_zero {
                rb.h_zeroed += 1;
                rb.zeroed_bytes += size;
            } else {
                mem_fill(p, 0, size);
            }
        }
        return p;
    }
    if size <= RB_LARGE_MAX - RB_CANARY { return rb_alloc_large(size, zero); }
    return rb_alloc_huge(size, zero);
}

// Allocate `size` bytes (16-byte aligned). Never returns null: panics when out of memory.
fn alloc(size: i64) *void { return rb_alloc(size, false); }

// Like `alloc`, but the memory is zero-filled.
fn alloc_zeroed(size: i64) *void { return rb_alloc(size, true); }

// ---------------------------------------------------------------- heap: finding and checking a block

// Is p a live block? On success the rb.b_* fields describe it and its canary has
// been verified. Otherwise the error has been reported (op is "free", "realloc"
// ...); rb.b_corrupt says whether the block exists but its canary is damaged.
fn rb_find_block(p: *u8, op: *u8) bool {
    rb.b_corrupt = false;
    let m = rb_lookup(p);
    if m == null {
        rb_err_not_ours(op);
        return false;
    }
    if *m == RB_META_HUGE {
        let h = m as *RbHuge;
        if h.state != RB_H_LIVE || p < h.user {
            if p == h.user { rb_err_double(op, 0, h.size); } else { rb_err_not_ours(op); }
            return false;
        }
        if p != h.user {
            rb_err_interior(op, p - h.user, 0, h.size);
            return false;
        }
        let end = h.data + h.data_len;
        rb.b_kind = 0;
        rb.b_huge = h;
        rb.b_slot = h.data_len;
        rb.b_size = h.size;
        if *((end - 8) as *u64) != rb_mac(p, h.size) || !rb_canary_fill_ok(p, h.size, end) {
            rb.b_corrupt = true;
            rb_err_overflow(h.size, 0, h.size, op);
            return false;
        }
        return true;
    }
    let ch = m as *RbChunk;
    let r = ch.page[(p - ch.base) >> RB_PAGE_SHIFT];
    if r == null || r.kind == RB_RUN_FREE {
        rb_err_released(op);
        return false;
    }
    if r.kind == RB_RUN_UNSORTED {
        // a freed page run waiting in the unsorted bin
        if p == r.start { rb_err_double(op, RB_RUN_LARGE, r.npages * RB_PAGE); } else { rb_err_released(op); }
        return false;
    }
    var slot = r.slot;
    if r.kind == RB_RUN_LARGE {
        slot = r.npages * RB_PAGE;
        if p != r.start {
            rb_err_interior(op, p - r.start, RB_RUN_LARGE, slot);
            return false;
        }
    } else if (p as u64) & 15 != 0 {
        rb_err_interior(op, (p - r.start) % slot, RB_RUN_SLAB, slot);
        return false;
    }
    // Only block starts ever have a state other than NONE, so a live state also
    // proves that p is the start of its slot; the division is for the message.
    let st = rb_state(ch, p);
    if st != RB_S_LIVE {
        let off = p - r.start;
        if r.kind == RB_RUN_SLAB && off >= r.nslots * slot { rb_err_not_ours(op); }
        else if r.kind == RB_RUN_SLAB && off % slot != 0 { rb_err_interior(op, off % slot, RB_RUN_SLAB, slot); }
        else if st == RB_S_FREE || st == RB_S_HELD { rb_err_double(op, r.kind, slot); }
        else { rb_err_unallocated(op, r.kind, slot); }
        return false;
    }
    rb.b_kind = r.kind;
    rb.b_run = r;
    rb.b_chunk = ch;
    rb.b_slot = slot;
    let size = rb_canary_size(p, p + slot);
    rb.b_size = size;
    if size < 0 || !rb_canary_fill_ok(p, size, p + slot) {
        rb.b_corrupt = true;
        rb_err_overflow(size, r.kind, slot, op);
        return false;
    }
    return true;
}

// ---------------------------------------------------------------- heap: freeing

// Continue mode, after rb_find_block found p's canary damaged: the block is
// taken out of use and its memory is never handed out again.
fn rb_condemn_found(p: *u8) {
    rb.live -= 1;
    if rb.b_size >= 0 { rb.in_use -= rb.b_size; }
    rb.allocated -= rb.b_slot;
    if rb.b_kind == 0 {
        rb.b_huge.state = RB_H_CONDEMNED;
        rb_hlist_remove(&rb.huge_live, rb.b_huge);
        rb.huge -= 1;
    } else {
        rb_set_state(rb.b_chunk, p, RB_S_HELD);
        if rb.b_kind == RB_RUN_SLAB { rb.cls[rb.b_run.cls].live -= 1; } else { rb.large -= 1; }
    }
    rb_condemn(p, rb.b_slot);
}

// A block that has left the quarantine goes to its bin: a slot to the front
// cache of its class (or, when that is full, back to its slab); a page run to
// the unsorted bin. Strict mode checks that all of its poison is intact first.
fn rb_recycle(p: *u8) {
    let ch = rb_lookup(p) as *RbChunk;
    let r = ch.page[(p - ch.base) >> RB_PAGE_SHIFT];
    var slot = r.slot;
    if r.kind == RB_RUN_LARGE { slot = r.npages * RB_PAGE; }
    rb.qbytes -= slot;
    rb.h_quar += 1;
    if rb.strict {
        let bad = rb_poison_bad(p, 0, slot);
        if bad >= 0 {
            rb_err_uaf(r.kind, slot, bad, "the quarantine");
            rb_condemn(p, slot);
            return;
        }
    }
    if r.kind == RB_RUN_LARGE {
        rb_set_state(ch, p, RB_S_NONE);
        if RB_USE_UNSORTED {
            r.kind = RB_RUN_UNSORTED;
            rb_list_push(&rb.unsorted, r, RB_L_UNSORTED);
            rb.unsorted_pages += r.npages;
            if rb.unsorted.n > RB_UNSORTED_MAX { rb_unsorted_sort_one(); }
        } else {
            rb_free_run(r);
        }
        return;
    }
    // A slot in the front cache stays HELD: it belongs to no slab's free slots.
    // A slot of a slab that is more than half free goes back to it instead,
    // so that slab can drain and be released: caching it would hand it out
    // again and keep the slab alive (the fullest-first policy, applied to
    // the front cache).
    let c = &rb.cls[r.cls];
    let draining = RB_USE_FULLEST && r.avail * 2 >= r.nslots;
    if RB_USE_FRONT && !draining && c.fc_n < c.fc_max && rb.fc_bytes + c.size <= RB_FC_TOTAL {
        c.fc[c.fc_n] = p;
        c.fc_n += 1;
        rb.fc_total += 1;
        rb.fc_bytes += c.size;
        return;
    }
    rb_set_state(ch, p, RB_S_FREE);
    rb_slab_put(r, p);
}

// The oldest block leaves the quarantine.
fn rb_evict() {
    let p = rb.q[rb.qhead];
    rb.qhead = (rb.qhead + 1) & (RB_QMAX - 1);
    rb.qn -= 1;
    if p != null { rb_recycle(p); }
}

fn rb_huge_unmap(h: *RbHuge) {
    rb_radix_set(h.base, h.reg_len, null);
    rb_munmap(h.map, h.map_len);
    rb.mapped -= h.data_len;
    if h.guarded {
        rb.guarded -= 1;
        rb.reserved -= h.map_len - h.data_len;
    }
    rb_pool_give(&rb.huge_pool, h as *u8);
}

// A freed huge block is unmapped at once, or kept in the retained bin (at most
// 4 mappings and 32 MiB, oldest unmapped first). Fast mode poisons its first
// bytes; strict mode makes it inaccessible, so a use after free faults.
fn rb_free_huge(h: *RbHuge) {
    rb_hlist_remove(&rb.huge_live, h);
    rb.huge -= 1;
    rb.allocated -= h.data_len;
    if RB_USE_RETAIN && h.data_len <= RB_RETAIN_BYTES / 2 {
        h.state = RB_H_RETAINED;
        if rb.strict {
            rb_mprotect(h.data, h.data_len, 0);
        } else {
            mem_fill(h.user, rb.pbyte, rb_min(RB_POISON_FAST, h.size + RB_CANARY));
        }
        rb_hlist_push(&rb.retained, h);
        rb.retained_bytes += h.data_len;
        while rb.retained.n > RB_RETAIN_N || rb.retained_bytes > RB_RETAIN_BYTES {
            let old = rb.retained.tail;
            rb_hlist_remove(&rb.retained, old);
            rb.retained_bytes -= old.data_len;
            rb_huge_unmap(old);
        }
        return;
    }
    rb_huge_unmap(h);
}

fn rb_free(p: *u8, op: *u8) {
    if rb == null { rb_init(); }
    if rb.checks { rb_op_check(); }
    if !rb_find_block(p, op) {
        if rb.b_corrupt { rb_condemn_found(p); }
        return;
    }
    rb.frees += 1;
    rb.live -= 1;
    rb.in_use -= rb.b_size;
    if rb.frees % RB_DECAY_FREES == 0 { rb_decay(); }
    if rb.b_kind == 0 {
        rb_free_huge(rb.b_huge);
        return;
    }
    let r = rb.b_run;
    let slot = rb.b_slot;
    rb.allocated -= slot;
    if r.kind == RB_RUN_SLAB { rb.cls[r.cls].live -= 1; } else { rb.large -= 1; }
    rb_set_state(rb.b_chunk, p, RB_S_HELD);
    rb_poison_fill(p, rb_poison_len(slot));
    // the quarantine: a FIFO ring bounded in blocks and bytes
    while rb.qn >= rb.qcap { rb_evict(); }
    rb.q[(rb.qhead + rb.qn) & (RB_QMAX - 1)] = p;
    rb.qn += 1;
    rb.qbytes += slot;
    while rb.qbytes > rb.qmaxb && rb.qn > 1 { rb_evict(); }
}

// Release a block obtained from `alloc`. Freeing null does nothing.
fn free(p: *void) {
    if p == null { return; }
    rb_free(p as *u8, "free");
}

// A page run shrinks to np pages: the tail goes back to the page layer.
fn rb_run_shrink(r: *RbRun, np: i64) {
    let tail = rb_pool_take(&rb.run_pool) as *RbRun;
    tail.chunk = r.chunk;
    tail.start = r.start + np * RB_PAGE;
    tail.npages = r.npages - np;
    rb.allocated -= tail.npages * RB_PAGE;
    r.npages = np;
    rb_free_run(tail);
}

// A page run grows to np pages if the pages right after it are a free run
// that is big enough. Returns whether it did.
fn rb_run_grow(r: *RbRun, np: i64) bool {
    let ch = r.chunk;
    let e = rb_page_index(r) + r.npages;
    if e >= RB_CHUNK_PAGES { return false; }
    let nx = ch.page[e];
    if nx == null || nx.kind != RB_RUN_FREE || r.npages + nx.npages < np { return false; }
    rb_bin_remove(nx);
    let want = np - r.npages;
    ch.page[e + nx.npages - 1] = null;
    if nx.npages > want {
        let rest = rb_pool_take(&rb.run_pool) as *RbRun;
        rest.chunk = ch;
        rest.start = nx.start + want * RB_PAGE;
        rest.npages = nx.npages - want;
        rest.kind = RB_RUN_FREE;
        let s = rb_page_index(rest);
        ch.page[s] = rest;
        ch.page[s + rest.npages - 1] = rest;
        rb_bin_insert(rest);
    }
    nx.npages = want;
    rb_run_commit(nx, false, 0);
    rb_pool_give(&rb.run_pool, nx as *u8);
    for i in e..e + want { ch.page[i] = r; }
    rb.allocated += want * RB_PAGE;
    r.npages = np;
    return true;
}

// Grow or shrink a block, keeping its contents. `realloc(null, n)` allocates.
// A block that is already big enough is returned unchanged (same address):
// slots stay as they are, page runs give their tail pages back, huge blocks
// keep their mapping. Growing a page run uses the free pages after it when
// there are enough; otherwise the block moves.
fn realloc(p: *void, size: i64) *void {
    if p == null { return alloc(size); }
    if size < 0 { panic("heap: realloc to a negative size"); }
    let b = p as *u8;
    if rb == null { rb_init(); }
    if rb.checks { rb_op_check(); }
    if !rb_find_block(b, "realloc") {
        if rb.b_corrupt { rb_condemn_found(b); }
        return alloc(size);
    }
    rb.reallocs += 1;
    let old = rb.b_size;
    let need = size + RB_CANARY;
    var in_place = false;
    var end: *u8 = b + rb.b_slot;
    if rb.b_kind == RB_RUN_SLAB {
        in_place = need <= rb.b_slot;
    } else if rb.b_kind == RB_RUN_LARGE {
        let r = rb.b_run;
        if need <= RB_LARGE_MAX {
            let np = rb_run_pages(need);
            if np < r.npages { rb_run_shrink(r, np); }
            else if np > r.npages { rb_run_grow(r, np); }
        }
        in_place = need <= r.npages * RB_PAGE;
        end = b + r.npages * RB_PAGE;
    } else {
        let h = rb.b_huge;
        end = h.data + h.data_len;
        in_place = need <= end - b;
        if in_place { h.size = size; }
    }
    if in_place {
        if rb.strict && size > old { mem_fill(b + old, RB_JUNK, rb_min(size - old, RB_JUNK_MAX)); }
        rb_canary_set(b, size, end, rb.b_kind == 0);
        rb.in_use += size - old;
        return p;
    }
    let q: *u8 = rb_alloc(size, false);
    rb.allocs -= 1;
    mem_copy(q, b, rb_min(old, size));
    rb_free(b, "realloc");
    rb.frees -= 1;
    return q;
}

// ---------------------------------------------------------------- heap: introspection

// The requested size of a live block (checks it like free does).
fn heap_block_size(p: *void) i64 {
    if rb == null { rb_init(); }
    if !rb_find_block(p as *u8, "heap_block_size") { return -1; }
    return rb.b_size;
}

// The size class used for an allocation of `size` bytes (slab classes are
// below 176, page-run classes 176 to 271), or -1 for huge blocks.
fn heap_size_class(size: i64) i64 {
    if size < 0 || size > RB_LARGE_MAX - RB_CANARY { return -1; }
    if rb == null { rb_init(); }
    return rb_class_of(size + RB_CANARY);
}

fn heap_class_count() i64 { return RB_NCLASS; }

// The block size of class `cls`: requests of up to heap_class_size(cls) - 8 bytes fit.
fn heap_class_size(cls: i64) i64 {
    if rb == null { rb_init(); }
    if cls < 0 || cls >= RB_NCLASS { return 0; }
    return rb.cls[cls].size;
}

// How many of the bits s .. s+n-1 of `words` are 1?
fn rb_bits_count(words: *u64, s: i64, n: i64) i64 {
    var c = 0;
    for i in s..s + n {
        if (words[i >> 6] >> (i & 63)) & 1 != 0 { c += 1; }
    }
    return c;
}

// Bytes of free chunk pages that hold no memory: the decommitted runs, less
// the pages of theirs that may still hold some. Those are only ever at their
// ends, in a kernel page shared with a neighbour in use (rb_bin_insert), so
// with 4 KiB kernel pages there are none.
fn rb_clean_bytes() i64 {
    var held = 0;
    if rb.os_pages > 1 {
        for w in 0..17 {
            var bits = rb.clean_mask[w];
            while bits != 0 {
                var r = rb.clean_bins[w * 64 + rb_ctz(bits)].head;
                bits &= bits - 1;
                while r != null {
                    let s = rb_page_index(r);
                    let a = rb_kp_up(s);
                    let e = rb_kp_down(s + r.npages);
                    if a >= e { held += rb_bits_count(&r.chunk.dirty[0], s, r.npages); }
                    else { held += rb_bits_count(&r.chunk.dirty[0], s, a - s) + rb_bits_count(&r.chunk.dirty[0], e, s + r.npages - e); }
                    r = r.next;
                }
            }
        }
    }
    return (rb.clean_pages - held) * RB_PAGE;
}

fn rb_zero_slots(r: *RbRun) i64 {
    if r == null || !r.zero || r.tiny { return 0; }
    return r.nslots - r.fresh;
}

fn heap_class_stats(cls: i64) HeapClassStats {
    if rb == null { rb_init(); }
    var s: HeapClassStats;
    if cls < 0 || cls >= RB_NCLASS { return s; }
    let c = &rb.cls[cls];
    s.size = c.size;
    s.slab_pages = c.pages;
    s.slots = c.nslots;
    s.slabs = c.slabs;
    s.live = c.live;
    s.front = c.fc_n;
    s.partial = c.partial.n;
    s.full = c.full.n;
    s.empty = c.empty.n;
    var q = c.cur;
    if q != null {
        s.avail += q.avail;
        s.zero += rb_zero_slots(q);
    }
    q = c.partial.head;
    while q != null {
        s.avail += q.avail;
        s.zero += rb_zero_slots(q);
        q = q.next;
    }
    q = c.empty.head;
    while q != null {
        s.avail += q.avail;
        s.zero += rb_zero_slots(q);
        q = q.next;
    }
    return s;
}

fn heap_stats() HeapStats {
    if rb == null { rb_init(); }
    var s: HeapStats;
    s.in_use = rb.in_use;
    s.allocated = rb.allocated;
    s.live = rb.live;
    s.mapped = rb.mapped;
    s.metadata = rb.meta;
    s.reserved = rb.reserved;
    s.peak_mapped = rb.peak;
    s.clean = rb_clean_bytes();
    let backed = s.mapped - s.metadata - s.clean;
    if backed > 0 { s.fragmentation = (backed - s.in_use) * 100 / backed; }
    s.allocs = rb.allocs;
    s.frees = rb.frees;
    s.reallocs = rb.reallocs;
    s.mmaps = rb.mmaps;
    s.munmaps = rb.munmaps;
    s.decommits = rb.decommits;
    s.chunks = rb.nchunks;
    s.slabs = rb.slabs;
    s.slabs_created = rb.slabs_created;
    s.large = rb.large;
    s.huge = rb.huge;
    s.guarded = rb.guarded;
    s.errors = rb.errors;
    s.zero_skipped = rb.zeroed_bytes;
    s.mode = rb.mode;
    s.kernel_secret = !rb.weak_secret;
    s.page = rb.os_page;
    s.kernel_page = rb.kpage;
    s.misaligned = rb.misaligned;
    s.front = HeapBin { count: rb.fc_total, bytes: rb.fc_bytes, hits: rb.h_front };
    for i in 0..RB_NSLAB {
        let c = &rb.cls[i];
        s.partial.count += c.partial.n;
        s.full.count += c.full.n;
        s.empty.count += c.empty.n;
        s.partial.bytes += c.partial.n * c.pages * RB_PAGE;
        s.full.bytes += c.full.n * c.pages * RB_PAGE;
        if c.size <= RB_TINY_MAX && RB_USE_TINY {
            s.tiny.count += c.slabs;
            s.tiny.bytes += c.slabs * c.pages * RB_PAGE;
        }
        let z = heap_class_stats(i).zero;
        if z > 0 {
            s.zeroed.count += 1;
            s.zeroed.bytes += z * c.size;
        }
    }
    s.partial.hits = rb.h_partial;
    s.full.hits = rb.h_full;
    s.empty.bytes = rb.empty_bytes;
    s.empty.hits = rb.h_empty;
    s.tiny.hits = rb.h_tiny;
    s.unsorted = HeapBin { count: rb.unsorted.n, bytes: rb.unsorted_pages * RB_PAGE, hits: rb.h_unsorted };
    for i in 1..=RB_CHUNK_PAGES {
        s.runs.count += rb.dirty_bins[i].n;
        s.decommitted.count += rb.clean_bins[i].n;
    }
    s.runs.bytes = rb.dirty_pages * RB_PAGE;
    s.runs.hits = rb.h_runs;
    s.decommitted.bytes = rb.clean_pages * RB_PAGE;
    s.decommitted.hits = rb.h_clean;
    s.retained = HeapBin { count: rb.retained.n, bytes: rb.retained_bytes, hits: rb.h_retain };
    s.zeroed.hits = rb.h_zeroed;
    s.quarantine = HeapBin { count: rb.qn, bytes: rb.qbytes, hits: rb.h_quar };
    s.condemned = HeapBin { count: rb.ncond, bytes: rb.cond_bytes, hits: rb.h_cond };
    return s;
}

// Hand everything that can go back to the kernel: empty the quarantine and the
// front caches, release empty slabs and chunks, decommit free pages, unmap
// retained huge blocks. Returns the number of bytes no longer backed by memory.
fn heap_trim() i64 {
    if rb == null { return 0; }
    let before = rb.mapped - rb_clean_bytes();
    while rb.qn > 0 { rb_evict(); }
    for i in 0..RB_NSLAB {
        let c = &rb.cls[i];
        while c.fc_n > 0 {
            c.fc_n -= 1;
            rb.fc_total -= 1;
            rb.fc_bytes -= c.size;
            let p = c.fc[c.fc_n];
            let r = rb_run_of(p);
            rb_set_state(r.chunk, p, RB_S_FREE);
            rb_slab_put(r, p);
        }
        while c.empty.n > 0 {
            let r = c.empty.head;
            rb_list_remove(&c.empty, r);
            rb.empty_slabs -= 1;
            rb.empty_bytes -= r.npages * RB_PAGE;
            rb_slab_destroy(r);
        }
        let cur = c.cur;
        if cur != null && cur.avail == cur.nslots {
            c.cur = null;
            cur.where = RB_L_NONE;
            rb_slab_destroy(cur);
        }
    }
    while rb.unsorted.n > 0 { rb_unsorted_sort_one(); }
    rb.keep_chunks = 0;
    var ch = rb.chunks;
    while ch != null {
        let next = ch.next;
        if ch.empty { rb_chunk_release(ch); }
        ch = next;
    }
    rb.keep_chunks = RB_KEEP_CHUNKS;
    rb_purge(0);
    while rb.retained.n > 0 {
        let h = rb.retained.tail;
        rb_hlist_remove(&rb.retained, h);
        rb.retained_bytes -= h.data_len;
        rb_huge_unmap(h);
    }
    return before - (rb.mapped - rb_clean_bytes());
}

// ---------------------------------------------------------------- heap: heap_check

fn rb_ck_fail(what: *u8) {
    rb.ck_problems += 1;
    rb_err_internal(what);
}

// Verify one slab completely: every live slot's canary, the poison of every
// recycled slot, the free list (every link, and the poison behind it), and the
// counts.
fn rb_check_slab(r: *RbRun, by: *u8) {
    let ch = r.chunk;
    var nfree = 0;
    var nnone = 0;
    for i in 0..r.nslots {
        let p = r.start + i * r.slot;
        let st = rb_state(ch, p);
        if st == RB_S_LIVE {
            rb.ck_live += 1;
            let size = rb_canary_size(p, p + r.slot);
            if size < 0 || !rb_canary_fill_ok(p, size, p + r.slot) {
                rb.ck_problems += 1;
                rb_err_overflow(size, RB_RUN_SLAB, r.slot, by);
            }
        } else if st == RB_S_FREE {
            nfree += 1;
            if r.tiny {
                let bad = rb_poison_bad(p, 0, r.slot);
                if bad >= 0 {
                    rb.ck_problems += 1;
                    rb_err_uaf(RB_RUN_SLAB, r.slot, bad, by);
                }
            }
        } else if st == RB_S_NONE {
            nnone += 1;
        }
    }
    if r.tiny {
        if nfree != r.avail { rb_ck_fail("a tiny slab's free count does not match its bitmap"); }
        return;
    }
    if nnone != r.nslots - r.fresh { rb_ck_fail("a slab's count of never-used slots is wrong"); }
    var n = 0;
    var p = r.free;
    let end = r.start + r.nslots * r.slot;
    while p != null && n <= r.nlist {
        if p < r.start || p >= end || (p - r.start) % r.slot != 0 || rb_state(ch, p) != RB_S_FREE {
            rb.ck_problems += 1;
            rb_err_list(r.slot, by);
            return;
        }
        let bad = rb_poison_bad(p, 8, rb_poison_len(r.slot));
        if bad >= 0 {
            rb.ck_problems += 1;
            rb_err_uaf(RB_RUN_SLAB, r.slot, bad, by);
        }
        n += 1;
        p = rb_decode(p);
    }
    if n != r.nlist { rb_ck_fail("a slab's free list is longer or shorter than its count"); }
    if nfree != r.nlist + r.lost { rb_ck_fail("a slab's free slots do not match its free list"); }
    if r.avail != r.nlist + r.nslots - r.fresh { rb_ck_fail("a slab's count of available slots is wrong"); }
}

// One of a class's slab lists: every slab on it says so and has the right fill.
fn rb_check_list(l: *RbList, ci: i64, where: i64) i64 {
    var n = 0;
    var r = l.head;
    while r != null && n <= l.n {
        if r.kind != RB_RUN_SLAB || r.cls != ci || r.where != where { rb_ck_fail("a slab list holds a run that is not its slab"); }
        if where == RB_L_FULL && r.avail != 0 { rb_ck_fail("a slab on the full list has free slots"); }
        if where == RB_L_EMPTY && r.avail != r.nslots { rb_ck_fail("a slab in the empty bin is not empty"); }
        n += 1;
        r = r.next;
    }
    if n != l.n { rb_ck_fail("a slab list's count is wrong"); }
    return n;
}

// Walk the whole heap and verify every invariant: the page map of every chunk,
// every slab and slab list, the canary of every live block, the poison of
// every block in the quarantine, the front caches and the retained huge
// blocks, the bins and the counters. Returns the number of problems found; by
// default the first one ends the program, so it returns only with 0 (in
// continue mode it reports each and goes on, and damaged blocks waiting for
// reuse are condemned).
fn heap_check() i64 {
    if rb == null { rb_init(); }
    if rb.checking { return 0; }
    rb.checking = true;
    rb.ck_problems = 0;
    rb.ck_live = 0;
    var live = 0;
    var dirty = 0;
    var clean = 0;
    var nslabs = 0;
    var ch = rb.chunks;
    var nch = 0;
    while ch != null {
        nch += 1;
        var i = 0;
        while i < RB_CHUNK_PAGES {
            let r = ch.page[i];
            if r == null || r.chunk != ch || r.start != ch.base + i * RB_PAGE || r.npages < 1 || i + r.npages > RB_CHUNK_PAGES {
                rb_ck_fail("a chunk's page map is inconsistent");
                break;
            }
            if r.kind == RB_RUN_FREE {
                if ch.page[i + r.npages - 1] != r { rb_ck_fail("a free run's last page does not point to it"); }
                if r.where == RB_L_DIRTY { dirty += r.npages; } else if r.where == RB_L_CLEAN { clean += r.npages; } else { rb_ck_fail("a free run is in no bin"); }
                // in the run bins exactly when it has memory that can be handed back (rb_bin_insert)
                let a = rb_kp_up(i);
                let e = rb_kp_down(i + r.npages);
                if (a < e && rb_bits_any(&ch.dirty[0], a, e - a)) != (r.where == RB_L_DIRTY) {
                    rb_ck_fail("a free run is in the wrong kind of bin (with or without memory)");
                }
            } else if r.kind == RB_RUN_SLAB {
                nslabs += 1;
                rb_check_slab(r, "heap_check");
            } else if r.kind == RB_RUN_LARGE {
                let st = rb_state(ch, r.start);
                if st == RB_S_LIVE {
                    live += 1;
                    let end = r.start + r.npages * RB_PAGE;
                    let size = rb_canary_size(r.start, end);
                    if size < 0 || !rb_canary_fill_ok(r.start, size, end) {
                        rb.ck_problems += 1;
                        rb_err_overflow(size, RB_RUN_LARGE, r.npages * RB_PAGE, "heap_check");
                    }
                }
            } else if r.kind != RB_RUN_UNSORTED {
                rb_ck_fail("a run has an unknown kind");
            }
            i += r.npages;
        }
        ch = ch.next;
    }
    if nch != rb.nchunks { rb_ck_fail("the chunk count is wrong"); }
    if dirty != rb.dirty_pages || clean != rb.clean_pages { rb_ck_fail("the run bins' page counts are wrong"); }
    if nslabs != rb.slabs { rb_ck_fail("the slab count is wrong"); }
    // the slab lists of every class
    var listed = 0;
    for ci in 0..RB_NSLAB {
        let c = &rb.cls[ci];
        if c.cur != null {
            listed += 1;
            if c.cur.kind != RB_RUN_SLAB || c.cur.cls != ci || c.cur.where != RB_L_CUR { rb_ck_fail("a class's current slab is not its slab"); }
        }
        listed += rb_check_list(&c.partial, ci, RB_L_PARTIAL);
        listed += rb_check_list(&c.full, ci, RB_L_FULL);
        listed += rb_check_list(&c.empty, ci, RB_L_EMPTY);
    }
    // every slab is the current one of its class or on exactly one list
    if listed != rb.slabs { rb_ck_fail("a slab is on no list, or on more than one"); }
    // the quarantine: every block still poisoned
    for k in 0..rb.qn {
        let qi = (rb.qhead + k) & (RB_QMAX - 1);
        let p = rb.q[qi];
        if p == null { continue; }
        let r = rb_run_of(p);
        var slot = r.slot;
        var kind = RB_RUN_SLAB;
        if r.kind == RB_RUN_LARGE {
            slot = r.npages * RB_PAGE;
            kind = RB_RUN_LARGE;
        }
        if rb_state(r.chunk, p) != RB_S_HELD { rb_ck_fail("a block in the quarantine is not marked as held"); }
        let bad = rb_poison_bad(p, 0, rb_poison_len(slot));
        if bad >= 0 {
            rb.ck_problems += 1;
            rb_err_uaf(kind, slot, bad, "heap_check");
            rb.q[qi] = null;
            rb.qbytes -= slot;
            rb_condemn(p, slot);
        }
    }
    // front caches: released slots, still poisoned
    var nfc = 0;
    var fcb = 0;
    for ci in 0..RB_NSLAB {
        let c = &rb.cls[ci];
        var j = 0;
        while j < c.fc_n {
            let p = c.fc[j];
            let r = rb_run_of(p);
            if r == null || r.kind != RB_RUN_SLAB || r.cls != ci || rb_state(r.chunk, p) != RB_S_HELD {
                rb_ck_fail("a front cache holds a slot that is not marked as held");
            }
            let bad = rb_poison_bad(p, 0, rb_poison_len(c.size));
            if bad >= 0 {
                rb.ck_problems += 1;
                rb_err_uaf(RB_RUN_SLAB, c.size, bad, "heap_check");
                c.fc_n -= 1;
                c.fc[j] = c.fc[c.fc_n];
                rb.fc_total -= 1;
                rb.fc_bytes -= c.size;
                rb_condemn(p, c.size);
                continue;
            }
            nfc += 1;
            fcb += c.size;
            j += 1;
        }
    }
    if nfc != rb.fc_total || fcb != rb.fc_bytes { rb_ck_fail("the front-cache counts are wrong"); }
    // huge blocks: their data (between the guards) is whole kernel pages
    var h = rb.huge_live.head;
    while h != null {
        live += 1;
        let end = h.data + h.data_len;
        if ((h.data as i64) | h.data_len) & (rb.os_page - 1) != 0 { rb_ck_fail("a huge block is not whole kernel pages"); }
        if *((end - 8) as *u64) != rb_mac(h.user, h.size) || !rb_canary_fill_ok(h.user, h.size, end) {
            rb.ck_problems += 1;
            rb_err_overflow(h.size, 0, h.size, "heap_check");
        }
        h = h.next;
    }
    h = rb.retained.head;
    while h != null {
        if ((h.data as i64) | h.data_len) & (rb.os_page - 1) != 0 { rb_ck_fail("a huge block is not whole kernel pages"); }
        if !rb.strict {
            let bad = rb_poison_bad(h.user, 0, rb_min(RB_POISON_FAST, h.size + RB_CANARY));
            if bad >= 0 {
                rb.ck_problems += 1;
                rb_err_uaf(0, h.size, bad, "heap_check");
            }
        }
        h = h.next;
    }
    if live + rb.ck_live != rb.live { rb_ck_fail("the count of live blocks is wrong"); }
    rb.checking = false;
    return rb.ck_problems;
}

// ---------------------------------------------------------------- heap: heap_dump

fn rb_dump_bytes(n: i64) {
    if n >= 10 << 20 { print(n >> 20, " MiB"); }
    else if n >= 10 << 10 { print(n >> 10, " KiB"); }
    else { print(n, " B"); }
}

fn rb_dump_num(x: i64, width: i64) {
    var n = 1;
    var v = x;
    while v >= 10 {
        v /= 10;
        n += 1;
    }
    for i in n..width { print_char(' '); }
    print(x);
}

fn rb_dump_bin(name: *u8, b: HeapBin, unit: *u8, hits: *u8) {
    print("  ", name);
    for i in strlen(name)..14 { print_char(' '); }
    rb_dump_num(b.count, 5);
    print(" ", unit);
    for i in strlen(unit)..7 { print_char(' '); }
    rb_dump_bytes(b.bytes);
    println("; ", hits, " ", b.hits);
}

// A text picture of the heap: totals, every bin, the size classes in use and a
// map of every chunk (one character per 16 pages: S slab, T tiny slab,
// L large block, u unsorted, - free with memory, . free without). It prints
// no addresses, so its output is the same on every run of a program.
fn heap_dump() {
    let s = heap_stats();
    print("ribbon heap: ");
    if rb.paranoid { print("paranoid"); } else if rb.strict { print("strict"); } else { print("fast"); }
    if rb.cont { print(", continue on error"); }
    if rb.weak_secret { print(", WEAK SECRET (no kernel randomness)"); }
    if rb.os_page != RB_PAGE {
        print(", ", rb.os_page >> 10, " KiB kernel pages");
        if rb.os_page > rb.kpage { print(" (simulated)"); }
    }
    if rb.misaligned > 0 { print(", ", rb.misaligned, " MISALIGNED KERNEL REQUESTS REFUSED"); }
    println("");
    print("  in use ");
    rb_dump_bytes(s.in_use);
    print(" in ", s.live, " blocks (");
    rb_dump_bytes(s.allocated);
    print(" of slots); mapped ");
    rb_dump_bytes(s.mapped);
    print(" (metadata ");
    rb_dump_bytes(s.metadata);
    print("), peak ");
    rb_dump_bytes(s.peak_mapped);
    println("");
    println("  chunks ", s.chunks, ", slabs ", s.slabs, ", large ", s.large, ", huge ", s.huge,
        ", fragmentation ", s.fragmentation, "%");
    println("bins:");
    rb_dump_bin("front cache", s.front, "blocks", "hits");
    rb_dump_bin("partial slabs", s.partial, "slabs", "chosen");
    rb_dump_bin("full slabs", s.full, "slabs", "filled");
    rb_dump_bin("empty slabs", s.empty, "slabs", "reused");
    rb_dump_bin("tiny bitmap", s.tiny, "slabs", "blocks");
    rb_dump_bin("unsorted", s.unsorted, "runs", "exact fits");
    rb_dump_bin("run bins", s.runs, "runs", "best fits");
    rb_dump_bin("decommitted", s.decommitted, "runs", "reused");
    rb_dump_bin("retained huge", s.retained, "maps", "reused");
    rb_dump_bin("zeroed", s.zeroed, "slabs", "memsets skipped");
    rb_dump_bin("quarantine", s.quarantine, "blocks", "released");
    rb_dump_bin("condemned", s.condemned, "blocks", "condemned");
    println("classes in use: class   size  slabs   live  avail  front   zero");
    for i in 0..RB_NSLAB {
        let c = heap_class_stats(i);
        if c.slabs == 0 && c.front == 0 { continue; }
        print("                ");
        rb_dump_num(i, 5);
        rb_dump_num(c.size, 7);
        rb_dump_num(c.slabs, 7);
        rb_dump_num(c.live, 7);
        rb_dump_num(c.avail, 7);
        rb_dump_num(c.front, 7);
        rb_dump_num(c.zero, 7);
        println("");
    }
    var ch = rb.chunks;
    var k = 0;
    while ch != null {
        print("chunk ", k, ": ");
        for cell in 0..64 {
            // the most significant thing in the cell's 16 pages
            var mark: u8 = '.';
            var rank = 0;
            for j in 0..16 {
                let pg = cell * 16 + j;
                var r = ch.page[pg];
                if r == null {
                    // inside a free run: find its first page
                    var q = pg;
                    while q > 0 && ch.page[q] == null { q -= 1; }
                    r = ch.page[q];
                }
                var m: u8 = '.';
                var mr = 0;
                if r.kind == RB_RUN_SLAB {
                    mr = 4;
                    if r.tiny { m = 'T'; } else { m = 'S'; }
                } else if r.kind == RB_RUN_LARGE {
                    m = 'L';
                    mr = 4;
                } else if r.kind == RB_RUN_UNSORTED {
                    m = 'u';
                    mr = 3;
                } else if (ch.dirty[pg >> 6] >> (pg & 63)) & 1 != 0 {
                    m = '-';
                    mr = 2;
                }
                if mr > rank {
                    mark = m;
                    rank = mr;
                }
            }
            print_char(mark);
        }
        println("");
        ch = ch.next;
        k += 1;
    }
}

import "std/fmt";

// ---------------------------------------------------------------- traits
//
// std's traits. The compiler gives them their meaning: operators on structs and enums with
// payloads call them (`==` Eq, `<` Ord, `+` Add, ...), `print`, `println` and `{}` call Display,
// and the built-in types implement them already (docs/std/traits.md). An impl of Eq, Ord, Hash
// or Display that leaves out the function gets a derived one: `impl Eq for Point {}` compares
// the fields one by one.

// `a == b` and `a != b`.
trait Eq { fn eq(self: *Self, other: *Self) bool; }

// `a < b` (and `>`, `<=`, `>=`): a strict order.
trait Ord { fn less(self: *Self, other: *Self) bool; }

// A hash of the value, consistent with Eq (equal values have equal hashes): std/map's keys.
trait Hash { fn hash(self: *Self) u64; }

// What `print`, `println` and `{}` write for the value: `format(out, "...", ...)` into `out`.
trait Display { fn fmt(self: *Self, out: *FmtOut); }

// `a + b`, `a - b`, `a * b`, `a / b`, `a % b` (both of the same type) and `-a`.
trait Add { fn add(self: Self, other: Self) Self; }
trait Sub { fn sub(self: Self, other: Self) Self; }
trait Mul { fn mul(self: Self, other: Self) Self; }
trait Div { fn div(self: Self, other: Self) Self; }
trait Rem { fn rem(self: Self, other: Self) Self; }
trait Neg { fn neg(self: Self) Self; }

// The built-in scalar types: integers, floats, bool, pointers and functions. Only the compiler
// implements it; generic code can ask `if T: Scalar { ... }`.
trait Scalar {}
