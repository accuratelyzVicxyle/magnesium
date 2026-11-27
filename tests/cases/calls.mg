// Calling-convention and register-shuffling corner cases, checked against C.

struct Item { key: i32, weight: f64, tag: [3]u8 }
struct Pair { a: i64, b: i64 }

var items: [7]Item;
var bytes: [64]u8;
var counter: i64;

fn sub(a: i64, b: i64) i64 { return a - b; }
fn swap_args(a: i64, b: i64) i64 { return sub(b, a); }                 // rdi <-> rsi cycle
fn rotate3(a: i64, b: i64, c: i64) i64 { return mix3(c, a, b); }       // three-way cycle
fn mix3(a: i64, b: i64, c: i64) i64 { return a * 100 + b * 10 + c; }
fn fsub(a: f64, b: f64) f64 { return a - b; }
fn fswap(a: f64, b: f64) f64 { return fsub(b, a); }                    // xmm0 <-> xmm1 cycle
fn dup(a: i64) i64 { return mix3(a, a, a); }

fn eight(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64) i64 {
    // every parameter stays alive across calls, including the stack-passed ones
    let s1 = sub(a, h);
    let s2 = sub(b, g);
    let s3 = sub(c, f);
    let s4 = sub(d, e);
    return s1 * a + s2 * b + s3 * c + s4 * d + e + f + g + h;
}

fn apply(f: fn(i64, i64) i64, a: i64, b: i64) i64 { return f(b, a) + f(a, b) * 3; }

fn pick(which: i64) fn(i64, i64) i64 {
    if which == 0 { return sub; }
    return swap_args;
}

fn bump(by: i64) i64 {
    counter += by;
    return counter;
}

fn across_calls(x: f64, n: i64) f64 {
    // floats and integers that must survive calls
    var acc = x;
    var k = n;
    for i in 0..n {
        acc = acc * 1.5 + bump(i) as f64;
        k += bump(1) % 7;
    }
    return acc + k as f64;
}

fn make_pair(n: i64) Pair {
    if n == 0 { return Pair { a: 1, b: 1 }; }
    let p = make_pair(n - 1);
    return Pair { a: p.b, b: p.a + p.b };
}

fn byte_sum(p: *u8, n: i64) i64 {
    var s0: u8 = 0;
    var s1: u8 = 0;
    var s2: u8 = 0;
    var s3: u8 = 0;
    var s4: u8 = 0;
    var s5: u8 = 0;
    var i = 0;
    while i + 6 <= n {
        s0 += p[i]; s1 += p[i + 1]; s2 += p[i + 2]; s3 += p[i + 3]; s4 += p[i + 4]; s5 += p[i + 5];
        p[i] = s5; p[i + 5] = s0;
        i += 6;
    }
    return s0 as i64 + s1 as i64 * 3 + s2 as i64 * 5 + s3 as i64 * 7 + s4 as i64 * 11 + s5 as i64 * 13;
}

fn shifty(a: i64, b: i64, c: i64, d: i64) i64 {
    // the 4th argument arrives in rcx, which variable shifts also need
    let x = a << d;
    let y = b >> d;
    let z = (c << (d & 3)) >> (a & 3);
    return x ^ y ^ z ^ (d << a % 5);
}

fn weigh(limit: i32) f64 {
    var total = 0.0;
    for i in 0..7 {
        if items[i].key < limit && items[i].tag[1] != 0 || items[i].weight > 5.5 {
            total += items[i].weight * items[i].tag[2] as f64;
        }
    }
    return total;
}

fn main() {
    println(swap_args(10, 3), " ", rotate3(1, 2, 3), " ", dup(7));
    print_fixed(fswap(1.25, 10.0), 2);
    println("");
    println(eight(1, 2, 3, 4, 5, 6, 7, 8), " ", eight(-9, 8, -7, 6, -5, 4, -3, 2));
    println(apply(sub, 10, 4), " ", apply(pick(1), 10, 4), " ", pick(0)(9, 5));
    print_fixed(across_calls(2.0, 12), 4);
    println(" ", counter);
    let p = make_pair(40);
    println(p.a, " ", p.b);
    for i in 0..64 { bytes[i] = (i * 37 + 11) as u8; }
    println(byte_sum(&bytes, 64), " ", bytes[0], " ", bytes[5], " ", bytes[60], " ", bytes[63]);
    println(shifty(3, -1000, 77, 9), " ", shifty(-5, 123456789, 1, 62));
    for i in 0..7 {
        items[i] = Item { key: (i * 3 - 4) as i32, weight: i as f64 * 1.75, tag: [i as u8, (i % 3) as u8, (i + 1) as u8] };
    }
    print_fixed(weigh(9), 3);
    print(" ");
    print_fixed(weigh(0), 3);
    println(" ", sizeof(Item));
    var buf: [40]u8;
    mem_fill(&buf, 7, 40);
    mem_copy(&buf[3], &bytes[10], 20);
    var h = 0;
    for i in 0..40 { h = h * 31 + buf[i] as i64; }
    println(h);
}
