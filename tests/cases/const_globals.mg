// Regression tests for bugs found by the differential fuzzer (tools/fuzz) and the docs review:
// constant initializers of globals must be evaluated in the declared type, exactly like code.
// Expected values come from equivalent C programs.

// ---- 001-const-int-to-f32-double-rounding
// An integer constant converted to f32 at compile time is rounded twice (to f64, then to f32).
// 2^60 + 2^36 + 1 lies just above the midpoint between two f32 neighbours, so the correct f32 is
// 2^60 + 2^37 (bits_1 0x5d800001); rounding through f64 first lands exactly on the midpoint and then
// rounds to even, 2^60 (bits_1 0x5d800000).
fn bits_1(x: f32) u32 { var t = x; let p = &t as *u32; return *p; }
var big_1: i64 = 1152921573326323713;          // the same value, but converted at run time
var g_1: f32 = 1152921573326323713;            // global initializer
fn case_1() {
    let a = (1152921573326323713 as i64) as f32;   // cast of a literal: folded
    let b: f32 = 1152921573326323713;              // literal in an f32 context: folded
    let c = big_1 as f32;                            // run-time cvtsi2ss: correct
    let d = (0x8000008000000001 as u64) as f32;    // u64 constant
    println(bits_1(a), " ", bits_1(b), " ", bits_1(c), " ", bits_1(g_1), " ", bits_1(d));
}

// ---- 002-u64-literal-global-float-sign
// A global f32/f64 initialized with an integer literal >= 2^63 gets a_2 negative value:
// the literal is converted as a_2 signed 64-bit number.
fn b64_2(x: f64) u64 { var t = x; let p = &t as *u64; return *p; }
var a_2: f64 = 18446744073709551615;    // 2^64 - 1: should be 2^64 = 0x43f0000000000000
var b_2: f64 = 9223372036854775808;     // 2^63: 0x43e0000000000000
var c_2: f32 = 12345678901234567890;
fn case_2() {
    let d: f64 = 18446744073709551615;  // the same literal in a_2 local: correct
    println(a_2 > 0.0, " ", b_2 > 0.0, " ", c_2 > 0.0, " ", d > 0.0);
    print_hex(b64_2(a_2)); print(" "); print_hex(b64_2(b_2)); print(" "); print_hex(b64_2(c_2 as f64)); print(" "); print_hex(b64_2(d)); println();
}

// ---- 003-global-initializer-untyped-const-eval
// Constant expressions in global initializers are evaluated as untyped signed 64-bit integers
// (and f64 doubles), not in the declared type. The same expressions in a_3 local are correct.
var a_3: u64 = 18446744073709551615 / 2;       // u64 division done as signed: -1 / 2 = 0
var b_3: u64 = 0xFFFFFFFFFFFFFFFF >> 60;       // arithmetic instead of logical shift
var c_3: i32 = (2147483647 + 1) / 2;           // no wrap to i32 before the division
var e_3: u32 = 0xFFFFFFFF * 0xFFFFFFFF / 3;    // no wrap to u32 before the division
var f_3: bool = (18446744073709551615 as u64) > 1;   // signed comparison
var k_3: u64 = (18446744073709551615 as u64) % 10;   // signed remainder
var g_3: u8 = ((200 as u8) + (100 as u8)) / 2;       // (200 + 100) wraps to 44 in u8; 44 / 2 = 22
var x_3: f64 = ((1.0 as f32) / (3.0 as f32)) as f64; // f32 division done in f64 precision
fn bits_3(v: f64) u64 { var t = v; let p = &t as *u64; return *p; }
fn case_3() {
    println(a_3, " ", b_3, " ", c_3, " ", e_3, " ", f_3, " ", k_3, " ", g_3, " ", bits_3(x_3));
    let a2: u64 = 18446744073709551615 / 2;
    let b2: u64 = 0xFFFFFFFFFFFFFFFF >> 60;
    let c2: i32 = (2147483647 + 1) / 2;
    let e2: u32 = 0xFFFFFFFF * 0xFFFFFFFF / 3;
    let f2: bool = (18446744073709551615 as u64) > 1;
    let k2: u64 = (18446744073709551615 as u64) % 10;
    let g2: u8 = ((200 as u8) + (100 as u8)) / 2;
    let x2: f64 = ((1.0 as f32) / (3.0 as f32)) as f64;
    println(a2, " ", b2, " ", c2, " ", e2, " ", f2, " ", k2, " ", g2, " ", bits_3(x2));
}

// ---- found by the docs review
fn dbl(x: i64) i64 { return x * 2; }
const DOUBLER = dbl;                      // a constant naming a function can be called

fn main() i64 {
    case_1();
    case_2();
    case_3();
    println(DOUBLER(21));
    var buf: [8]u8;
    buf[0] = 'o';
    buf[1] = 'k';
    println(&buf);                        // a byte array prints as text, like &buf[0]
    // out-of-range float -> integer: the folded result equals the run-time result
    var big = 1.0e300;
    var nan = 0.0;
    nan = nan / nan;
    println(1.0e300 as i64 == big as i64, " ", 1.0e300 as u64 == big as u64, " ", (0.0 / 0.0) as i64 == nan as i64,
            " ", -1.0e300 as i32 == -big as i32, " ", 1.0e19 as u64 == (big / 1.0e281) as u64);
    print_fixed(0.5, 40);                 // more digits than fit: clamped to 18, no overflow
    println("");
    return 0;
}
