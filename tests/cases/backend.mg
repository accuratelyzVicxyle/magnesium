// Stress test for the code generator: register pressure, stack arguments,
// fixed-register instructions, conversions, narrow integers, block copies.
import "std/math";

struct Big { a: [40]i64, tag: i64 }
struct Mid { x: i64, y: f64, z: [3]i32 }

fn many(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64, j: i64) i64 {
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j;
}

fn fmany(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, i: f64, j: f64, k: i64) f64 {
    return a - b + c - d + e - f + g - h + i - j + k as f64;
}

fn mixed(n: i64, x: f64, p: *i64, y: f32, m: u8) f64 {
    return n as f64 * x + *p as f64 + y as f64 - m as f64;
}

fn pressure(s: i64) i64 {
    // twenty values alive at once: more than there are registers
    let a = s + 1; let b = s * 2; let c = s - 3; let d = s ^ 4; let e = s | 5;
    let f = s & 6; let g = s << 2; let h = s >> 1; let i = a + b; let j = c * d;
    let k = e - f; let l = g + h; let m = i * 3; let n = j + 7; let o = k ^ l;
    let p = m - n; let q = o + a; let r = p * b; let t = q - c; let u = r + d;
    return a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p + q + r + t + u;
}

fn fpressure(s: f64) f64 {
    let a = s + 1.0; let b = s * 2.0; let c = s - 3.0; let d = s / 4.0; let e = a * b;
    let f = c + d; let g = e - f; let h = a / b; let i = c * d; let j = g + h;
    let k = i - j; let l = a + k; let m = b * l; let n = c - m; let o = d + n;
    let p = e * 0.5; let q = f + p; let r = g - q; let t = h * r; let u = i + t;
    return a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p + q + r + t + u;
}

fn divmod(a: i64, b: i64) i64 {
    let q = a / b;
    let r = a % b;
    return q * 1000 + r;
}

fn shifts(x: i64, n: i64) i64 {
    let l = x << n;
    let r = x >> n;
    let u = (x as u64 >> n as u64) as i64;
    return l ^ r ^ u ^ (n << x % 7);
}

fn fact(n: i64) f64 {
    if n <= 1 { return 1.0; }
    return n as f64 * fact(n - 1);   // a float kept alive across a call
}

fn fill_big(v: i64) Big {
    var b: Big;
    for i in 0..40 { b.a[i] = v * i; }
    b.tag = v;
    return b;
}

fn sum_big(b: Big) i64 {
    var s = b.tag;
    for i in 0..40 { s += b.a[i]; }
    return s;
}

fn make_mid(k: i64) Mid {
    return Mid { x: k, y: k as f64 / 2.0, z: [k as i32, (k * 2) as i32, (k * 3) as i32] };
}

fn collatz_max(limit: i64) i64 {
    var best = 0;
    var best_n = 0;
    for n in 1..limit {
        var x = n;
        var steps = 0;
        while x != 1 {
            if x % 2 == 0 { x /= 2; } else { x = 3 * x + 1; }
            steps += 1;
        }
        if steps > best { best = steps; best_n = n; }
    }
    return best_n * 1000 + best;
}

fn main() {
    // stack-passed arguments
    println(many(1, 2, 3, 4, 5, 6, 7, 8, 9, 10));
    print_fixed(fmany(1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5, 10.5, 100), 3);
    println("");
    var cell = 40;
    print_fixed(mixed(3, 1.25, &cell, 0.5, 2), 3);
    println("");

    // spilling
    println(pressure(11), " ", pressure(-1000003));
    print_fixed(fpressure(1.5), 6);
    println("");

    // division and shifts with every operand in a variable
    println(divmod(1000007, 97), " ", divmod(-1000007, 97), " ", divmod(1000007, -97), " ", divmod(-5, 3));
    println(shifts(0x1234, 5), " ", shifts(-99999, 13), " ", shifts(7, 63));
    var acc = 0;
    for i in 1..50 { acc += (1000000 / i) % (i + 3) + (acc >> (i % 5)); }
    println(acc);

    // signed division by powers of two rounds toward zero
    var xs: [6]i64 = [7, -7, 8, -8, 1, -1];
    for i in 0..6 { print(xs[i] / 2, " ", xs[i] % 2, " ", xs[i] / 8, " ", xs[i] % 8, "  "); }
    println("");
    var us: [3]u64 = [7, 1 << 63, 0xffff_ffff_ffff_ffff];
    for i in 0..3 { print(us[i] / 2, " ", us[i] % 16, " ", us[i] / 3, "  "); }
    println("");

    // narrow integers wrap at their own width
    var i8v: i8 = 120;
    var u8v: u8 = 250;
    var i16v: i16 = 32000;
    var u16v: u16 = 65000;
    var i32v: i32 = 2147483000;
    var u32v: u32 = 4294967000;
    for i in 0..3 {
        i8v += 10; u8v += 10; i16v += 1000; u16v += 1000; i32v += 1000; u32v += 1000;
    }
    println(i8v, " ", u8v, " ", i16v, " ", u16v, " ", i32v, " ", u32v);
    println(i8v * i8v, " ", u8v * u8v, " ", i32v / 7, " ", u32v % 1000, " ", -i16v, " ", ~u16v);
    println(i8v as i64 * 1000, " ", u8v as i16, " ", i32v as u8, " ", (u32v as i64 - 5) as i32, " ", i8v as u32);
    println(i32v < 0, " ", u32v > 1000, " ", i8v == -106, " ", (i16v >> 3), " ", (u16v << 5));

    // integer <-> float, including the unsigned 64-bit range
    let big: u64 = 18000000000000000000;
    let bf = big as f64;
    print_fixed(bf, 0);
    println(" ", bf as u64, " ", (bf / 3.0) as u64, " ", -7.9 as i64, " ", 7.9 as u8, " ", 3000000000.0 as u32);
    let small: f32 = 1.0 / 3.0;
    print_fixed(small as f64, 9);
    print(" ");
    print_fixed(small as f64 * 3.0, 9);
    print(" ");
    print_fixed((small * small) as f64, 9);
    println(" ", (small * 300.0) as i32);

    // float comparisons, including NaN
    let nan = 0.0 / (cell as f64 - 40.0);
    let one = 1.0;
    println(one < 2.0, " ", one <= 1.0, " ", one > 2.0, " ", one >= 1.0, " ", one == 1.0, " ", one != 1.0);
    println(nan < one, " ", nan <= one, " ", nan > one, " ", nan >= one, " ", nan == nan, " ", nan != nan);
    var hits = 0;
    if nan == nan { hits += 1; }
    if nan != nan { hits += 10; }
    if one < nan || one > nan { hits += 100; }
    if !(one < nan) && one == one { hits += 1000; }
    println(hits);
    print_fixed(fact(15), 0);
    print(" ");
    print_fixed(sqrt(2.0) * powi(1.5, 7) - floor(-2.5) + ceil(2.1), 6);
    println(" ", gcd(1071, 462));

    // block copies: 328 bytes (rep movs), 24 bytes (SSE), struct returns
    let b1 = fill_big(3);
    var b2 = b1;
    b2.a[39] = 1;
    println(sum_big(b1), " ", sum_big(b2), " ", sum_big(fill_big(-2)));
    let m = make_mid(9);
    var arr: [4]Mid;
    arr[2] = m;
    arr[3] = arr[2];
    arr[3].z[1] = -1;
    println(arr[2].x, " ", arr[2].z[1], " ", arr[3].z[1], " ", arr[3].z[2], " ", arr[0].x);
    print_fixed(arr[3].y, 2);
    println("");

    println(collatz_max(3000));
}
