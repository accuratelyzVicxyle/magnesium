// Inline assembly, both architectures: each function has an x86-64 and an AArch64 block, and only
// the one for the target is compiled, so the output is the same everywhere.

fn ticks() u64 {
    var t: u64;
    asm x86_64 (out(rax) lo, out(rdx) hi, clobber(memory)) { "rdtsc" }
    asm aarch64 (out(reg) t) { "mrs {t}, cntvct_el0" }
    if ARCH_X86_64 { t = hi << 32 | lo; }
    return t;
}
var lo: u64;
var hi: u64;

fn popcount(x: u64) u64 {
    var n: u64;
    asm x86_64 (out(reg) n, in(reg) x, nomem) { "popcnt {n}, {x}" }
    asm aarch64 (out(reg) n, in(reg) x, nomem, clobber(v31)) {
        "fmov d31, {x}"
        "cnt v31.8b, v31.8b"
        "addv b31, v31.8b"
        "fmov {n:w}, s31"
    }
    return n;
}

fn leading_zeros(x: u64) u64 {
    var n: u64;
    asm x86_64 (out(reg) n, in(reg) x) {
        "mov {n}, 64"
        "test {x}, {x}"
        "jz done"
        "bsr {n}, {x}"
        "xor {n}, 63"
        "done:"
    }
    asm aarch64 (out(reg) n, in(reg) x) { "clz {n}, {x}" }
    return n;
}

fn swap_bytes(x: u32) u32 {
    var r: u32 = x;
    asm x86_64 (inout(reg) r) { "bswap {r}" }
    asm aarch64 (inout(reg) r) { "rev {r}, {r}" }
    return r;
}

fn add3(a: i64, b: i64, c: i64) i64 {
    var r: i64 = a;
    asm x86_64 (inout(reg) r, in(reg) b, in(reg) c) {
        "add {r}, {b}"
        "add {r}, {c}"
    }
    asm aarch64 (inout(reg) r, in(reg) b, in(reg) c) {
        "add {r}, {r}, {b}"
        "add {r}, {r}, {c}"
    }
    return r;
}

// returns the old value
fn fetch_add(p: *i64, v: i64) i64 {
    var old: i64 = v;
    asm x86_64 (in(reg) p, inout(reg) old) { "lock xadd [{p}], {old}" }
    asm aarch64 (in(reg) p, in(reg) v, out(reg) old, clobber(x16, x17)) {
        "again:"
        "ldaxr {old}, [{p}]"
        "add x16, {old}, {v}"
        "stlxr w17, x16, [{p}]"
        "cbnz w17, again"
    }
    return old;
}

fn cas(p: *i64, expected: i64, desired: i64) bool {
    var ok: bool;
    asm x86_64 (in(reg) p, in(rax) expected, in(reg) desired, out(reg) ok, clobber(rax)) {
        "lock cmpxchg [{p}], {desired}"
        "sete {ok}"
    }
    asm aarch64 (in(reg) p, in(reg) expected, in(reg) desired, out(reg) ok, clobber(x16, x17)) {
        "retry:"
        "ldaxr x16, [{p}]"
        "cmp x16, {expected}"
        "b.ne fail"
        "stlxr w17, {desired}, [{p}]"
        "cbnz w17, retry"
        "fail:"
        "cset {ok:w}, eq"
    }
    return ok;
}

// a 32-bit output that the asm leaves negative: the compiler re-extends it
fn neg32(x: i32) i32 {
    var r: i32;
    asm x86_64 (out(reg) r, in(reg) x) {
        "mov {r}, {x}"
        "neg {r}"
    }
    asm aarch64 (out(reg) r, in(reg) x) { "neg {r}, {x}" }
    return r;
}

fn byte_add(a: u8, b: u8) u8 {
    var r: u8;
    asm x86_64 (out(reg) r, in(reg) a, in(reg) b) {
        "mov {r}, {a}"
        "add {r}, {b}"
    }
    asm aarch64 (out(reg) r, in(reg) a, in(reg) b) { "add {r}, {a}, {b}" }
    return r; // wraps at 256 because the output is truncated to u8
}

fn hypot(a: f64, b: f64) f64 {
    var r: f64;
    asm x86_64 (out(freg) r, in(freg) a, in(freg) b, clobber(xmm15)) {
        "movaps {r}, {a}"
        "mulsd {r}, {a}"
        "movaps xmm15, {b}"
        "mulsd xmm15, {b}"
        "addsd {r}, xmm15"
        "sqrtsd {r}, {r}"
    }
    asm aarch64 (out(freg) r, in(freg) a, in(freg) b) {
        "fmul {r}, {a}, {a}"
        "fmadd {r}, {b}, {b}, {r}"
        "fsqrt {r}, {r}"
    }
    return r;
}

fn half(x: f32) f32 {
    var r: f32;
    asm x86_64 (out(xmm2) r, in(xmm1) x, clobber(xmm3)) {
        "mov eax, 0x3f000000"
        "movd xmm3, eax"
        "movaps xmm2, xmm1"
        "mulss xmm2, xmm3"
    }
    asm aarch64 (out(s2) r, in(s1) x) {
        "fmov s3, #0.5"
        "fmul s2, s1, s3"
    }
    return r;
}

const SHIFT = 12;

fn shifted(x: u64) u64 {
    var r: u64;
    asm x86_64 (out(reg) r, in(reg) x, k = const SHIFT) {
        "mov {r}, {x}"
        "shl {r}, {k}"
    }
    asm aarch64 (out(reg) r, in(reg) x, k = const SHIFT) { "lsl {r}, {x}, #{k}" }
    return r;
}

// a raw write(2): different registers and numbers on each system
fn raw_write(fd: i64, p: *u8, n: i64) i64 {
    var r: i64;
    if OS_LINUX {
        asm x86_64 (out(rax) r, in(rax) 1, in(rdi) fd, in(rsi) p, in(rdx) n, clobber(rcx, r11, memory)) { "syscall" }
        asm aarch64 (out(x0) r, in(x8) 64, in(x0) fd, in(x1) p, in(x2) n) { "svc #0" }
    } else {
        asm x86_64 (out(rax) r, in(rax) 0x2000004, in(rdi) fd, in(rsi) p, in(rdx) n, clobber(rcx, r11, memory)) {
            "syscall"
        }
        asm aarch64 (out(x0) r, in(x16) 4, in(x0) fd, in(x1) p, in(x2) n) { "svc #0x80" }
    }
    return r;
}

fn main() {
    let t0 = ticks();
    let t1 = ticks();
    println("ticks do not go backwards: ", t1 >= t0);
    println("popcount: ", popcount(0), " ", popcount(0xff00ff), " ", popcount(0xffffffffffffffff));
    println("leading zeros: ", leading_zeros(1), " ", leading_zeros(0x8000000000000000), " ", leading_zeros(0));
    printf("bswap: {:x}\n", swap_bytes(0x11223344));
    println("add3: ", add3(1, 20, 300));
    var counter: i64 = 40;
    let old = fetch_add(&counter, 2);
    println("fetch_add: old ", old, " new ", counter);
    println("cas: ", cas(&counter, 42, 7), " ", counter, " ", cas(&counter, 42, 9), " ", counter);
    println("neg32: ", neg32(5), " ", neg32(-2147483647));
    println("byte_add: ", byte_add(200, 100));
    println("hypot: ", hypot(3.0, 4.0));
    println("half: ", half(3.0));
    println("shifted: ", shifted(3));
    flush();
    let msg = "raw write\n";
    let n = raw_write(1, msg, 10);
    println("wrote ", n, " bytes");
}
