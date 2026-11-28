# std/math

```rust
import "std/math";
```

Numeric functions for integers and `f64`: rounding, classification, exponentials and logarithms, powers and roots, trigonometric and hyperbolic functions. There is no C math library underneath: everything is Magnesium code in `lib/std/math.mg` (about 1,650 lines, a quarter of them tables and constants), and `sqrt` is a compiler built-in that becomes one `sqrtsd` instruction.

The elementary functions are ports of the FreeBSD/musl versions of Sun's fdlibm (reached through the Rust `libm` crate), so they share fdlibm's design: careful argument reduction, minimax polynomial or rational approximations, and extra precision carried in a second `f64` where it matters. The reduction of very large arguments for `sin`, `cos` and `tan` (Payne-Hanek) is our own integer implementation using 64-bit limbs and a 1536-bit table of 2/π. Results are the same on every machine: the code uses only IEEE-754 additions, multiplications, divisions and square roots, with no fused multiply-add, so a program prints identical numbers on macOS and Linux.

**Contents:** [Constants](#constants) · [Integers](#integers) · [Classification and bits](#classification-and-bits) · [Rounding and remainders](#rounding-and-remainders) · [Exponentials and logarithms](#exponentials-and-logarithms) · [Powers and roots](#powers-and-roots) · [Trigonometry](#trigonometry) · [Hyperbolic functions](#hyperbolic-functions) · [Accuracy](#accuracy) · [Speed](#speed) · [Names](#names)

```rust
import "std/math";

fn main() {
    let angle = 30.0 * PI / 180.0;
    println("sin 30 deg = ", sin(angle));                 // 0.5
    println("hypotenuse = ", hypot(3.0, 4.0));            // 5
    println("2^0.5      = ", pow(2.0, 0.5));              // 1.414214
    println("ln(e)      = ", ln(EULER));                  // 1
    println("atan2      = ", atan2(1.0, -1.0) * 180.0 / PI);   // 135
    println("isqrt      = ", isqrt(1000000007));          // 31622
    if is_nan(ln(-1.0)) { println("ln(-1) is NaN"); }
}
```

## Constants

| Name | Value |
| --- | --- |
| `PI` | π = 3.141592653589793 |
| `TAU` | 2π |
| `EULER` | e = 2.718281828459045 |
| `LN2`, `LN10` | ln 2, ln 10 |
| `SQRT2` | √2 |
| `F64_INF` | +∞ (use `-F64_INF` for −∞) |
| `F64_NAN` | a quiet NaN |
| `F64_MAX` | the largest finite `f64`, 1.7976931348623157e308 |
| `F64_MIN_POSITIVE` | the smallest normal `f64`, 2.2250738585072014e-308 |
| `F64_EPSILON` | 2^-52, the gap between 1.0 and the next `f64` |

## Integers

All integer arithmetic wraps on overflow, as everywhere in Magnesium.

| Function | Result |
| --- | --- |
| `abs(x: i64) i64` | \|x\| (`abs` of the most negative i64 is itself) |
| `min(a: i64, b: i64) i64`, `max(a, b)` | the smaller / larger |
| `clamp(x: i64, lo: i64, hi: i64) i64` | `x` limited to `lo..=hi` |
| `gcd(a: i64, b: i64) i64` | greatest common divisor, never negative; `gcd(0, 0) = 0` |
| `lcm(a: i64, b: i64) i64` | least common multiple, never negative; 0 if either is 0 |
| `isqrt(n: i64) i64` | the largest `r` with `r*r <= n`, exact for every `n >= 0` (up to 2^63−1 → 3037000499); −1 for negative `n` |
| `ipow(base: i64, exp: i64) i64` | `base^exp` by repeated squaring, wrapping (`ipow(2, 64) = 0`); a negative `exp` gives 0, except for bases 1 and −1 |

## Classification and bits

| Function | Result |
| --- | --- |
| `is_nan(x: f64) bool` | `x` is a NaN |
| `is_inf(x: f64) bool` | `x` is +∞ or −∞ |
| `is_finite(x: f64) bool` | neither infinite nor NaN |
| `signbit(x: f64) bool` | the sign bit is set: negative numbers, `-0.0`, −∞ |
| `copysign(x: f64, s: f64) f64` | \|x\| with the sign of `s` |
| `fabs(x: f64) f64` | \|x\| (`fabs(-0.0)` is `+0.0`) |
| `fmin(a, b)`, `fmax(a, b)` | the smaller / larger of two `f64` |
| `fclamp(x: f64, lo: f64, hi: f64) f64` | `x` limited to `lo..=hi`; a NaN `x` stays NaN |
| `f64_bits(x: f64) u64` | the IEEE-754 bit pattern of `x` |
| `f64_from_bits(b: u64) f64` | the `f64` with bit pattern `b` |
| `frexp(x: f64, e: *i64) f64` | splits `x = m * 2^e` with 0.5 ≤ \|m\| < 1 (subnormals included); returns `m` and stores `e`; 0, ∞ and NaN come back unchanged with `e = 0` |
| `ldexp(x: f64, n: i64) f64` | `x * 2^n`, exact whenever the result is representable, rounded once if it is subnormal |

`print` shows −0.0 as `0`; use `signbit` to tell the zeros apart.

## Rounding and remainders

These are exact: the result is the mathematically correct value for every input.

| Function | Result |
| --- | --- |
| `trunc(x: f64) f64` | rounds toward zero: `trunc(-2.7) = -2` |
| `floor(x: f64) f64` | rounds down: `floor(-2.5) = -3` |
| `ceil(x: f64) f64` | rounds up: `ceil(-2.5) = -2` |
| `round(x: f64) f64` | nearest whole number, halfway cases away from zero (like C): `round(2.5) = 3`, `round(-2.5) = -3`, `round(0.49999999999999994) = 0` |
| `fmod(x: f64, y: f64) f64` | `x - n*y` with `n = trunc(x/y)`, computed exactly with integer arithmetic; has the sign of `x`; NaN if `y` is 0 or `x` is infinite |

All keep the sign of zero (`trunc(-0.5)` is `-0.0`) and pass NaN and ±∞ through.

## Exponentials and logarithms

| Function | Result | Special cases |
| --- | --- | --- |
| `exp(x: f64) f64` | e^x | overflows to +∞ above 709.78, underflows to 0 below −745.13 |
| `exp2(x: f64) f64` | 2^x (exact for whole `x`) | +∞ from 1024, 0 below −1075 |
| `expm1(x: f64) f64` | e^x − 1, accurate near 0 | −1 for large negative `x` |
| `ln(x: f64) f64` | natural logarithm | `ln(0) = -inf`, `ln(x<0) = NaN`, `ln(1) = 0`, `ln(inf) = inf` |
| `log2(x: f64) f64` | base-2 logarithm (exact for powers of two) | as `ln` |
| `log10(x: f64) f64` | base-10 logarithm | as `ln` |
| `log1p(x: f64) f64` | ln(1 + x), accurate near 0 | `log1p(-1) = -inf`, NaN below −1 |

Use `expm1` and `log1p` when `x` is small: `exp(1e-10) - 1.0` keeps only 6 correct digits, `expm1(1e-10)` all 16.

## Powers and roots

| Function | Result |
| --- | --- |
| `pow(x: f64, y: f64) f64` | x^y for any real `y`. Exact for whole results that fit (`pow(10, 15)`). Every special case follows C: `pow(x, 0) = 1` even for NaN `x`, `pow(1, y) = 1`, a negative `x` needs a whole `y` (otherwise NaN), `pow(-8, 3) = -512`, `pow(±0, negative) = ±inf`, `pow(-1, ±inf) = 1` |
| `powi(x: f64, n: i64) f64` | x^n for a whole `n` by repeated squaring: faster than `pow`, but each multiplication rounds, so it can be a few ulp off for large `n` |
| `sqrt(x)` | (compiler built-in) correctly rounded square root; NaN for negative `x` |
| `cbrt(x: f64) f64` | cube root, also of negative numbers: `cbrt(-27) = -3` |
| `hypot(x: f64, y: f64) f64` | √(x² + y²) without overflow or underflow in between: `hypot(3e200, 4e200) = 5e200`; ∞ if either is infinite, even when the other is NaN |

## Trigonometry

Angles are in radians (`deg * PI / 180.0`).

| Function | Result |
| --- | --- |
| `sin(x: f64) f64`, `cos(x)`, `tan(x)` | accurate for **every** finite `x`: arguments are reduced modulo π/2 exactly enough, even for `sin(1e300)`. NaN for ±∞ |
| `asin(x: f64) f64` | arc sine in −π/2..π/2; NaN outside −1..1 |
| `acos(x: f64) f64` | arc cosine in 0..π; NaN outside −1..1 |
| `atan(x: f64) f64` | arc tangent in −π/2..π/2 |
| `atan2(y: f64, x: f64) f64` | the angle of the point (x, y) in −π..π, with the C conventions for zeros and infinities (`atan2(0.0, -1.0) = π`, `atan2(-0.0, -1.0) = −π`) |

How the reduction works: |x| ≤ 9π/4 subtracts a multiple of π/2 held in two pieces; |x| < 2^20·π/2 uses up to three 33-bit pieces of π/2 (Cody-Waite); beyond that, `x·2/π` is computed with 64-bit integer multiplications against 256 bits of 2/π taken from the right position in a 1536-bit table, skipping the bits that only contribute multiples of 8 (Payne-Hanek).

## Hyperbolic functions

| Function | Result |
| --- | --- |
| `sinh(x)`, `cosh(x)`, `tanh(x)` | hyperbolic sine, cosine, tangent; `sinh` and `cosh` overflow to ±∞ only when the result does (|x| > 710.47); `tanh` is exactly ±1 for |x| > 20 |
| `asinh(x)`, `acosh(x)`, `atanh(x)` | inverses; `acosh(x<1)` and `atanh(|x|>1)` are NaN, `atanh(±1) = ±inf` |

## Accuracy

Measured against values computed with 200+ bits of precision (Python mpmath) on 15,000 to 40,000 arguments per function: regular grids, random values spread over the whole exponent range (subnormals to 1e308), arguments near multiples of π/2, overflow and underflow thresholds, and every special combination of 0, −0, ±∞, NaN, ±1 and ±2. "ulp" is the spacing of `f64` values at the true result; a correctly rounded function has a maximum error of 0.5 ulp. The last column compares the same table run through the macOS C library (Apple libm, `clang`).

| Function | max error | mean error | macOS libm max | macOS libm mean |
| --- | ---: | ---: | ---: | ---: |
| `sin` | 0.68 | 0.20 | 2.16 | 0.25 |
| `cos` | 0.68 | 0.20 | 1.99 | 0.26 |
| `tan` | 0.77 | 0.21 | 3.68 | 0.42 |
| `asin` | 0.80 | 0.21 | 0.68 | 0.21 |
| `acos` | 0.82 | 0.26 | 1.02 | 0.30 |
| `atan` | 0.72 | 0.19 | 0.79 | 0.19 |
| `atan2` | 1.23 | 0.30 | 0.78 | 0.26 |
| `sinh` | 1.34 | 0.26 | 0.52 | 0.21 |
| `cosh` | 1.13 | 0.24 | 0.51 | 0.21 |
| `tanh` | 1.87 | 0.24 | 0.52 | 0.19 |
| `asinh` | 1.31 | 0.24 | 1.61 | 0.23 |
| `acosh` | 1.70 | 0.32 | 1.85 | 0.33 |
| `atanh` | 1.46 | 0.25 | 1.67 | 0.26 |
| `exp` | 0.83 | 0.25 | 0.68 | 0.24 |
| `exp2` | 0.50 | 0.24 | 0.50 | 0.24 |
| `expm1` | 0.74 | 0.25 | 0.51 | 0.24 |
| `ln` | 0.72 | 0.25 | 0.50 | 0.25 |
| `log2` | 0.58 | 0.24 | 0.67 | 0.24 |
| `log10` | 0.64 | 0.25 | 0.73 | 0.25 |
| `log1p` | 0.72 | 0.25 | 1.05 | 0.25 |
| `pow` | 0.78 | 0.26 | 0.51 | 0.25 |
| `cbrt` | 0.67 | 0.26 | 0.72 | 0.26 |
| `hypot` | 0.83 | 0.15 | 1.11 | 0.16 |
| `fmod`, `round`, `trunc`, `floor`, `ceil` | 0 (exact) | 0 | 0 | 0 |

Compared directly with Apple's libm, the results are bit-for-bit identical for 66% (`tan`) to 100% (`fmod`, rounding) of the arguments and never more than 1 ulp apart, except `sin`/`cos`/`tanh`/`asinh`/`acosh`/`atanh` (2 ulp) and `tan` (4 ulp, where Apple's own error reaches 3.7 ulp). Every special case (zeros of either sign, infinities, NaN, domain errors, overflow, underflow) gives exactly libm's result.

The harness (a C program printing libm's results, the same table run through Magnesium, and the Python comparison) is described in the std/math report; the test `tests/cases/std_math.mg` checks 61 values against correctly rounded references (all within 1 ulp) and about 42,000 identities such as sin²x + cos²x = 1.

## Speed

Roughly 1.3 to 2.5 times the time of Apple's libm for `sin`, `exp` and `ln` (about 20 to 30 ns per call on a 2019 Intel Mac), and 3.7 times for `pow` (about 140 ns), which uses fdlibm's long double-double algorithm rather than a table-driven one. `sqrt` is a single instruction.

## Names

Besides the public functions above, the module defines helpers and tables prefixed `math_` and `MATH_` (for example `math_rem_pio2`, `MATH_EXP2_TBL`). Like every name in Magnesium they share one global namespace, so a program that imports `std/math` cannot define its own `sin`, `round`, `clamp`, `TAU` and so on.
