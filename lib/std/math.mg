// std/math - numeric functions, written entirely in Magnesium (there is no libm underneath).
// `sqrt` is built into the compiler (one CPU instruction, correctly rounded).
//
// The elementary functions (exp, logs, trigonometry, pow, ...) are ports of the FreeBSD/musl
// versions of Sun's fdlibm, by way of the Rust `libm` crate, so they share fdlibm's error
// bounds: below 1 ulp for exp, ln, log1p, expm1, sin, cos, tan, asin, acos, atan, atan2, pow,
// cbrt and hypot. The very-large-argument reduction for sin/cos/tan (Payne-Hanek) is our own
// integer implementation. See docs/std/math.md for the measured errors.
//
// ====================================================
// Copyright (C) 1993, 2004 by Sun Microsystems, Inc. All rights reserved.
//
// Developed at SunSoft, a Sun Microsystems, Inc. business.
// Permission to use, copy, modify, and distribute this
// software is freely granted, provided that this notice
// is preserved.
// ====================================================
// exp2 table and method: Copyright (c) 2005 David Schultz <das@FreeBSD.ORG>, BSD 2-clause.

const PI = 3.14159265358979323846;
const EULER = 2.71828182845904523536;
const TAU = 6.28318530717958647693;
const LN2 = 0.69314718055994530942;
const LN10 = 2.30258509299404568402;
const SQRT2 = 1.41421356237309504880;

const F64_INF = 1.0e308 * 10.0;
const F64_NAN = F64_INF - F64_INF;
const F64_MAX = 1.7976931348623157e308;
const F64_MIN_POSITIVE = 2.2250738585072014e-308;     // smallest normal number
const F64_EPSILON = 2.220446049250313e-16;            // 2^-52

// ================================================================ integers

fn abs(x: i64) i64 { if x < 0 { return -x; } return x; }
fn min(a: i64, b: i64) i64 { if a < b { return a; } return b; }
fn max(a: i64, b: i64) i64 { if a > b { return a; } return b; }

// `x` limited to lo..=hi.
fn clamp(x: i64, lo: i64, hi: i64) i64 {
    if x < lo { return lo; }
    if x > hi { return hi; }
    return x;
}

// Greatest common divisor (never negative; gcd(0, 0) = 0).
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

// Least common multiple (never negative; 0 if either argument is 0). Wraps on overflow.
fn lcm(a: i64, b: i64) i64 {
    if a == 0 || b == 0 { return 0; }
    return abs(a / gcd(a, b) * b);
}

// Integer square root: the largest r with r*r <= n. Exact for every n >= 0; -1 if n < 0.
fn isqrt(n: i64) i64 {
    if n < 0 { return -1; }
    var r = sqrt(n as f64) as i64;      // within one of the answer
    while r > 0 && (r > 3037000499 || r * r > n) { r -= 1; }
    while r < 3037000499 && (r + 1) * (r + 1) <= n { r += 1; }
    return r;
}

// base raised to exp by repeated squaring, wrapping on overflow like all integer arithmetic.
// A negative exponent gives 0, except for bases 1 and -1.
fn ipow(base: i64, exp: i64) i64 {
    if exp < 0 {
        if base == 1 { return 1; }
        if base == -1 {
            if exp & 1 == 0 { return 1; }
            return -1;
        }
        return 0;
    }
    var result = 1;
    var b = base;
    var e = exp;
    while e > 0 {
        if e & 1 == 1 { result *= b; }
        b *= b;
        e >>= 1;
    }
    return result;
}

// ================================================================ float bits and classification

// The IEEE-754 bit pattern of x, and back.
fn f64_bits(x: f64) u64 { return *(&x as *u64); }
fn f64_from_bits(b: u64) f64 { return *(&b as *f64); }

fn is_nan(x: f64) bool { return x != x; }
fn is_inf(x: f64) bool { return f64_bits(x) & 0x7fffffffffffffff == 0x7ff0000000000000; }
fn is_finite(x: f64) bool { return f64_bits(x) & 0x7ff0000000000000 != 0x7ff0000000000000; }
// True for negative numbers, -0.0, -inf and NaNs with the sign bit set.
fn signbit(x: f64) bool { return f64_bits(x) >> 63 != 0; }

// |x| with the sign of s.
fn copysign(x: f64, s: f64) f64 {
    return f64_from_bits((f64_bits(x) & 0x7fffffffffffffff) | (f64_bits(s) & 0x8000000000000000));
}

// |x|; also clears the sign of -0.0 (adding +0.0 turns -0.0 into +0.0 and leaves the rest alone).
fn fabs(x: f64) f64 { if x < 0.0 { return -x; } return x + 0.0; }
fn fmin(a: f64, b: f64) f64 { if a < b { return a; } return b; }
fn fmax(a: f64, b: f64) f64 { if a > b { return a; } return b; }

// `x` limited to lo..=hi (a NaN x stays NaN).
fn fclamp(x: f64, lo: f64, hi: f64) f64 {
    if x < lo { return lo; }
    if x > hi { return hi; }
    return x;
}

// ================================================================ rounding and remainders

// Round toward zero / down / up. Exact for every input; NaN and infinities pass through.
fn trunc(x: f64) f64 {
    if x >= 9.2e18 || x <= -9.2e18 || x != x { return x; }   // already whole (or NaN)
    let t = x as i64 as f64;
    if t == 0.0 { return x * 0.0; }      // keeps the sign: trunc(-0.5) = -0.0
    return t;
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

// Round to the nearest whole number, halfway cases away from zero (like C's round).
fn round(x: f64) f64 {
    let toint = 4503599627370496.0;     // 2^52
    let u = f64_bits(x);
    let e = (u >> 52) & 0x7ff;
    if e >= 0x3ff + 52 { return x; }
    var a = x;
    if u >> 63 != 0 { a = -x; }
    if e < 0x3ff - 1 { return x * 0.0; }     // |x| < 0.5: +-0
    var y = a + toint - toint - a;
    if y > 0.5 { y = y + a - 1.0; }
    else if y <= -0.5 { y = y + a + 1.0; }
    else { y = y + a; }
    if u >> 63 != 0 { return -y; }
    return y;
}

// x - n*y for the whole n that truncates x/y (like C's fmod). Exact; NaN if y is 0.
fn fmod(x: f64, y: f64) f64 {
    var ux = f64_bits(x);
    var uy = f64_bits(y);
    var ex = ((ux >> 52) & 0x7ff) as i64;
    var ey = ((uy >> 52) & 0x7ff) as i64;
    let sx = ux >> 63;
    if uy << 1 == 0 || y != y || ex == 0x7ff { return (x * y) / (x * y); }
    if ux << 1 <= uy << 1 {
        if ux << 1 == uy << 1 { return 0.0 * x; }
        return x;
    }
    // normalize both to integer significands
    if ex == 0 {
        var i = ux << 12;
        while i >> 63 == 0 { ex -= 1; i <<= 1; }
        ux <<= (-ex + 1) as u64;
    } else {
        ux &= 0x000fffffffffffff;
        ux |= 0x0010000000000000;
    }
    if ey == 0 {
        var i = uy << 12;
        while i >> 63 == 0 { ey -= 1; i <<= 1; }
        uy <<= (-ey + 1) as u64;
    } else {
        uy &= 0x000fffffffffffff;
        uy |= 0x0010000000000000;
    }
    // (ux * 2^(ex-ey)) mod uy, 11 bits at a time (both are below 2^53)
    ux %= uy;
    while ex > ey && ux != 0 {
        var step = ex - ey;
        if step > 11 { step = 11; }
        ux = (ux << step as u64) % uy;
        ex -= step;
    }
    if ux == 0 { return 0.0 * x; }
    ex = ey;
    while ux >> 52 == 0 { ux <<= 1; ex -= 1; }
    if ex > 0 {
        ux -= 0x0010000000000000;
        ux |= (ex as u64) << 52;
    } else {
        ux >>= (-ex + 1) as u64;
    }
    ux |= sx << 63;
    return f64_from_bits(ux);
}

// x * 2^n, computed exactly when the result is representable.
fn ldexp(x: f64, n_in: i64) f64 {
    var y = x;
    var n = n_in;
    if n > 1023 {
        y *= 8.98846567431158e+307;      // 2^1023
        n -= 1023;
        if n > 1023 {
            y *= 8.98846567431158e+307;
            n -= 1023;
            if n > 1023 { n = 1023; }
        }
    } else if n < -1022 {
        // keep the final step below -53 so the subnormal result is rounded only once
        y *= 2.004168360008973e-292;     // 2^-969
        n += 969;
        if n < -1022 {
            y *= 2.004168360008973e-292;
            n += 969;
            if n < -1022 { n = -1022; }
        }
    }
    return y * f64_from_bits(((0x3ff + n) as u64) << 52);
}

// Split x into m * 2^e with 0.5 <= |m| < 1 (m = x and e = 0 for 0, inf and NaN).
fn frexp(x: f64, e: *i64) f64 {
    var u = f64_bits(x);
    let ee = ((u >> 52) & 0x7ff) as i64;
    if ee == 0 {
        if x == 0.0 { *e = 0; return x; }
        let m = frexp(x * 1.8446744073709552e+19, e);     // 2^64
        *e = *e - 64;
        return m;
    }
    if ee == 0x7ff { *e = 0; return x; }
    *e = ee - 0x3fe;
    u &= 0x800fffffffffffff;
    u |= 0x3fe0000000000000;
    return f64_from_bits(u);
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

// ================================================================ exponentials

const MATH_LN2_HI = 6.93147180369123816490e-01;     // 0x3fe62e42 fee00000
const MATH_LN2_LO = 1.90821492927058770002e-10;     // 0x3dea39ef 35793c76
const MATH_INVLN2 = 1.44269504088896338700e+00;     // 0x3ff71547 652b82fe
const MATH_EXP_P1 = 1.66666666666666019037e-01;
const MATH_EXP_P2 = -2.77777777770155933842e-03;
const MATH_EXP_P3 = 6.61375632143793436117e-05;
const MATH_EXP_P4 = -1.65339022054652515390e-06;
const MATH_EXP_P5 = 4.13813679705723846039e-08;

// e^x. Reduce x = k*ln2 + r with |r| <= ln2/2, then a rational approximation of e^r.
fn exp(x_in: f64) f64 {
    var x = x_in;
    let ux = f64_bits(x);
    let hx = (ux >> 32) & 0x7fffffff;
    let sign = (ux >> 63) as i64;
    if hx >= 0x4086232b {                    // |x| >= 708.39 or NaN
        if x != x { return x; }
        if x > 709.782712893383973096 { return x * 8.98846567431158e+307; }   // overflow
        if x < -745.13321910194110842 { return 0.0; }                          // underflow
    }
    var hi = 0.0;
    var lo = 0.0;
    var k = 0;
    if hx > 0x3fd62e42 {                     // |x| > ln2/2
        if hx >= 0x3ff0a2b2 {                // |x| >= 1.5 ln2
            if sign == 0 { k = (MATH_INVLN2 * x + 0.5) as i64; }
            else { k = (MATH_INVLN2 * x - 0.5) as i64; }
        } else {
            k = 1 - sign - sign;
        }
        hi = x - k as f64 * MATH_LN2_HI;     // exact
        lo = k as f64 * MATH_LN2_LO;
        x = hi - lo;
    } else if hx > 0x3e300000 {              // |x| > 2^-28
        hi = x;
    } else {
        return 1.0 + x;
    }
    let xx = x * x;
    let c = x - xx * (MATH_EXP_P1 + xx * (MATH_EXP_P2 + xx * (MATH_EXP_P3 + xx * (MATH_EXP_P4 + xx * MATH_EXP_P5))));
    let y = 1.0 + (x * c / (2.0 - c) - lo + hi);
    if k == 0 { return y; }
    return ldexp(y, k);
}

// exp2t[i] and eps[i] interleaved: exp2t[i] = 2^(i/256 - 1/2 + eps[i]) to 2^-64.
var MATH_EXP2_TBL: [512]u64 = [
    0x3fe6a09e667f3d5d, 0x3d39880000000000, 0x3fe6b052fa751744, 0x3cd8000000000000,
    0x3fe6c012750bd9fe, 0xbd28780000000000, 0x3fe6cfdcddd476bf, 0x3d1ec00000000000,
    0x3fe6dfb23c651a29, 0xbcd8000000000000, 0x3fe6ef9298593ae3, 0xbcbc000000000000,
    0x3fe6ff7df9519386, 0xbd2fd80000000000, 0x3fe70f7466f42da3, 0xbd2c880000000000,
    0x3fe71f75e8ec5fc3, 0x3d13c00000000000, 0x3fe72f8286eacf05, 0xbd38300000000000,
    0x3fe73f9a48a58152, 0xbd00c00000000000, 0x3fe74fbd35d7ccfc, 0x3d2f880000000000,
    0x3fe75feb564267f1, 0x3d03e00000000000, 0x3fe77024b1ab6d48, 0xbd27d00000000000,
    0x3fe780694fde5d38, 0xbcdd000000000000, 0x3fe790b938ac1d00, 0x3ce3000000000000,
    0x3fe7a11473eb0178, 0xbced000000000000, 0x3fe7b17b0976d060, 0x3d20400000000000,
    0x3fe7c1ed0130c133, 0x3ca0000000000000, 0x3fe7d26a62ff8636, 0xbd26900000000000,
    0x3fe7e2f336cf4e3b, 0xbd02e00000000000, 0x3fe7f3878491c3e8, 0xbd24580000000000,
    0x3fe80427543e1b4e, 0x3d33000000000000, 0x3fe814d2add1071a, 0x3d0f000000000000,
    0x3fe82589994ccd7e, 0xbd21c00000000000, 0x3fe8364c1eb942d0, 0x3d29d00000000000,
    0x3fe8471a4623cab5, 0x3d47100000000000, 0x3fe857f4179f5bbc, 0x3d22600000000000,
    0x3fe868d99b4491af, 0xbd32c40000000000, 0x3fe879cad931a395, 0xbd23000000000000,
    0x3fe88ac7d98a65b8, 0xbd2a800000000000, 0x3fe89bd0a4785800, 0xbced000000000000,
    0x3fe8ace5422aa223, 0x3d33280000000000, 0x3fe8be05bad619fa, 0x3d42b40000000000,
    0x3fe8cf3216b54383, 0xbd2ed00000000000, 0x3fe8e06a5e08664c, 0xbd20500000000000,
    0x3fe8f1ae99157807, 0x3d28280000000000, 0x3fe902fed0282c0e, 0xbd1cb00000000000,
    0x3fe9145b0b91ff96, 0xbd05e00000000000, 0x3fe925c353aa2ff9, 0x3cf5400000000000,
    0x3fe93737b0cdc64a, 0x3d17200000000000, 0x3fe948b82b5f98ae, 0xbd09000000000000,
    0x3fe95a44cbc852cb, 0x3d25680000000000, 0x3fe96bdd9a766f21, 0xbd36d00000000000,
    0x3fe97d829fde4e2a, 0xbd01000000000000, 0x3fe98f33e47a23a3, 0x3d2d000000000000,
    0x3fe9a0f170ca0604, 0xbd38a40000000000, 0x3fe9b2bb4d53ff89, 0x3d355c0000000000,
    0x3fe9c49182a3f15b, 0x3d26b80000000000, 0x3fe9d674194bb8c5, 0xbcec000000000000,
    0x3fe9e86319e3238e, 0x3d17d00000000000, 0x3fe9fa5e8d07f302, 0x3d16400000000000,
    0x3fea0c667b5de54d, 0xbcf5000000000000, 0x3fea1e7aed8eb8f6, 0x3d09e00000000000,
    0x3fea309bec4a2e27, 0x3d2ad80000000000, 0x3fea42c980460a5d, 0xbd1af00000000000,
    0x3fea5503b23e259b, 0x3d0b600000000000, 0x3fea674a8af46213, 0x3d38880000000000,
    0x3fea799e1330b3a7, 0x3d11200000000000, 0x3fea8bfe53c12e8d, 0x3d06c00000000000,
    0x3fea9e6b5579fcd2, 0xbd29b80000000000, 0x3feab0e521356fb8, 0x3d2b700000000000,
    0x3feac36bbfd3f381, 0x3cd9000000000000, 0x3fead5ff3a3c2780, 0x3ce4000000000000,
    0x3feae89f995ad2a3, 0xbd2c900000000000, 0x3feafb4ce622f367, 0x3d16500000000000,
    0x3feb0e07298db790, 0x3d2fd40000000000, 0x3feb20ce6c9a89a9, 0x3d12700000000000,
    0x3feb33a2b84f1a4b, 0x3d4d470000000000, 0x3feb468415b747e7, 0xbd38380000000000,
    0x3feb59728de5593a, 0x3c98000000000000, 0x3feb6c6e29f1c56a, 0x3d0ad00000000000,
    0x3feb7f76f2fb5e50, 0x3cde800000000000, 0x3feb928cf22749b2, 0xbd04c00000000000,
    0x3feba5b030a10603, 0xbd0d700000000000, 0x3febb8e0b79a6f66, 0x3d0d900000000000,
    0x3febcc1e904bc1ff, 0x3d02a00000000000, 0x3febdf69c3f3a16f, 0xbd1f780000000000,
    0x3febf2c25bd71db8, 0xbd10a00000000000, 0x3fec06286141b2e9, 0xbd11400000000000,
    0x3fec199bdd8552e0, 0x3d0be00000000000, 0x3fec2d1cd9fa64ee, 0xbd09400000000000,
    0x3fec40ab5fffd02f, 0xbd0ed00000000000, 0x3fec544778fafd15, 0x3d39660000000000,
    0x3fec67f12e57d0cb, 0xbd1a100000000000, 0x3fec7ba88988c1b6, 0xbd58458000000000,
    0x3fec8f6d9406e733, 0xbd1a480000000000, 0x3feca3405751c4df, 0x3ccb000000000000,
    0x3fecb720dcef9094, 0x3d01400000000000, 0x3feccb0f2e6d1689, 0x3cf0200000000000,
    0x3fecdf0b555dc412, 0x3cf3600000000000, 0x3fecf3155b5bab3b, 0xbd06900000000000,
    0x3fed072d4a0789bc, 0x3d09a00000000000, 0x3fed1b532b08c8fa, 0xbd15e00000000000,
    0x3fed2f87080d8a85, 0x3d1d280000000000, 0x3fed43c8eacaa203, 0x3d01a00000000000,
    0x3fed5818dcfba491, 0x3cdf000000000000, 0x3fed6c76e862e6a1, 0xbd03a00000000000,
    0x3fed80e316c9834e, 0xbd0cd80000000000, 0x3fed955d71ff6090, 0x3cf4c00000000000,
    0x3feda9e603db32ae, 0x3cff900000000000, 0x3fedbe7cd63a8325, 0x3ce9800000000000,
    0x3fedd321f301b445, 0xbcf5200000000000, 0x3fede7d5641c05bf, 0xbd1d700000000000,
    0x3fedfc97337b9aec, 0xbd16140000000000, 0x3fee11676b197d5e, 0x3d0b480000000000,
    0x3fee264614f5a3e7, 0x3d40ce0000000000, 0x3fee3b333b16ee5c, 0x3d0c680000000000,
    0x3fee502ee78b3fb4, 0xbd09300000000000, 0x3fee653924676d68, 0xbce5000000000000,
    0x3fee7a51fbc74c44, 0xbd07f80000000000, 0x3fee8f7977cdb726, 0xbcf3700000000000,
    0x3feea4afa2a490e8, 0x3ce5d00000000000, 0x3feeb9f4867ccae4, 0x3d161a0000000000,
    0x3feecf482d8e680d, 0x3cf5500000000000, 0x3feee4aaa2188514, 0x3cc6400000000000,
    0x3feefa1bee615a13, 0xbcee800000000000, 0x3fef0f9c1cb64106, 0xbcfa880000000000,
    0x3fef252b376bb963, 0xbd2c900000000000, 0x3fef3ac948dd7275, 0x3caa000000000000,
    0x3fef50765b6e4524, 0xbcf4f00000000000, 0x3fef6632798844fd, 0x3cca800000000000,
    0x3fef7bfdad9cbe38, 0x3cfabc0000000000, 0x3fef91d802243c82, 0xbcd4600000000000,
    0x3fefa7c1819e908e, 0xbd0b0c0000000000, 0x3fefbdba3692d511, 0xbcc0e00000000000,
    0x3fefd3c22b8f7194, 0xbd10de8000000000, 0x3fefe9d96b2a23ee, 0x3cee430000000000,
    0x3ff0000000000000, 0x0000000000000000, 0x3ff00b1afa5abcbe, 0xbcb3400000000000,
    0x3ff0163da9fb3303, 0xbd12170000000000, 0x3ff02168143b0282, 0x3cba400000000000,
    0x3ff02c9a3e77806c, 0x3cef980000000000, 0x3ff037d42e11bbca, 0xbcc7400000000000,
    0x3ff04315e86e7f89, 0x3cd8300000000000, 0x3ff04e5f72f65467, 0xbd1a3f0000000000,
    0x3ff059b0d315855a, 0xbd02840000000000, 0x3ff0650a0e3c1f95, 0x3cf1600000000000,
    0x3ff0706b29ddf71a, 0x3d15240000000000, 0x3ff07bd42b72a82d, 0xbce9a00000000000,
    0x3ff0874518759bd0, 0x3ce6400000000000, 0x3ff092bdf66607c8, 0xbd00780000000000,
    0x3ff09e3ecac6f383, 0xbc98000000000000, 0x3ff0a9c79b1f3930, 0x3cffa00000000000,
    0x3ff0b5586cf988fc, 0xbcfac80000000000, 0x3ff0c0f145e46c8a, 0x3cd9c00000000000,
    0x3ff0cc922b724816, 0x3d05200000000000, 0x3ff0d83b23395dd8, 0xbcfad00000000000,
    0x3ff0e3ec32d3d1f3, 0x3d1bac0000000000, 0x3ff0efa55fdfa9a6, 0xbd04e80000000000,
    0x3ff0fb66affed2f0, 0xbd0d300000000000, 0x3ff1073028d7234b, 0x3cf1500000000000,
    0x3ff11301d0125b5b, 0x3cec000000000000, 0x3ff11edbab5e2af9, 0x3d16bc0000000000,
    0x3ff12abdc06c31d5, 0x3ce8400000000000, 0x3ff136a814f2047d, 0xbd0ed00000000000,
    0x3ff1429aaea92de9, 0x3ce8e00000000000, 0x3ff14e95934f3138, 0x3ceb400000000000,
    0x3ff15a98c8a58e71, 0x3d05300000000000, 0x3ff166a45471c3df, 0x3d03380000000000,
    0x3ff172b83c7d5211, 0x3d28d40000000000, 0x3ff17ed48695bb9f, 0xbd05d00000000000,
    0x3ff18af9388c8d93, 0xbd1c880000000000, 0x3ff1972658375d66, 0x3d11f00000000000,
    0x3ff1a35beb6fcba7, 0x3d10480000000000, 0x3ff1af99f81387e3, 0xbd47390000000000,
    0x3ff1bbe084045d54, 0x3d24e40000000000, 0x3ff1c82f95281c43, 0xbd0a200000000000,
    0x3ff1d4873168b9b2, 0x3ce3800000000000, 0x3ff1e0e75eb44031, 0x3ceac00000000000,
    0x3ff1ed5022fcd938, 0x3d01900000000000, 0x3ff1f9c18438cdf7, 0xbd1b780000000000,
    0x3ff2063b88628d8f, 0x3d2d940000000000, 0x3ff212be3578a81e, 0x3cd8000000000000,
    0x3ff21f49917ddd41, 0x3d2b340000000000, 0x3ff22bdda2791323, 0x3d19f80000000000,
    0x3ff2387a6e7561e7, 0xbd19c80000000000, 0x3ff2451ffb821427, 0x3d02300000000000,
    0x3ff251ce4fb2a602, 0xbd13480000000000, 0x3ff25e85711eceb0, 0x3d12700000000000,
    0x3ff26b4565e27d16, 0x3d11d00000000000, 0x3ff2780e341de00f, 0x3d31ee0000000000,
    0x3ff284dfe1f5633e, 0xbd14c00000000000, 0x3ff291ba7591bb30, 0xbd13d80000000000,
    0x3ff29e9df51fdf09, 0x3d08b00000000000, 0x3ff2ab8a66d10e9b, 0xbd227c0000000000,
    0x3ff2b87fd0dada3a, 0x3d2a340000000000, 0x3ff2c57e39771af9, 0xbd10800000000000,
    0x3ff2d285a6e402d9, 0xbd0ed00000000000, 0x3ff2df961f641579, 0xbcf4200000000000,
    0x3ff2ecafa93e2ecf, 0xbd24980000000000, 0x3ff2f9d24abd8822, 0xbd16300000000000,
    0x3ff306fe0a31b625, 0xbd32360000000000, 0x3ff31432edeea50b, 0xbd70df8000000000,
    0x3ff32170fc4cd7b8, 0xbd22480000000000, 0x3ff32eb83ba8e9a2, 0xbd25980000000000,
    0x3ff33c08b2641766, 0x3d1ed00000000000, 0x3ff3496266e3fa27, 0xbcdc000000000000,
    0x3ff356c55f929f0f, 0xbd30d80000000000, 0x3ff36431a2de88b9, 0x3d22c80000000000,
    0x3ff371a7373aaa39, 0x3d20600000000000, 0x3ff37f26231e74fe, 0xbd16600000000000,
    0x3ff38cae6d05d838, 0xbd0ae00000000000, 0x3ff39a401b713ec3, 0xbd44720000000000,
    0x3ff3a7db34e5a020, 0x3d08200000000000, 0x3ff3b57fbfec6e95, 0x3d3e800000000000,
    0x3ff3c32dc313a8f2, 0x3cef800000000000, 0x3ff3d0e544ede122, 0xbd17a00000000000,
    0x3ff3dea64c1234bb, 0x3d26300000000000, 0x3ff3ec70df1c4ecc, 0xbd48a60000000000,
    0x3ff3fa4504ac7e8c, 0xbd3cdc0000000000, 0x3ff40822c367a0bb, 0x3d25b80000000000,
    0x3ff4160a21f72e95, 0x3d1ec00000000000, 0x3ff423fb27094646, 0xbd13600000000000,
    0x3ff431f5d950a920, 0x3d23980000000000, 0x3ff43ffa3f84b9eb, 0x3cfa000000000000,
    0x3ff44e0860618919, 0xbcf6c00000000000, 0x3ff45c2042a7d201, 0xbd0bc00000000000,
    0x3ff46a41ed1d0016, 0xbd12800000000000, 0x3ff4786d668b3326, 0x3d30e00000000000,
    0x3ff486a2b5c13c00, 0xbd2d400000000000, 0x3ff494e1e192af04, 0x3d0c200000000000,
    0x3ff4a32af0d7d372, 0xbd1e500000000000, 0x3ff4b17dea6db801, 0x3d07800000000000,
    0x3ff4bfdad53629e1, 0xbd13800000000000, 0x3ff4ce41b817c132, 0x3d00800000000000,
    0x3ff4dcb299fddddb, 0x3d2c700000000000, 0x3ff4eb2d81d8ab96, 0xbd1ce00000000000,
    0x3ff4f9b2769d2d02, 0x3d19200000000000, 0x3ff508417f4531c1, 0xbd08c00000000000,
    0x3ff516daa2cf662a, 0xbcfa000000000000, 0x3ff5257de83f51ea, 0x3d4a080000000000,
    0x3ff5342b569d4eda, 0xbd26d80000000000, 0x3ff542e2f4f6ac1a, 0xbd32440000000000,
    0x3ff551a4ca5d94db, 0x3d483c0000000000, 0x3ff56070dde9116b, 0x3d24b00000000000,
    0x3ff56f4736b529de, 0x3d415a0000000000, 0x3ff57e27dbe2c40e, 0xbd29e00000000000,
    0x3ff58d12d497c76f, 0xbd23080000000000, 0x3ff59c0827ff0b4c, 0x3d4dec0000000000,
    0x3ff5ab07dd485427, 0xbcc4000000000000, 0x3ff5ba11fba87af4, 0x3d30080000000000,
    0x3ff5c9268a59460b, 0xbd26c80000000000, 0x3ff5d84590998e3f, 0x3d469a0000000000,
    0x3ff5e76f15ad20e1, 0xbd1b400000000000, 0x3ff5f6a320dcebca, 0x3d17700000000000,
    0x3ff605e1b976dcb8, 0x3d26f80000000000, 0x3ff6152ae6cdf715, 0x3d01000000000000,
    0x3ff6247eb03a5531, 0xbd15d00000000000, 0x3ff633dd1d1929b5, 0xbd12d00000000000,
    0x3ff6434634ccc313, 0xbcea800000000000, 0x3ff652b9febc8efa, 0xbd28600000000000,
    0x3ff6623882553397, 0x3d71fe0000000000, 0x3ff671c1c708328e, 0xbd37200000000000,
    0x3ff68155d44ca97e, 0x3ce6800000000000, 0x3ff690f4b19e9471, 0xbd29780000000000,
];

// 2^x, by table lookup (x = k + i/256 + z) and a degree-5 polynomial in z.
fn exp2(x_in: f64) f64 {
    let x = x_in;
    let ui = f64_bits(x);
    let ix = (ui >> 32) & 0x7fffffff;
    if ix >= 0x408ff000 {                    // |x| >= 1022 or NaN
        if ix >= 0x40900000 && ui >> 63 == 0 { return x * 8.98846567431158e+307; }   // x >= 1024 or NaN
        if ix >= 0x7ff00000 { return -1.0 / x; }    // -inf or -NaN
        if ui >> 63 != 0 && x <= -1075.0 { return 0.0; }
    } else if ix < 0x3c900000 {              // |x| < 2^-54
        return 1.0 + x;
    }
    let redux = 26388279066624.0;            // 0x1.8p52 / 256
    let ur = f64_bits(x + redux);
    var i0 = (ur as u32) + 128;
    let ku = i0 / 256 * 256;
    let ki = ((ku as i32) >> 8) as i64;
    i0 = i0 % 256;
    let uf = f64_from_bits(ur) - redux;
    var z = x - uf;
    let t = f64_from_bits(MATH_EXP2_TBL[2 * i0]);
    z -= f64_from_bits(MATH_EXP2_TBL[2 * i0 + 1]);
    let r = t + t * z * (0.6931471805599453 + z * (0.2402265069591 + z * (0.0555041086648214
            + z * (0.009618129842126066 + z * 0.0013333559164630223))));
    return ldexp(r, ki);
}

const MATH_EXPM1_Q1 = -3.33333333333331316428e-02;
const MATH_EXPM1_Q2 = 1.58730158725481460165e-03;
const MATH_EXPM1_Q3 = -7.93650757867487942473e-05;
const MATH_EXPM1_Q4 = 4.00821782732936239552e-06;
const MATH_EXPM1_Q5 = -2.01099218183624371326e-07;

// e^x - 1, accurate also when x is near 0.
fn expm1(x_in: f64) f64 {
    var x = x_in;
    let ui = f64_bits(x);
    let hx = (ui >> 32) & 0x7fffffff;
    let sign = (ui >> 63) != 0;
    if hx >= 0x4043687a {                    // |x| >= 56 ln2 or NaN
        if x != x { return x; }
        if sign { return -1.0; }
        if x > 7.09782712893383973096e+02 { return x * 8.98846567431158e+307; }
    }
    var hi = 0.0;
    var lo = 0.0;
    var k = 0;
    var c = 0.0;
    if hx > 0x3fd62e42 {                     // |x| > ln2/2
        if hx < 0x3ff0a2b2 {                 // |x| < 1.5 ln2
            if !sign {
                hi = x - MATH_LN2_HI;
                lo = MATH_LN2_LO;
                k = 1;
            } else {
                hi = x + MATH_LN2_HI;
                lo = -MATH_LN2_LO;
                k = -1;
            }
        } else {
            if sign { k = (MATH_INVLN2 * x - 0.5) as i64; } else { k = (MATH_INVLN2 * x + 0.5) as i64; }
            let t = k as f64;
            hi = x - t * MATH_LN2_HI;
            lo = t * MATH_LN2_LO;
        }
        x = hi - lo;
        c = (hi - x) - lo;
    } else if hx < 0x3c900000 {              // |x| < 2^-54
        return x;
    }
    let hfx = 0.5 * x;
    let hxs = x * hfx;
    let r1 = 1.0 + hxs * (MATH_EXPM1_Q1 + hxs * (MATH_EXPM1_Q2 + hxs * (MATH_EXPM1_Q3
             + hxs * (MATH_EXPM1_Q4 + hxs * MATH_EXPM1_Q5))));
    let t = 3.0 - r1 * hfx;
    var e = hxs * ((r1 - t) / (6.0 - x * t));
    if k == 0 { return x - (x * e - hxs); }
    e = x * (e - c) - c;
    e -= hxs;
    if k == -1 { return 0.5 * (x - e) - 0.5; }
    if k == 1 {
        if x < -0.25 { return -2.0 * (e - (x + 0.5)); }
        return 1.0 + 2.0 * (x - e);
    }
    let twopk = f64_from_bits(((0x3ff + k) as u64) << 52);
    if k < 0 || k > 56 {
        var y = x - e + 1.0;
        if k == 1024 { y = y * 2.0 * 8.98846567431158e+307; } else { y = y * twopk; }
        return y - 1.0;
    }
    let uf = f64_from_bits(((0x3ff - k) as u64) << 52);
    if k < 20 { return (x - e + (1.0 - uf)) * twopk; }
    return (x - (e + uf) + 1.0) * twopk;
}

// ================================================================ logarithms

const MATH_LG1 = 6.666666666666735130e-01;
const MATH_LG2 = 3.999999999940941908e-01;
const MATH_LG3 = 2.857142874366239149e-01;
const MATH_LG4 = 2.222219843214978396e-01;
const MATH_LG5 = 1.818357216161805012e-01;
const MATH_LG6 = 1.531383769920937332e-01;
const MATH_LG7 = 1.479819860511658591e-01;

// Shared by ln, log2, log10: for positive finite normal x (not 1), stores k and f with
// x = 2^k * (1+f), sqrt(2)/2 < 1+f < sqrt(2), and returns R with
// log(1+f) = f - hfsq + s*(hfsq+R), s = f/(2+f), hfsq = f*f/2.
fn math_log_reduce(x_in: f64, kp: *i64, fp: *f64) f64 {
    var x = x_in;
    var ui = f64_bits(x);
    var hx = ui >> 32;
    var k = 0;
    if hx < 0x00100000 {                     // subnormal: scale up
        k = -54;
        x *= 1.8014398509481984e+16;         // 2^54
        ui = f64_bits(x);
        hx = ui >> 32;
    }
    hx += 0x3ff00000 - 0x3fe6a09e;
    k += (hx >> 20) as i64 - 0x3ff;
    hx = (hx & 0x000fffff) + 0x3fe6a09e;
    ui = (hx << 32) | (ui & 0xffffffff);
    let f = f64_from_bits(ui) - 1.0;
    let s = f / (2.0 + f);
    let z = s * s;
    let w = z * z;
    let t1 = w * (MATH_LG2 + w * (MATH_LG4 + w * MATH_LG6));
    let t2 = z * (MATH_LG1 + w * (MATH_LG3 + w * (MATH_LG5 + w * MATH_LG7)));
    *kp = k;
    *fp = f;
    return t2 + t1;
}

// Special cases shared by the logarithms. Returns true and stores the result if x is
// 0, negative, inf, NaN or 1.
fn math_log_special(x: f64, out: *f64) bool {
    let ui = f64_bits(x);
    if ui << 1 == 0 { *out = -1.0 / (x * x); return true; }        // log(+-0) = -inf
    if ui >> 63 != 0 { *out = (x - x) / 0.0; return true; }         // log(negative) = NaN
    if ui >= 0x7ff0000000000000 { *out = x; return true; }          // inf, NaN
    if ui == 0x3ff0000000000000 { *out = 0.0; return true; }        // log(1) = +0
    return false;
}

// Natural logarithm.
fn ln(x: f64) f64 {
    var r = 0.0;
    if math_log_special(x, &r) { return r; }
    var k = 0;
    var f = 0.0;
    let rr = math_log_reduce(x, &k, &f);
    let hfsq = 0.5 * f * f;
    let s = f / (2.0 + f);
    let dk = k as f64;
    return s * (hfsq + rr) + dk * MATH_LN2_LO - hfsq + f + dk * MATH_LN2_HI;
}

// Base-2 logarithm (exact for powers of two).
fn log2(x: f64) f64 {
    var res = 0.0;
    if math_log_special(x, &res) { return res; }
    var k = 0;
    var f = 0.0;
    let r = math_log_reduce(x, &k, &f);
    let hfsq = 0.5 * f * f;
    let s = f / (2.0 + f);
    // hi+lo = f - hfsq + s*(hfsq+R) ~ log(1+f), hi with its low 32 bits cleared
    let hi = f64_from_bits(f64_bits(f - hfsq) & 0xffffffff00000000);
    let lo = f - hi - hfsq + s * (hfsq + r);
    var val_hi = hi * 1.44269504072144627571e+00;
    var val_lo = (lo + hi) * 1.67517131648865118353e-10 + lo * 1.44269504072144627571e+00;
    let y = k as f64;
    let w = y + val_hi;
    val_lo += (y - w) + val_hi;
    val_hi = w;
    return val_lo + val_hi;
}

// Base-10 logarithm.
fn log10(x: f64) f64 {
    var res = 0.0;
    if math_log_special(x, &res) { return res; }
    var k = 0;
    var f = 0.0;
    let r = math_log_reduce(x, &k, &f);
    let hfsq = 0.5 * f * f;
    let s = f / (2.0 + f);
    let hi = f64_from_bits(f64_bits(f - hfsq) & 0xffffffff00000000);
    let lo = f - hi - hfsq + s * (hfsq + r);
    var val_hi = hi * 4.34294481878168880939e-01;
    let dk = k as f64;
    let y = dk * 3.01029995663611771306e-01;
    var val_lo = dk * 3.69423907715893078616e-13 + (lo + hi) * 2.50829467116452752298e-11
                 + lo * 4.34294481878168880939e-01;
    let w = y + val_hi;
    val_lo += (y - w) + val_hi;
    val_hi = w;
    return val_lo + val_hi;
}

// ln(1 + x), accurate also when x is near 0.
fn log1p(x: f64) f64 {
    var ui = f64_bits(x);
    let hx = ui >> 32;
    var k = 1;
    var c = 0.0;
    var f = 0.0;
    if hx < 0x3fda827a || (hx >> 31) != 0 {          // 1+x < sqrt(2)+
        if hx >= 0xbff00000 {                        // x <= -1.0
            if x == -1.0 { return x / 0.0; }         // -inf
            return (x - x) / 0.0;                    // NaN
        }
        if (hx << 1) & 0xffffffff < 0x3ca00000 << 1 { return x; }   // |x| < 2^-53
        if hx <= 0xbfd2bec4 {                        // sqrt(2)/2- <= 1+x < sqrt(2)+
            k = 0;
            f = x;
        }
    } else if hx >= 0x7ff00000 {
        return x;
    }
    if k > 0 {
        ui = f64_bits(1.0 + x);
        var hu = ui >> 32;
        hu += 0x3ff00000 - 0x3fe6a09e;
        k = (hu >> 20) as i64 - 0x3ff;
        // correction term ~ log(1+x) - log(u), avoiding underflow in c/u
        if k < 54 {
            if k >= 2 { c = 1.0 - (f64_from_bits(ui) - x); } else { c = x - (f64_from_bits(ui) - 1.0); }
            c /= f64_from_bits(ui);
        }
        hu = (hu & 0x000fffff) + 0x3fe6a09e;
        ui = (hu << 32) | (ui & 0xffffffff);
        f = f64_from_bits(ui) - 1.0;
    }
    let hfsq = 0.5 * f * f;
    let s = f / (2.0 + f);
    let z = s * s;
    let w = z * z;
    let t1 = w * (MATH_LG2 + w * (MATH_LG4 + w * MATH_LG6));
    let t2 = z * (MATH_LG1 + w * (MATH_LG3 + w * (MATH_LG5 + w * MATH_LG7)));
    let r = t2 + t1;
    let dk = k as f64;
    return s * (hfsq + r) + (dk * MATH_LN2_LO + c) - hfsq + f + dk * MATH_LN2_HI;
}

// ================================================================ powers and roots

const MATH_POW_L1 = 5.99999999999994648725e-01;
const MATH_POW_L2 = 4.28571428578550184252e-01;
const MATH_POW_L3 = 3.33333329818377432918e-01;
const MATH_POW_L4 = 2.72728123808534006489e-01;
const MATH_POW_L5 = 2.30660745775561754067e-01;
const MATH_POW_L6 = 2.06975017800338417784e-01;
const MATH_POW_LG2 = 6.93147180559945286227e-01;
const MATH_POW_LG2_H = 6.93147182464599609375e-01;
const MATH_POW_LG2_L = -1.90465429995776804525e-09;
const MATH_POW_OVT = 8.0085662595372944372e-17;
const MATH_POW_CP = 9.61796693925975554329e-01;
const MATH_POW_CP_H = 9.61796700954437255859e-01;
const MATH_POW_CP_L = -7.02846165095275826516e-09;
const MATH_POW_IVLN2 = 1.44269504088896338700e+00;
const MATH_POW_IVLN2_H = 1.44269502162933349609e+00;
const MATH_POW_IVLN2_L = 1.92596299112661746887e-08;
const MATH_HUGE = 1.0e300;
const MATH_TINY = 1.0e-300;

fn math_with_low(x: f64, lo: u64) f64 { return f64_from_bits((f64_bits(x) & 0xffffffff00000000) | lo); }
fn math_with_high(x: f64, hi: u64) f64 { return f64_from_bits((hi << 32) | (f64_bits(x) & 0xffffffff)); }

// x raised to the power y (real exponent). Follows C's pow for every special case:
// pow(x, 0) = 1, pow(1, y) = 1, negative x needs a whole y, and so on.
fn pow(x: f64, y: f64) f64 {
    let bx = f64_bits(x);
    let by = f64_bits(y);
    let hx = ((bx >> 32) as i32) as i64;     // signed high words
    let hy = ((by >> 32) as i32) as i64;
    let lx = bx & 0xffffffff;
    let ly = by & 0xffffffff;
    var ix = hx & 0x7fffffff;
    let iy = hy & 0x7fffffff;

    if iy == 0 && ly == 0 { return 1.0; }                  // x^0 = 1, even for NaN
    if hx == 0x3ff00000 && lx == 0 { return 1.0; }         // 1^y = 1, even for NaN
    if ix > 0x7ff00000 || (ix == 0x7ff00000 && lx != 0) || iy > 0x7ff00000 || (iy == 0x7ff00000 && ly != 0) {
        return x + y;                                      // NaN
    }
    // yisint: 0 = y not an integer, 1 = odd integer, 2 = even integer (only needed for x < 0)
    var yisint = 0;
    if hx < 0 {
        if iy >= 0x43400000 {
            yisint = 2;
        } else if iy >= 0x3ff00000 {
            let k = (iy >> 20) - 0x3ff;
            if k > 20 {
                let j = ly >> (52 - k) as u64;
                if (j << (52 - k) as u64) == ly { yisint = 2 - (j & 1) as i64; }
            } else if ly == 0 {
                let j = iy >> (20 - k);
                if (j << (20 - k)) == iy { yisint = 2 - (j & 1); }
            }
        }
    }
    if ly == 0 {
        if iy == 0x7ff00000 {                              // y is +-inf
            if ix == 0x3ff00000 && lx == 0 { return 1.0; } // (-1)^+-inf = 1
            if ix >= 0x3ff00000 {                          // (|x|>1)^+-inf = inf, 0
                if hy >= 0 { return y; }
                return 0.0;
            }
            if hy >= 0 { return 0.0; }                     // (|x|<1)^+-inf = 0, inf
            return -y;
        }
        if iy == 0x3ff00000 {                              // y is +-1
            if hy >= 0 { return x; }
            return 1.0 / x;
        }
        if hy == 0x40000000 { return x * x; }              // y is 2
        if hy == 0x3fe00000 && hx >= 0 { return sqrt(x); } // y is 0.5, x >= +0
    }
    var ax = fabs(x);
    if lx == 0 && (ix == 0x7ff00000 || ix == 0 || ix == 0x3ff00000) {   // x is +-0, +-inf, +-1
        var z = ax;
        if hy < 0 { z = 1.0 / z; }
        if hx < 0 {
            if ix == 0x3ff00000 && yisint == 0 { z = (z - z) / (z - z); }   // (-1)^non-int is NaN
            else if yisint == 1 { z = -z; }
        }
        return z;
    }
    var s = 1.0;                                           // sign of the result
    if hx < 0 {
        if yisint == 0 { return (x - x) / (x - x); }       // (x<0)^(non-int) is NaN
        if yisint == 1 { s = -1.0; }
    }

    var t1 = 0.0;
    var t2 = 0.0;
    if iy > 0x41e00000 {                                   // |y| > 2^31
        if iy > 0x43f00000 {                               // |y| > 2^64: must over/underflow
            if ix <= 0x3fefffff {
                if hy < 0 { return MATH_HUGE * MATH_HUGE; }
                return MATH_TINY * MATH_TINY;
            }
            if ix >= 0x3ff00000 {
                if hy > 0 { return MATH_HUGE * MATH_HUGE; }
                return MATH_TINY * MATH_TINY;
            }
        }
        if ix < 0x3fefffff {                               // over/underflow if x is not close to 1
            if hy < 0 { return s * MATH_HUGE * MATH_HUGE; }
            return s * MATH_TINY * MATH_TINY;
        }
        if ix > 0x3ff00000 {
            if hy > 0 { return s * MATH_HUGE * MATH_HUGE; }
            return s * MATH_TINY * MATH_TINY;
        }
        // |1-x| <= 2^-20: log(x) by x - x^2/2 + x^3/3 - x^4/4
        let t = ax - 1.0;
        let w = (t * t) * (0.5 - t * (0.3333333333333333333333 - t * 0.25));
        let u = MATH_POW_IVLN2_H * t;
        let v = t * MATH_POW_IVLN2_L - w * MATH_POW_IVLN2;
        t1 = math_with_low(u + v, 0);
        t2 = v - (t1 - u);
    } else {
        var n = 0;
        if ix < 0x00100000 {                               // subnormal x
            ax *= 9007199254740992.0;                      // 2^53
            n -= 53;
            ix = (f64_bits(ax) >> 32) as i64;
        }
        n += (ix >> 20) - 0x3ff;
        let j = ix & 0x000fffff;
        ix = j | 0x3ff00000;                               // normalize ix
        var k = 0;
        if j <= 0x3988e { k = 0; }                         // |x| < sqrt(3/2)
        else if j < 0xbb67a { k = 1; }                     // |x| < sqrt(3)
        else {
            k = 0;
            n += 1;
            ix -= 0x00100000;
        }
        ax = math_with_high(ax, ix as u64);
        var bp = 1.0;
        var dp_h = 0.0;
        var dp_l = 0.0;
        if k == 1 {
            bp = 1.5;
            dp_h = 5.84962487220764160156e-01;
            dp_l = 1.35003920212974897128e-08;
        }
        // ss = s_h + s_l = (x-1)/(x+1) or (x-1.5)/(x+1.5)
        let u = ax - bp;
        let v = 1.0 / (ax + bp);
        let ss = u * v;
        let s_h = math_with_low(ss, 0);
        // t_h = ax + bp, high part
        var t_h = f64_from_bits(((((ix as u64) >> 1) | 0x20000000) + 0x00080000 + ((k as u64) << 18)) << 32);
        var t_l = ax - (t_h - bp);
        let s_l = v * ((u - s_h * t_h) - s_h * t_l);
        // log(ax)
        var s2 = ss * ss;
        var r = s2 * s2 * (MATH_POW_L1 + s2 * (MATH_POW_L2 + s2 * (MATH_POW_L3 + s2 * (MATH_POW_L4
                + s2 * (MATH_POW_L5 + s2 * MATH_POW_L6)))));
        r += s_l * (s_h + ss);
        s2 = s_h * s_h;
        t_h = math_with_low(3.0 + s2 + r, 0);
        t_l = r - ((t_h - 3.0) - s2);
        // u2 + v2 = ss*(1+...)
        let u2 = s_h * t_h;
        let v2 = s_l * t_h + t_l * ss;
        // 2/(3log2)*(ss+...)
        let p_h = math_with_low(u2 + v2, 0);
        let p_l = v2 - (p_h - u2);
        let z_h = MATH_POW_CP_H * p_h;
        let z_l = MATH_POW_CP_L * p_h + p_l * MATH_POW_CP + dp_l;
        // log2(ax) = (ss+..)*2/(3*log2) = n + dp_h + z_h + z_l
        let t = n as f64;
        t1 = math_with_low(((z_h + z_l) + dp_h) + t, 0);
        t2 = z_l - (((t1 - t) - dp_h) - z_h);
    }

    // split y into y1+y2 and compute (y1+y2)*(t1+t2)
    let y1 = math_with_low(y, 0);
    let p_l = (y - y1) * t1 + y * t2;
    var p_h = y1 * t1;
    var z = p_l + p_h;
    var j = ((f64_bits(z) >> 32) as i32) as i64;
    let i = f64_bits(z) & 0xffffffff;
    if j >= 0x40900000 {                                   // z >= 1024
        if j != 0x40900000 || i != 0 { return s * MATH_HUGE * MATH_HUGE; }
        if p_l + MATH_POW_OVT > z - p_h { return s * MATH_HUGE * MATH_HUGE; }
    } else if (j & 0x7fffffff) >= 0x4090cc00 {             // z <= -1075
        if (j & 0xffffffff) != 0xc090cc00 || i != 0 { return s * MATH_TINY * MATH_TINY; }
        if p_l <= z - p_h { return s * MATH_TINY * MATH_TINY; }
    }
    // 2^(p_h+p_l)
    let ii = j & 0x7fffffff;
    var k = (ii >> 20) - 0x3ff;
    var n = 0;
    if ii > 0x3fe00000 {                                   // |z| > 0.5: n = [z+0.5]
        n = j + (0x00100000 >> (k + 1));
        k = ((n & 0x7fffffff) >> 20) - 0x3ff;
        let t = f64_from_bits(((n & 0xffffffff & ~(0x000fffff >> k)) as u64) << 32);
        n = ((n & 0x000fffff) | 0x00100000) >> (20 - k);
        if j < 0 { n = -n; }
        p_h -= t;
    }
    let t = math_with_low(p_l + p_h, 0);
    let u = t * MATH_POW_LG2_H;
    let v = (p_l - (t - p_h)) * MATH_POW_LG2 + t * MATH_POW_LG2_L;
    z = u + v;
    let w = v - (z - u);
    let tt = z * z;
    let tz = z - tt * (MATH_EXP_P1 + tt * (MATH_EXP_P2 + tt * (MATH_EXP_P3 + tt * (MATH_EXP_P4 + tt * MATH_EXP_P5))));
    let r = (z * tz) / (tz - 2.0) - (w + z * w);
    z = 1.0 - (r - z);
    j = ((f64_bits(z) >> 32) as i32) as i64;
    j += n << 20;
    if (j >> 20) <= 0 { z = ldexp(z, n); }                 // subnormal result
    else { z = math_with_high(z, (j as u64) & 0xffffffff); }
    return s * z;
}

// Cube root (defined for negative x too: cbrt(-8) = -2).
fn cbrt(x: f64) f64 {
    var u = f64_bits(x);
    var hx = (u >> 32) & 0x7fffffff;
    if hx >= 0x7ff00000 { return x + x; }            // NaN, inf
    // rough cbrt to 5 bits
    if hx < 0x00100000 {                             // zero or subnormal
        u = f64_bits(x * 1.8014398509481984e+16);    // 2^54
        hx = (u >> 32) & 0x7fffffff;
        if hx == 0 { return x; }                     // +-0
        hx = hx / 3 + 696219795;
    } else {
        hx = hx / 3 + 715094163;
    }
    u &= 0x8000000000000000;
    u |= hx << 32;
    var t = f64_from_bits(u);
    // refine to 23 bits with a polynomial in r = t^3/x
    var r = (t * t) * (t / x);
    t = t * ((1.87595182427177009643 + r * (-1.88497979543377169875 + r * 1.621429720105354466140))
             + ((r * r) * r) * (-0.758397934778766047437 + r * 0.145996192886612446982));
    // round t away from zero to 23 bits, so that t*t is exact
    t = f64_from_bits((f64_bits(t) + 0x80000000) & 0xffffffffc0000000);
    // one Newton step to 53 bits, error <= 0.667 ulp
    let s = t * t;
    r = x / s;
    let w = t + t;
    r = (r - t) / (w + r);
    return t + t * r;
}

// sqrt(x*x + y*y) without undue overflow or underflow.
fn hypot(x_in: f64, y_in: f64) f64 {
    var uxi = f64_bits(x_in) & 0x7fffffffffffffff;
    var uyi = f64_bits(y_in) & 0x7fffffffffffffff;
    if uxi < uyi {
        let t = uxi;
        uxi = uyi;
        uyi = t;
    }
    let ex = (uxi >> 52) as i64;
    let ey = (uyi >> 52) as i64;
    var x = f64_from_bits(uxi);
    var y = f64_from_bits(uyi);
    if ey == 0x7ff { return y; }                     // hypot(inf, nan) = inf handled below
    if ex == 0x7ff || uyi == 0 { return x; }
    if ex - ey > 64 { return x + y; }
    var z = 1.0;
    if ex > 0x3ff + 510 {
        z = 5.260135901548374e+210;                  // 2^700
        x *= 1.90109156629516e-211;
        y *= 1.90109156629516e-211;
    } else if ey < 0x3ff - 450 {
        z = 1.90109156629516e-211;
        x *= 5.260135901548374e+210;
        y *= 5.260135901548374e+210;
    }
    // exact squares as hi + lo (Dekker)
    let xc = x * 134217729.0;
    let xh = x - xc + xc;
    let xl = x - xh;
    let hx = x * x;
    let lx = xh * xh - hx + 2.0 * xh * xl + xl * xl;
    let yc = y * 134217729.0;
    let yh = y - yc + yc;
    let yl = y - yh;
    let hy = y * y;
    let ly = yh * yh - hy + 2.0 * yh * yl + yl * yl;
    return z * sqrt(ly + lx + hy + hx);
}

// ================================================================ trigonometry

const MATH_S1 = -1.66666666666666324348e-01;
const MATH_S2 = 8.33333333332248946124e-03;
const MATH_S3 = -1.98412698298579493134e-04;
const MATH_S4 = 2.75573137070700676789e-06;
const MATH_S5 = -2.50507602534068634195e-08;
const MATH_S6 = 1.58969099521155010221e-10;

// sin(x+y) for |x| <= ~pi/4, y the tail of x.
fn math_k_sin(x: f64, y: f64, iy: bool) f64 {
    let z = x * x;
    let w = z * z;
    let r = MATH_S2 + z * (MATH_S3 + z * MATH_S4) + z * w * (MATH_S5 + z * MATH_S6);
    let v = z * x;
    if !iy { return x + v * (MATH_S1 + z * r); }
    return x - ((z * (0.5 * y - v * r) - y) - v * MATH_S1);
}

const MATH_C1 = 4.16666666666666019037e-02;
const MATH_C2 = -1.38888888888741095749e-03;
const MATH_C3 = 2.48015872894767294178e-05;
const MATH_C4 = -2.75573143513906633035e-07;
const MATH_C5 = 2.08757232129817482790e-09;
const MATH_C6 = -1.13596475577881948265e-11;

// cos(x+y) for |x| <= ~pi/4, y the tail of x.
fn math_k_cos(x: f64, y: f64) f64 {
    let z = x * x;
    let w = z * z;
    let r = z * (MATH_C1 + z * (MATH_C2 + z * MATH_C3)) + w * w * (MATH_C4 + z * (MATH_C5 + z * MATH_C6));
    let hz = 0.5 * z;
    let ww = 1.0 - hz;
    return ww + (((1.0 - ww) - hz) + (z * r - x * y));
}

var MATH_TAN_T: [13]f64 = [
    3.33333333333334091986e-01, 1.33333333333201242699e-01, 5.39682539762260521377e-02,
    2.18694882948595424599e-02, 8.86323982359930005737e-03, 3.59207910759131235356e-03,
    1.45620945432529025516e-03, 5.88041240820264096874e-04, 2.46463134818469906812e-04,
    7.81794442939557092300e-05, 7.14072491382608190305e-05, -1.85586374855275456654e-05,
    2.59073051863633712884e-05,
];

// tan(x+y) (odd = false) or -1/tan(x+y) (odd = true) for |x| <= ~pi/4.
fn math_k_tan(x_in: f64, y_in: f64, odd: bool) f64 {
    var x = x_in;
    var y = y_in;
    let T: *f64 = &MATH_TAN_T;
    let hx = f64_bits(x) >> 32;
    let big = (hx & 0x7fffffff) >= 0x3fe59428;       // |x| >= 0.6744
    let neg = (hx >> 31) & 1 != 0;
    if big {
        if neg {
            x = -x;
            y = -y;
        }
        x = (7.85398163397448278999e-01 - x) + (3.06161699786838301793e-17 - y);
        y = 0.0;
    }
    let z = x * x;
    let w = z * z;
    let r = T[1] + w * (T[3] + w * (T[5] + w * (T[7] + w * (T[9] + w * T[11]))));
    let v = z * (T[2] + w * (T[4] + w * (T[6] + w * (T[8] + w * (T[10] + w * T[12])))));
    let s = z * x;
    let r2 = y + z * (s * (r + v) + y) + s * T[0];
    let ww = x + r2;
    if big {
        var sv = 1.0;
        if odd { sv = -1.0; }
        let vv = sv - 2.0 * (x + (r2 - ww * ww / (ww + sv)));
        if neg { return -vv; }
        return vv;
    }
    if !odd { return ww; }
    // -1/(x+r) computed accurately
    let w0 = math_with_low(ww, 0);
    let v0 = r2 - (w0 - x);
    let a = -1.0 / ww;
    let a0 = math_with_low(a, 0);
    return a0 + a * (1.0 + a0 * w0 + a0 * v0);
}

const MATH_PIO2_1 = 1.57079632673412561417e+00;     // first 33 bits of pi/2
const MATH_PIO2_1T = 6.07710050650619224932e-11;    // pi/2 - PIO2_1
const MATH_PIO2_2 = 6.07710050630396597660e-11;     // second 33 bits of pi/2
const MATH_PIO2_2T = 2.02226624879595063154e-21;
const MATH_PIO2_3 = 2.02226624871116645580e-21;     // third 33 bits of pi/2
const MATH_PIO2_3T = 8.47842766036889956997e-32;

// Cody-Waite reduction for |x| < 2^20 * pi/2.
fn math_rem_pio2_medium(x: f64, ix: u64, y: *f64) i64 {
    let toint = 6755399441055744.0;                   // 1.5 * 2^52
    let fn_ = x * 6.36619772367581382433e-01 + toint - toint;
    let n = fn_ as i64;
    var r = x - fn_ * MATH_PIO2_1;
    var w = fn_ * MATH_PIO2_1T;                       // good to 85 bits
    var y0 = r - w;
    let ex = (ix >> 20) as i64;
    var ey = ((f64_bits(y0) >> 52) & 0x7ff) as i64;
    if ex - ey > 16 {                                 // 2nd round, good to 118 bits
        var t = r;
        w = fn_ * MATH_PIO2_2;
        r = t - w;
        w = fn_ * MATH_PIO2_2T - ((t - r) - w);
        y0 = r - w;
        ey = ((f64_bits(y0) >> 52) & 0x7ff) as i64;
        if ex - ey > 49 {                             // 3rd round, good to 151 bits
            t = r;
            w = fn_ * MATH_PIO2_3;
            r = t - w;
            w = fn_ * MATH_PIO2_3T - ((t - r) - w);
            y0 = r - w;
        }
    }
    y[0] = y0;
    y[1] = (r - y0) - w;
    return n;
}

// 2/pi in binary: word 0 holds the first 64 bits after the binary point.
var MATH_TWO_OVER_PI: [24]u64 = [
    0xa2f9836e4e441529, 0xfc2757d1f534ddc0, 0xdb6295993c439041, 0xfe5163abdebbc561,
    0xb7246e3a424dd2e0, 0x06492eea09d1921c, 0xfe1deb1cb129a73e, 0xe88235f52ebb4484,
    0xe99c7026b45f7e41, 0x3991d639835339f4, 0x9c845f8bbdf9283b, 0x1ff897ffde05980f,
    0xef2f118b5a0a6d1f, 0x6d367ecf27cb09b7, 0x4f463f669e5fea2d, 0x7527bac7ebe5f17b,
    0x3d0739f78a5292ea, 0x6bfb5fb11f8d5d08, 0x56033046fc7b6bab, 0xf0cfbc209af4361d,
    0xa9e391615ee61b08, 0x6599855f14a06840, 0x8dffd8804d732731, 0x06061556ca73a8c9,
];

// High 64 bits of a*b; the low 64 bits go to *lo.
fn math_mul64(a: u64, b: u64, lo: *u64) u64 {
    let a0 = a & 0xffffffff;
    let a1 = a >> 32;
    let b0 = b & 0xffffffff;
    let b1 = b >> 32;
    let p00 = a0 * b0;
    let p01 = a0 * b1;
    let p10 = a1 * b0;
    let p11 = a1 * b1;
    let mid = (p00 >> 32) + (p01 & 0xffffffff) + (p10 & 0xffffffff);
    *lo = (mid << 32) | (p00 & 0xffffffff);
    return p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
}

// 64 bits of 2/pi starting at bit i (bit 1 is the first bit after the binary point).
fn math_2opi_bits(i: i64) u64 {
    let w = (i - 1) >> 6;
    let o = ((i - 1) & 63) as u64;
    if o == 0 { return MATH_TWO_OVER_PI[w]; }
    return (MATH_TWO_OVER_PI[w] << o) | (MATH_TWO_OVER_PI[w + 1] >> (64 - o));
}

// Bits t-63 ..= t of the 320-bit little-endian number p[0..5].
fn math_big_bits(p: *u64, t: i64) u64 {
    let lo = t - 63;
    if lo < 0 {
        if lo <= -64 { return 0; }
        return p[0] << (-lo) as u64;
    }
    let w = lo >> 6;
    let o = (lo & 63) as u64;
    if w >= 5 { return 0; }
    var r = p[w] >> o;
    if o != 0 && w + 1 < 5 { r |= p[w + 1] << (64 - o); }
    return r;
}

fn math_clz64(x: u64) i64 {
    if x == 0 { return 64; }
    var n = 0;
    var v = x;
    if v >> 32 == 0 { n += 32; v <<= 32; }
    if v >> 48 == 0 { n += 16; v <<= 16; }
    if v >> 56 == 0 { n += 8; v <<= 8; }
    if v >> 60 == 0 { n += 4; v <<= 4; }
    if v >> 62 == 0 { n += 2; v <<= 2; }
    if v >> 63 == 0 { n += 1; }
    return n;
}

// Payne-Hanek reduction for huge finite |x|: x*2/pi is formed exactly enough with 64-bit
// integer arithmetic from 256 bits of 2/pi (the bits that only contribute multiples of 8
// are skipped), then the fraction times pi/2 gives y[0] + y[1].
fn math_rem_pio2_large(x: f64, y: *f64) i64 {
    let ux = f64_bits(x);
    let m = (ux & 0x000fffffffffffff) | 0x0010000000000000;
    let e = ((ux >> 52) & 0x7ff) as i64 - 1075;      // |x| = m * 2^e
    var s = e - 2;
    if s < 1 { s = 1; }
    let sh = s + 255 - e;                             // binary point position in P = m * W
    let w3 = math_2opi_bits(s);
    let w2 = math_2opi_bits(s + 64);
    let w1 = math_2opi_bits(s + 128);
    let w0 = math_2opi_bits(s + 192);
    var p: [5]u64 = undefined;
    var lo: u64 = 0;
    var hi = math_mul64(m, w0, &lo);
    p[0] = lo;
    var carry = hi;
    hi = math_mul64(m, w1, &lo);
    p[1] = lo + carry;
    if p[1] < lo { hi += 1; }
    carry = hi;
    hi = math_mul64(m, w2, &lo);
    p[2] = lo + carry;
    if p[2] < lo { hi += 1; }
    carry = hi;
    hi = math_mul64(m, w3, &lo);
    p[3] = lo + carry;
    if p[3] < lo { hi += 1; }
    p[4] = hi;
    var n = (math_big_bits(&p, sh + 63) & 7) as i64;
    var f1 = math_big_bits(&p, sh - 1);
    var f2 = math_big_bits(&p, sh - 65);
    var f3 = math_big_bits(&p, sh - 129);
    var neg = false;
    if f1 >> 63 != 0 {                                // fraction >= 1/2: use fraction - 1
        n += 1;
        neg = true;
        f1 = ~f1;
        f2 = ~f2;
        f3 = ~f3;
        f3 += 1;
        if f3 == 0 {
            f2 += 1;
            if f2 == 0 { f1 += 1; }
        }
    }
    var sc = 128;                                     // value = (f1:f2) * 2^-sc
    while f1 == 0 && sc < 256 {
        f1 = f2;
        f2 = f3;
        f3 = 0;
        sc += 64;
    }
    let lz = math_clz64(f1);
    if lz > 0 && lz < 64 {
        f1 = (f1 << lz as u64) | (f2 >> (64 - lz) as u64);
        f2 = (f2 << lz as u64) | (f3 >> (64 - lz) as u64);
        sc += lz;
    }
    // f = H * 2^(75-sc) + L * 2^(11-sc)
    let fh = ((f1 >> 11) as f64) * f64_from_bits(((0x3ff + 75 - sc) as u64) << 52);
    let fl = ((((f1 & 0x7ff) << 53) | (f2 >> 11)) as f64) * f64_from_bits(((0x3ff + 11 - sc) as u64) << 52);
    // (fh + fl) * pi/2 in double-double; fh * PIO2_HI exactly by Dekker's product
    let ph = 1.5707963267948966;
    let pl = 6.123233995736766e-17;
    let prod = fh * ph;
    let ac = fh * 134217729.0;
    let ah = ac - (ac - fh);
    let al = fh - ah;
    let bc = ph * 134217729.0;
    let bh = bc - (bc - ph);
    let bl = ph - bh;
    let err = ((ah * bh - prod) + ah * bl + al * bh) + al * bl;
    let tail = err + (fh * pl + fl * ph);
    var y0 = prod + tail;
    var y1 = tail - (y0 - prod);
    if neg {
        y0 = -y0;
        y1 = -y1;
    }
    if ux >> 63 != 0 {
        y0 = -y0;
        y1 = -y1;
        n = -n;
    }
    y[0] = y0;
    y[1] = y1;
    return n;
}

// Reduce x to y[0] + y[1] = x - n*pi/2 with |y| <= ~pi/4; returns n (only n mod 4 matters).
fn math_rem_pio2(x: f64, y: *f64) i64 {
    let sign = f64_bits(x) >> 63 != 0;
    let ix = (f64_bits(x) >> 32) & 0x7fffffff;
    if ix <= 0x400f6a7a {                             // |x| ~<= 5pi/4
        if (ix & 0xfffff) == 0x921fb { return math_rem_pio2_medium(x, ix, y); }   // ~ pi/2, pi
        var n = 1;
        if ix > 0x4002d97c { n = 2; }                 // |x| ~> 3pi/4
        let nf = n as f64;
        if !sign {
            let z = x - nf * MATH_PIO2_1;
            y[0] = z - nf * MATH_PIO2_1T;
            y[1] = (z - y[0]) - nf * MATH_PIO2_1T;
            return n;
        }
        let z = x + nf * MATH_PIO2_1;
        y[0] = z + nf * MATH_PIO2_1T;
        y[1] = (z - y[0]) + nf * MATH_PIO2_1T;
        return -n;
    }
    if ix <= 0x401c463b {                             // |x| ~<= 9pi/4
        var n = 3;
        if ix <= 0x4015fdbc {                         // |x| ~<= 7pi/4
            if ix == 0x4012d97c { return math_rem_pio2_medium(x, ix, y); }   // ~ 3pi/2
        } else {
            if ix == 0x401921fb { return math_rem_pio2_medium(x, ix, y); }   // ~ 2pi
            n = 4;
        }
        let nf = n as f64;
        if !sign {
            let z = x - nf * MATH_PIO2_1;
            y[0] = z - nf * MATH_PIO2_1T;
            y[1] = (z - y[0]) - nf * MATH_PIO2_1T;
            return n;
        }
        let z = x + nf * MATH_PIO2_1;
        y[0] = z + nf * MATH_PIO2_1T;
        y[1] = (z - y[0]) + nf * MATH_PIO2_1T;
        return -n;
    }
    if ix < 0x413921fb { return math_rem_pio2_medium(x, ix, y); }   // |x| ~< 2^20 pi/2
    if ix >= 0x7ff00000 {                             // inf or NaN
        y[0] = x - x;
        y[1] = y[0];
        return 0;
    }
    return math_rem_pio2_large(x, y);
}

// Sine of x (radians). Accurate for every finite x, including huge ones.
fn sin(x: f64) f64 {
    let ix = (f64_bits(x) >> 32) & 0x7fffffff;
    if ix <= 0x3fe921fb {                             // |x| ~<= pi/4
        if ix < 0x3e500000 { return x; }              // |x| < 2^-26
        return math_k_sin(x, 0.0, false);
    }
    if ix >= 0x7ff00000 { return x - x; }             // inf or NaN
    var y: [2]f64 = undefined;
    let n = math_rem_pio2(x, &y);
    match n & 3 {
        0 => { return math_k_sin(y[0], y[1], true); }
        1 => { return math_k_cos(y[0], y[1]); }
        2 => { return -math_k_sin(y[0], y[1], true); }
        else => { return -math_k_cos(y[0], y[1]); }
    }
}

// Cosine of x (radians).
fn cos(x: f64) f64 {
    let ix = (f64_bits(x) >> 32) & 0x7fffffff;
    if ix <= 0x3fe921fb {
        if ix < 0x3e46a09e { return 1.0; }            // |x| < 2^-27 * sqrt(2)
        return math_k_cos(x, 0.0);
    }
    if ix >= 0x7ff00000 { return x - x; }
    var y: [2]f64 = undefined;
    let n = math_rem_pio2(x, &y);
    match n & 3 {
        0 => { return math_k_cos(y[0], y[1]); }
        1 => { return -math_k_sin(y[0], y[1], true); }
        2 => { return -math_k_cos(y[0], y[1]); }
        else => { return math_k_sin(y[0], y[1], true); }
    }
}

// Tangent of x (radians).
fn tan(x: f64) f64 {
    let ix = (f64_bits(x) >> 32) & 0x7fffffff;
    if ix <= 0x3fe921fb {
        if ix < 0x3e400000 { return x; }              // |x| < 2^-27
        return math_k_tan(x, 0.0, false);
    }
    if ix >= 0x7ff00000 { return x - x; }
    var y: [2]f64 = undefined;
    let n = math_rem_pio2(x, &y);
    return math_k_tan(y[0], y[1], n & 1 != 0);
}

const MATH_PIO2_HI = 1.57079632679489655800e+00;
const MATH_PIO2_LO = 6.12323399573676603587e-17;

// R(z) for asin and acos: asin(x) ~ x + x*R(x^2).
fn math_asin_r(z: f64) f64 {
    let p = z * (1.66666666666666657415e-01 + z * (-3.25565818622400915405e-01 + z * (2.01212532134862925881e-01
            + z * (-4.00555345006794114027e-02 + z * (7.91534994289814532176e-04 + z * 3.47933107596021167570e-05)))));
    let q = 1.0 + z * (-2.40339491173441421878e+00 + z * (2.02094576023350569471e+00
            + z * (-6.88283971605453293030e-01 + z * 7.70381505559019352791e-02)));
    return p / q;
}

// Arc sine, in -pi/2..pi/2. NaN outside -1..1.
fn asin(x_in: f64) f64 {
    var x = x_in;
    let hx = f64_bits(x) >> 32;
    let ix = hx & 0x7fffffff;
    if ix >= 0x3ff00000 {                             // |x| >= 1 or NaN
        let lx = f64_bits(x) & 0xffffffff;
        if ix == 0x3ff00000 && lx == 0 { return x * MATH_PIO2_HI + 7.52316384526264e-37; }   // +-pi/2
        return 0.0 / (x - x);
    }
    if ix < 0x3fe00000 {                              // |x| < 0.5
        if ix >= 0x00100000 && ix < 0x3e500000 { return x; }
        return x + x * math_asin_r(x * x);
    }
    let z = (1.0 - fabs(x)) * 0.5;
    let s = sqrt(z);
    let r = math_asin_r(z);
    if ix >= 0x3fef3333 {                             // |x| > 0.975
        x = MATH_PIO2_HI - (2.0 * (s + s * r) - MATH_PIO2_LO);
    } else {
        let f = math_with_low(s, 0);                  // f + c = sqrt(z)
        let c = (z - f * f) / (s + f);
        x = 0.5 * MATH_PIO2_HI - (2.0 * s * r - (MATH_PIO2_LO - 2.0 * c) - (0.5 * MATH_PIO2_HI - 2.0 * f));
    }
    if hx >> 31 != 0 { return -x; }
    return x;
}

// Arc cosine, in 0..pi. NaN outside -1..1.
fn acos(x: f64) f64 {
    let hx = f64_bits(x) >> 32;
    let ix = hx & 0x7fffffff;
    if ix >= 0x3ff00000 {
        let lx = f64_bits(x) & 0xffffffff;
        if ix == 0x3ff00000 && lx == 0 {
            if hx >> 31 != 0 { return 2.0 * MATH_PIO2_HI + 7.52316384526264e-37; }   // acos(-1) = pi
            return 0.0;
        }
        return 0.0 / (x - x);
    }
    if ix < 0x3fe00000 {                              // |x| < 0.5
        if ix <= 0x3c600000 { return MATH_PIO2_HI + 7.52316384526264e-37; }
        return MATH_PIO2_HI - (x - (MATH_PIO2_LO - x * math_asin_r(x * x)));
    }
    if hx >> 31 != 0 {                                // x < -0.5
        let z = (1.0 + x) * 0.5;
        let s = sqrt(z);
        let w = math_asin_r(z) * s - MATH_PIO2_LO;
        return 2.0 * (MATH_PIO2_HI - (s + w));
    }
    let z = (1.0 - x) * 0.5;                          // x > 0.5
    let s = sqrt(z);
    let df = math_with_low(s, 0);
    let c = (z - df * df) / (s + df);
    let w = math_asin_r(z) * s + c;
    return 2.0 * (df + w);
}

var MATH_ATAN_HI: [4]f64 = [4.63647609000806093515e-01, 7.85398163397448278999e-01,
                            9.82793723247329054082e-01, 1.57079632679489655800e+00];
var MATH_ATAN_LO: [4]f64 = [2.26987774529616870924e-17, 3.06161699786838301793e-17,
                            1.39033110312309984516e-17, 6.12323399573676603587e-17];
var MATH_AT: [11]f64 = [
    3.33333333333329318027e-01, -1.99999999998764832476e-01, 1.42857142725034663711e-01,
    -1.11111104054623557880e-01, 9.09088713343650656196e-02, -7.69187620504482999495e-02,
    6.66107313738753120669e-02, -5.83357013379057348645e-02, 4.97687799461593236017e-02,
    -3.65315727442169155270e-02, 1.62858201153657823623e-02,
];

// Arc tangent, in -pi/2..pi/2.
fn atan(x_in: f64) f64 {
    var x = x_in;
    let hx = f64_bits(x) >> 32;
    let sign = hx >> 31 != 0;
    let ix = hx & 0x7fffffff;
    if ix >= 0x44100000 {                             // |x| >= 2^66 or NaN
        if x != x { return x; }
        let z = MATH_ATAN_HI[3] + 7.52316384526264e-37;
        if sign { return -z; }
        return z;
    }
    var id = -1;
    if ix < 0x3fdc0000 {                              // |x| < 0.4375
        if ix < 0x3e400000 { return x; }              // |x| < 2^-27
    } else {
        x = fabs(x);
        if ix < 0x3ff30000 {                          // |x| < 1.1875
            if ix < 0x3fe60000 {                      // 7/16 <= |x| < 11/16
                id = 0;
                x = (2.0 * x - 1.0) / (2.0 + x);
            } else {                                  // 11/16 <= |x| < 19/16
                id = 1;
                x = (x - 1.0) / (x + 1.0);
            }
        } else if ix < 0x40038000 {                   // |x| < 2.4375
            id = 2;
            x = (x - 1.5) / (1.0 + 1.5 * x);
        } else {                                      // 2.4375 <= |x| < 2^66
            id = 3;
            x = -1.0 / x;
        }
    }
    let AT: *f64 = &MATH_AT;
    let z = x * x;
    let w = z * z;
    let s1 = z * (AT[0] + w * (AT[2] + w * (AT[4] + w * (AT[6] + w * (AT[8] + w * AT[10])))));
    let s2 = w * (AT[1] + w * (AT[3] + w * (AT[5] + w * (AT[7] + w * AT[9]))));
    if id < 0 { return x - x * (s1 + s2); }
    let zz = MATH_ATAN_HI[id] - (x * (s1 + s2) - MATH_ATAN_LO[id] - x);
    if sign { return -zz; }
    return zz;
}

// Angle of the point (x, y) from the positive x axis, in -pi..pi.
fn atan2(y: f64, x: f64) f64 {
    let pi = 3.1415926535897931160e+00;
    let pi_lo = 1.2246467991473531772e-16;
    if x != x || y != y { return x + y; }
    let bx = f64_bits(x);
    let by = f64_bits(y);
    var ix = bx >> 32;
    let lx = bx & 0xffffffff;
    var iy = by >> 32;
    let ly = by & 0xffffffff;
    if ix == 0x3ff00000 && lx == 0 { return atan(y); }     // x = 1.0
    let m = ((iy >> 31) & 1) | ((ix >> 30) & 2);           // 2*sign(x) + sign(y)
    ix &= 0x7fffffff;
    iy &= 0x7fffffff;
    if iy == 0 && ly == 0 {                                // y = 0
        if m <= 1 { return y; }
        if m == 2 { return pi; }
        return -pi;
    }
    if ix == 0 && lx == 0 {                                // x = 0
        if m & 1 != 0 { return -pi / 2.0; }
        return pi / 2.0;
    }
    if ix == 0x7ff00000 {                                  // x is inf
        if iy == 0x7ff00000 {
            match m {
                0 => { return pi / 4.0; }
                1 => { return -pi / 4.0; }
                2 => { return 3.0 * pi / 4.0; }
                else => { return -3.0 * pi / 4.0; }
            }
        }
        match m {
            0 => { return 0.0; }
            1 => { return -0.0; }
            2 => { return pi; }
            else => { return -pi; }
        }
    }
    if ix + (64 << 20) < iy || iy == 0x7ff00000 {          // |y/x| > 2^64
        if m & 1 != 0 { return -pi / 2.0; }
        return pi / 2.0;
    }
    var z = 0.0;
    if (m & 2) != 0 && iy + (64 << 20) < ix {              // |y/x| < 2^-64, x < 0
        z = 0.0;
    } else {
        let ax = fabs(x);
        let ay = fabs(y);
        let q = ay / ax;
        z = atan(q);
        // correct for the rounding of q: atan(q + d) ~ atan(q) + d/(1+q^2), where
        // d = (ay - q*ax)/ax and q*ax is formed exactly with Dekker's product
        if ax < 1.0e290 && q < 1.0e290 && ax > 1.0e-290 {
            let p = q * ax;
            let qc = q * 134217729.0;
            let qh = qc - (qc - q);
            let ql = q - qh;
            let xc = ax * 134217729.0;
            let xh = xc - (xc - ax);
            let xl = ax - xh;
            let err = ((qh * xh - p) + qh * xl + ql * xh) + ql * xl;
            z += ((ay - p) - err) / ax / (1.0 + q * q);
        }
    }
    match m {
        0 => { return z; }
        1 => { return -z; }
        2 => { return pi - (z - pi_lo); }
        else => { return (z - pi_lo) - pi; }
    }
}

// ================================================================ hyperbolic functions

// e^x / 2 for x >= ln(F64_MAX), without overflowing early.
fn math_expo2(x: f64) f64 {
    let scale = f64_from_bits(((0x3ff + 2043 / 2) as u64) << 52);
    return exp(x - 1416.0996898839683) * scale * scale;
}

fn sinh(x: f64) f64 {
    var h = 0.5;
    if f64_bits(x) >> 63 != 0 { h = -h; }
    let ui = f64_bits(x) & 0x7fffffffffffffff;
    let absx = f64_from_bits(ui);
    let w = ui >> 32;
    if w < 0x40862e42 {                               // |x| < log(F64_MAX)
        let t = expm1(absx);
        if w < 0x3ff00000 {
            if w < 0x3ff00000 - (26 << 20) { return x; }
            return h * (2.0 * t - t * t / (t + 1.0));
        }
        return h * (t + t / (t + 1.0));
    }
    return 2.0 * h * math_expo2(absx);                // overflow or NaN
}

fn cosh(x_in: f64) f64 {
    let ix = f64_bits(x_in) & 0x7fffffffffffffff;
    let x = f64_from_bits(ix);
    let w = ix >> 32;
    if w < 0x3fe62e42 {                               // |x| < log(2)
        if w < 0x3ff00000 - (26 << 20) { return 1.0; }
        let t = expm1(x);
        return 1.0 + t * t / (2.0 * (1.0 + t));
    }
    if w < 0x40862e42 {                               // |x| < log(F64_MAX)
        let t = exp(x);
        return 0.5 * (t + 1.0 / t);
    }
    return math_expo2(x);
}

fn tanh(x_in: f64) f64 {
    let sign = f64_bits(x_in) >> 63 != 0;
    let ui = f64_bits(x_in) & 0x7fffffffffffffff;
    let x = f64_from_bits(ui);
    let w = ui >> 32;
    var t = 0.0;
    if w > 0x3fe193ea {                               // |x| > log(3)/2 or NaN
        if w > 0x40340000 {                           // |x| > 20 or NaN
            t = 1.0 - 0.0 / x;
        } else {
            t = expm1(2.0 * x);
            t = 1.0 - 2.0 / (t + 2.0);
        }
    } else if w > 0x3fd058ae {                        // |x| > log(5/3)/2
        t = expm1(2.0 * x);
        t = t / (t + 2.0);
    } else if w >= 0x00100000 {
        t = expm1(-2.0 * x);
        t = -t / (t + 2.0);
    } else {
        t = x;                                        // subnormal
    }
    if sign { return -t; }
    return t;
}

fn asinh(x_in: f64) f64 {
    let u = f64_bits(x_in);
    let e = (u >> 52) & 0x7ff;
    let x = f64_from_bits(u & 0x7fffffffffffffff);
    var r = x;
    if e >= 0x3ff + 26 { r = ln(x) + 0.6931471805599453; }                   // |x| >= 2^26, inf, NaN
    else if e >= 0x3ff + 1 { r = ln(2.0 * x + 1.0 / (sqrt(x * x + 1.0) + x)); }
    else if e >= 0x3ff - 26 { r = log1p(x + x * x / (sqrt(x * x + 1.0) + 1.0)); }
    if u >> 63 != 0 { return -r; }
    return r;
}

fn acosh(x: f64) f64 {
    let e = (f64_bits(x) >> 52) & 0x7ff;
    if e < 0x3ff + 1 { return log1p(x - 1.0 + sqrt((x - 1.0) * (x - 1.0) + 2.0 * (x - 1.0))); }   // |x| < 2
    if e < 0x3ff + 26 { return ln(2.0 * x - 1.0 / (x + sqrt(x * x - 1.0))); }
    return ln(x) + 0.6931471805599453;
}

fn atanh(x: f64) f64 {
    let u = f64_bits(x);
    let e = (u >> 52) & 0x7ff;
    var y = f64_from_bits(u & 0x7fffffffffffffff);
    if e < 0x3ff - 1 {
        if e >= 0x3ff - 32 { y = 0.5 * log1p(2.0 * y + 2.0 * y * y / (1.0 - y)); }   // |x| < 0.5
    } else {
        y = 0.5 * log1p(2.0 * (y / (1.0 - y)));
    }
    if u >> 63 != 0 { return -y; }
    return y;
}
