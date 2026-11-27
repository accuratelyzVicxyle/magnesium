// std/math - numeric helpers. `sqrt` is built into the compiler (one CPU instruction).

const PI = 3.14159265358979323846;
const EULER = 2.71828182845904523536;

fn abs(x: i64) i64 { if x < 0 { return -x; } return x; }
fn min(a: i64, b: i64) i64 { if a < b { return a; } return b; }
fn max(a: i64, b: i64) i64 { if a > b { return a; } return b; }

fn fabs(x: f64) f64 { if x < 0.0 { return -x; } return x; }
fn fmin(a: f64, b: f64) f64 { if a < b { return a; } return b; }
fn fmax(a: f64, b: f64) f64 { if a > b { return a; } return b; }

// Round toward zero / down / up. Exact for |x| < 2^63; larger values are already whole.
fn trunc(x: f64) f64 {
    if x >= 9.2e18 || x <= -9.2e18 || x != x { return x; }
    return x as i64 as f64;
}

fn floor(x: f64) f64 {
    let t = trunc(x);
    if t > x { return t - 1.0; }
    return t;
}

fn ceil(x: f64) f64 {
    let t = trunc(x);
    if t < x { return t + 1.0; }
    return t;
}

// x raised to a whole power, by repeated squaring.
fn powi(x: f64, n: i64) f64 {
    var result = 1.0;
    var base = x;
    var e = abs(n);
    while e > 0 {
        if e & 1 == 1 { result *= base; }
        base *= base;
        e >>= 1;
    }
    if n < 0 { return 1.0 / result; }
    return result;
}

// Greatest common divisor.
fn gcd(a: i64, b: i64) i64 {
    var x = abs(a);
    var y = abs(b);
    while y != 0 {
        let t = x % y;
        x = y;
        y = t;
    }
    return x;
}
