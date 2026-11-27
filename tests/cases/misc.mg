import "std/math";

struct Rect { w: i32, h: i32 }
struct Config { name: *u8, size: Rect, weights: [3]f32, on: bool }

const ORIGIN = Rect { w: 0, h: 0 };
const UNIT = Rect { w: 1, h: 1 };
const KB = 1024;
const MB = KB * KB;
const BUF_LEN = 4 * sizeof(i64);
const RATIO: f32 = 0.5;

var config: Config = Config { name: "default", size: Rect { w: 640, h: 480 }, weights: [0.5, 1.5] };
var scratch: [BUF_LEN]u8;
var flags: [3]bool = [true, false, true];
var total: f64 = 0;
var handlers: [2]fn(i64) i64 = [twice, Rect.zero];

fn twice(x: i64) i64 { return x * 2; }
fn Rect.zero(x: i64) i64 { return 0; }
fn Rect.area(self: *Rect) i32 { return self.w * self.h; }

fn find(xs: *i64, n: i64, want: i64) i64 {
    for i in 0..n {
        if xs[i] == want { return i; }
    }
    return -1;
}

fn collatz(start: u64) i64 {
    var n = start;
    var steps = 0;
    loop {
        if n == 1 { return steps; }
        if n % 2 == 0 { n /= 2; } else { n = 3 * n + 1; }
        steps += 1;
    }
}

fn sign(x: i64) i64 {
    if x < 0 { return -1; } else if x > 0 { return 1; } else { return 0; }
}

fn nested() i64 {
    var hits = 0;
    for i in 0..10 {
        for j in 0..10 {
            if j > i { break; }
            if (i + j) % 3 != 0 { continue; }
            hits += 1;
        }
    }
    return hits;
}

fn forever() i64 {
    var n = 0;
    while true {
        n += 3;
        if n > 20 { return n; }
    }
}

fn main() i64 {
    // constants and globals
    var r = UNIT;
    r.w = 6;
    r.h = 7;
    println(r.area(), " ", UNIT.w, " ", ORIGIN.h);
    println(MB, " ", sizeof([BUF_LEN]u8), " ", RATIO);
    println(config.name, " ", config.size.area(), " ", config.weights[0], " ", config.weights[1], " ",
            config.weights[2], " ", config.on);
    println(flags[0], " ", flags[1], " ", flags[2]);
    scratch[31] = 9;
    total += 1.25;
    println(scratch[31], " ", total, " ", handlers[0](21), " ", handlers[1](21));

    // unsigned vs signed semantics
    let big: u64 = 0xffff_ffff_ffff_ffff;
    let neg: i64 = -1;
    println(big / 2, " ", neg / 2);
    println(big > 1, " ", neg > 1);
    let u: u32 = 0;
    println(u - 1);
    let i8v: i8 = 127;
    println((i8v + 1) as i32);
    println(big >> 60, " ", neg >> 60);
    println(0b1010, " ", 0o17);

    // f32 arithmetic stays single precision
    let third: f32 = 1.0 / 3.0;
    print_fixed(third as f64, 9);
    print(" ");
    print_fixed(1.0 / 3.0, 9);
    println("");
    println(sqrt(2.0) * sqrt(2.0), " ", floor(-2.5), " ", fmax(1.5, PI), " ", powi(2.0, 10), " ", abs(-9));

    // control flow
    var xs: [6]i64 = [4, 8, 15, 16, 23, 42];
    println(find(&xs, 6, 16), " ", find(&xs, 6, 5));
    println(collatz(27), " ", nested(), " ", forever());
    println(sign(-9), " ", sign(0), " ", sign(3));

    // shadowing and scopes
    let v = 1;
    {
        let v = v + 1;
        print(v, " ");
    }
    let v = v * 10;
    println(v);

    // escapes and chars
    println("tab\there \"quoted\" \x41\x42");
    let c: u8 = 'a';
    println(c == 'a', " ", c + 1 == 'b', " ", c, " ", '\\' as i64);

    // target constants fold at compile time
    if OS_MACOS || OS_LINUX { println("known os"); }
    return 3;
}
