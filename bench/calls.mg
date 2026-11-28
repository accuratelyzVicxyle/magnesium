// Small-function-heavy code: every step of the loop goes through tiny helpers and methods
// that an optimizer is expected to inline.
const N = 60_000_000;

struct V2 { x: i64, y: i64 }

fn imin(a: i64, b: i64) i64 {
    if a < b { return a; }
    return b;
}

fn imax(a: i64, b: i64) i64 {
    if a > b { return a; }
    return b;
}

fn clamp(x: i64, lo: i64, hi: i64) i64 { return imin(imax(x, lo), hi); }

fn iabs(x: i64) i64 {
    if x < 0 { return -x; }
    return x;
}

fn sq(x: i64) i64 { return x * x; }
fn is_even(x: i64) bool { return x & 1 == 0; }
fn low_bits(x: u64, n: u64) i64 { return (x & ((1 << n) - 1)) as i64; }

fn rng_next(s: u64) u64 {
    var x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return x;
}

fn V2.dot(self: *V2, o: *V2) i64 { return self.x * o.x + self.y * o.y; }

fn V2.add_scaled(self: *V2, o: *V2, k: i64) {
    self.x = clamp(self.x + o.x * k, -1000, 1000);
    self.y = clamp(self.y + o.y * k, -1000, 1000);
}

fn V2.manhattan(self: *V2) i64 { return iabs(self.x) + iabs(self.y); }

fn main() {
    var rng: u64 = 88172645463325252;
    var v = V2 { x: 3, y: -7 };
    var w = V2 { x: -2, y: 5 };
    var acc = 0;
    for i in 0..N {
        rng = rng_next(rng);
        let a = low_bits(rng, 10) - 512;
        let b = low_bits(rng >> 10, 10) - 512;
        acc += clamp(a * 3, -700, 700) + iabs(b) - imin(a, b);
        if is_even(a) {
            v.add_scaled(&w, 1);
        } else {
            w.add_scaled(&v, -1);
        }
        acc += v.dot(&w) & 0xff;
        acc += sq(imax(a, b) & 15) + v.manhattan();
    }
    println(acc, " ", v.x, " ", v.y, " ", w.x, " ", w.y);
}
