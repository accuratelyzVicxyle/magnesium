# std/complex

```rust
import "std/complex";      // also imports std/math
```

Complex numbers as a struct of two `f64`. The methods take the receiver by pointer (Magnesium passes `&z` automatically when you write `z.mul(w)`) and return a new value; nothing is changed in place.

```rust
import "std/complex";

fn main() {
    let z = Complex.new(1.0, 2.0);
    let w = Complex.polar(2.0, PI / 4.0);        // 2 * e^(i pi/4)
    let p = z.mul(w);
    println(p.re, " ", p.im, "  |p| = ", p.abs());   // -1.414214 4.242641  |p| = 4.472136
    let i = Complex.new(0.0, 1.0);
    let e = Complex.new(0.0, PI);
    let one = e.exp();                           // e^(i pi) = -1
    println(one.re, " ", i.pow(i).re);           // -1 0.20788
}
```

| Function | Result |
| --- | --- |
| `struct Complex { re: f64, im: f64 }` | real and imaginary part |
| `Complex.new(re: f64, im: f64) Complex` | `re + i im` |
| `Complex.polar(r: f64, theta: f64) Complex` | `r (cos θ + i sin θ)` |
| `z.add(w)`, `z.sub(w)`, `z.mul(w)` | sum, difference, product |
| `z.div(w)` | quotient, by Smith's method: no overflow from squaring `w` (`(1e300 + 1e300 i) / (2e300 + 1e300 i)` is `0.6 + 0.2 i`) |
| `z.scale(s: f64)`, `z.neg()`, `z.conj()` | `s z`, `−z`, complex conjugate |
| `z.abs() f64` | \|z\|, through `hypot`, so it does not overflow |
| `z.norm() f64` | \|z\|², cheaper when only comparing sizes |
| `z.arg() f64` | the argument (angle) in −π..π, `atan2(im, re)` |
| `z.exp()` | e^z |
| `z.ln()` | principal natural logarithm, `ln|z| + i arg z` |
| `z.sqrt()` | principal square root (real part ≥ 0) |
| `z.pow(w)` | principal value of z^w = e^(w ln z); `0^w` is 0 |

Accuracy follows from std/math: each operation is a few roundings of `f64` arithmetic. Edge cases with infinities and NaN in one part are not treated specially (unlike C's Annex G). `tests/cases/std_math.mg` checks the main operations against Python's `cmath`.
