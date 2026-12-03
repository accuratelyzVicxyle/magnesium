// Inline assembly under register pressure: values live across blocks that destroy most
// registers, more `reg` operands than there are free registers (some must live in scratch
// registers), fixed operands that form cycles with the arguments, callee-saved registers, float
// registers, the same variable as several operands, unused outputs, blocks in loops.

// 16 values live across a block that destroys most integer registers
fn pressure(seed: i64) i64 {
    let a0 = seed + 1;
    let a1 = seed * 3;
    let a2 = seed ^ 77;
    let a3 = seed - 9;
    let a4 = seed * seed;
    let a5 = seed << 3;
    let a6 = seed + 1000;
    let a7 = seed * 7 + 1;
    let a8 = seed | 0x100;
    let a9 = seed & 0xff;
    let a10 = seed - 4000;
    let a11 = seed * 11;
    let a12 = seed + 12;
    let a13 = seed * 13;
    let a14 = seed ^ 0x5555;
    let a15 = seed + 15;
    var t: i64 = seed;
    asm x86_64 (inout(reg) t, clobber(rax, rcx, rdx, rsi, rdi, r8, r9, r10, r11, rbx, r12)) {
        "add {t}, 5"
        "mov rax, -1"
        "mov rcx, -1"
        "mov rdx, -1"
        "mov rsi, -1"
        "mov rdi, -1"
        "mov r8, -1"
        "mov r9, -1"
        "mov rbx, -1"
        "mov r12, -1"
    }
    asm aarch64 (inout(reg) t,
                 clobber(x0, x1, x2, x3, x4, x5, x6, x7, x9, x10, x11, x12, x13, x14, x15, x19, x20, x21)) {
        "add {t}, {t}, #5"
        "mov x0, #-1"
        "mov x9, #-1"
        "mov x15, #-1"
        "mov x19, #-1"
        "mov x21, #-1"
    }
    return a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10 + a11 + a12 + a13 + a14 + a15 + t;
}

fn pressure_ref(seed: i64) i64 {
    return (seed + 1) + seed * 3 + (seed ^ 77) + (seed - 9) + seed * seed + (seed << 3) + (seed + 1000) +
           (seed * 7 + 1) + (seed | 0x100) + (seed & 0xff) + (seed - 4000) + seed * 11 + (seed + 12) +
           seed * 13 + (seed ^ 0x5555) + (seed + 15) + seed + 5;
}

// six `reg` operands while the block destroys nine of the fourteen allocatable registers:
// some operands cannot get a register of their own and work in scratch registers
fn crowded(a: i64, b: i64, c: i64, d: i64) i64 {
    var x: i64;
    var y: i64;
    asm x86_64 (in(reg) a, in(reg) b, in(reg) c, in(reg) d, out(reg) x, out(reg) y,
                clobber(rax, rcx, rdx, rsi, rdi, r8, r9, rbx, r12)) {
        "mov {x}, {a}"
        "add {x}, {b}"
        "mov {y}, {c}"
        "imul {y}, {d}"
    }
    asm aarch64 (in(reg) a, in(reg) b, in(reg) c, in(reg) d, out(reg) x, out(reg) y,
                 clobber(x0, x1, x2, x3, x4, x5, x6, x7, x9, x10, x11, x12, x13, x14, x15, x19, x20, x21, x22, x23,
                         x24)) {
        "add {x}, {a}, {b}"
        "mul {y}, {c}, {d}"
    }
    return x * 1000 + y;
}

// the fixed inputs are the arguments swapped: a cycle, with every scratch register taken
fn swapped(a: i64, b: i64) i64 {
    var r: i64;
    asm x86_64 (in(rsi) a, in(rdi) b, out(rax) r, clobber(r10, r11)) {
        "mov rax, rdi"
        "shl rax, 8"
        "or rax, rsi"
    }
    asm aarch64 (in(x1) a, in(x0) b, out(x2) r, clobber(x8, x16, x17)) {
        "lsl x2, x0, #8"
        "orr x2, x2, x1"
    }
    return r;
}

// three-way cycle of fixed outputs into the argument registers of a call
fn rotate3(a: i64, b: i64, c: i64) i64 { return a * 100 + b * 10 + c; }

fn cycle_out(p: i64, q: i64, r: i64) i64 {
    var x: i64;
    var y: i64;
    var z: i64;
    asm x86_64 (in(rdi) p, in(rsi) q, in(rdx) r, out(rsi) x, out(rdx) y, out(rdi) z) {
        "xchg rdi, rsi"
        "xchg rsi, rdx"
    }
    asm aarch64 (in(x0) p, in(x1) q, in(x2) r, out(x1) x, out(x2) y, out(x0) z, clobber(x9)) {
        "mov x9, x0"
        "mov x0, x1"
        "mov x1, x2"
        "mov x2, x9"
    }
    return rotate3(x, y, z);
}

// callee-saved registers used by a block: the function saves them, so the caller's values survive
fn uses_callee_saved(v: i64) i64 {
    var r: i64;
    asm x86_64 (in(rbx) v, out(r12) r, clobber(r13, r14, r15, rbp)) {
        "mov r13, rbx"
        "mov r14, 3"
        "imul r13, r14"
        "mov r15, r13"
        "mov rbp, r15"
        "lea r12, [rbp+1]"
    }
    asm aarch64 (in(x19) v, out(x20) r, clobber(x21, x22, x28)) {
        "mov x21, #3"
        "mul x22, x19, x21"
        "mov x28, x22"
        "add x20, x28, #1"
    }
    return r;
}

fn callee_saved_caller(n: i64) i64 {
    var acc: i64 = 0;
    let k1 = n * 2;
    let k2 = n * 3;
    let k3 = n * 5;
    let k4 = n * 7;
    let k5 = n * 11;
    let k6 = n * 13;
    for i in 0..n {
        acc += uses_callee_saved(i) + k1 + k2 + k3 + k4 + k5 + k6;
    }
    return acc + k1 * k6;
}

// floats live across a block that destroys most float registers
fn fpressure(x: f64) f64 {
    let f0 = x + 1.0;
    let f1 = x * 2.0;
    let f2 = x - 3.0;
    let f3 = x * x;
    let f4 = x / 4.0;
    let f5 = x + 0.5;
    let f6 = x * 6.0;
    let f7 = x - 7.25;
    var y: f64 = x;
    asm x86_64 (inout(freg) y, clobber(xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7, xmm8, xmm9, xmm14, xmm15)) {
        "addsd {y}, {y}"
        "xorps xmm0, xmm0"
        "xorps xmm7, xmm7"
        "xorps xmm9, xmm9"
    }
    asm aarch64 (inout(freg) y, clobber(d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, d10, d16, d17, d18, d19, d20)) {
        "fadd {y}, {y}, {y}"
        "movi d0, #0"
        "movi d8, #0"
        "movi d10, #0"
        "movi d20, #0"
    }
    return f0 + f1 + f2 + f3 + f4 + f5 + f6 + f7 + y;
}

fn fpressure_ref(x: f64) f64 {
    return (x + 1.0) + x * 2.0 + (x - 3.0) + x * x + x / 4.0 + (x + 0.5) + x * 6.0 + (x - 7.25) + (x + x);
}

// the same variable as two inputs and the output
fn square_plus(x: i64) i64 {
    var r: i64 = x;
    asm x86_64 (a = in(reg) x, b = in(reg) x, out(reg) r) {
        "mov {r}, {a}"
        "imul {r}, {b}"
        "add {r}, {a}"
    }
    asm aarch64 (a = in(reg) x, b = in(reg) x, out(reg) r) { "madd {r}, {a}, {b}, {a}" }
    return r;
}

// an output nobody reads: the block still runs (it also writes memory)
fn store_through(p: *i64) {
    var unused: i64;
    asm x86_64 (out(reg) unused, in(reg) p) {
        "mov {unused}, 99"
        "mov [{p}], {unused}"
    }
    asm aarch64 (out(reg) unused, in(reg) p) {
        "mov {unused}, #99"
        "str {unused}, [{p}]"
    }
}

// a block in a loop, with values that live across it
fn loop_sum(n: i64) i64 {
    var s: i64 = 0;
    var odd: i64 = 0;
    for i in 0..n {
        var bit: i64;
        asm x86_64 (in(reg) i, out(reg) bit) {
            "mov {bit}, {i}"
            "and {bit}, 1"
        }
        asm aarch64 (in(reg) i, out(reg) bit) { "and {bit}, {i}, #1" }
        odd += bit;
        s += i * bit;
    }
    return s * 1000 + odd;
}

fn main() {
    var bad = 0;
    for seed in -3..40 {
        if pressure(seed * 7919) != pressure_ref(seed * 7919) {
            println("pressure differs at ", seed);
            bad += 1;
        }
        if fpressure(seed as f64 * 0.5) != fpressure_ref(seed as f64 * 0.5) {
            println("fpressure differs at ", seed);
            bad += 1;
        }
    }
    println("pressure: ", pressure(5), " fpressure: ", fpressure(1.5), " mismatches: ", bad);
    println("crowded: ", crowded(1, 2, 3, 4), " ", crowded(-10, 3, 7, -6));
    println("swapped: ", swapped(0x12, 0x34));
    println("cycle_out: ", cycle_out(1, 2, 3));
    println("callee saved: ", callee_saved_caller(10));
    println("square_plus: ", square_plus(9));
    var cell: i64 = 0;
    store_through(&cell);
    println("store_through: ", cell);
    println("loop_sum: ", loop_sum(100));
}
