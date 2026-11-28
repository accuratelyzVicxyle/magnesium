// std/complex - complex numbers as a pair of f64 (needs std/math).
//
//   let z = Complex.new(1.0, 2.0);
//   let w = z.mul(Complex.polar(2.0, PI / 4.0));
//   println(w.re, " ", w.im, " |w| = ", w.abs());
//
// Methods take the receiver by pointer and return new values; nothing is modified in place.
import "std/math";

struct Complex { re: f64, im: f64 }

fn Complex.new(re: f64, im: f64) Complex { return Complex { re: re, im: im }; }

// r * (cos(theta) + i sin(theta))
fn Complex.polar(r: f64, theta: f64) Complex { return Complex { re: r * cos(theta), im: r * sin(theta) }; }

fn Complex.add(self: *Complex, o: Complex) Complex { return Complex { re: self.re + o.re, im: self.im + o.im }; }
fn Complex.sub(self: *Complex, o: Complex) Complex { return Complex { re: self.re - o.re, im: self.im - o.im }; }
fn Complex.scale(self: *Complex, s: f64) Complex { return Complex { re: self.re * s, im: self.im * s }; }
fn Complex.conj(self: *Complex) Complex { return Complex { re: self.re, im: -self.im }; }
fn Complex.neg(self: *Complex) Complex { return Complex { re: -self.re, im: -self.im }; }

fn Complex.mul(self: *Complex, o: Complex) Complex {
    return Complex { re: self.re * o.re - self.im * o.im, im: self.re * o.im + self.im * o.re };
}

// Division by Smith's method: no overflow or underflow from squaring the divisor.
fn Complex.div(self: *Complex, o: Complex) Complex {
    if fabs(o.re) >= fabs(o.im) {
        let r = o.im / o.re;
        let d = o.re + o.im * r;
        return Complex { re: (self.re + self.im * r) / d, im: (self.im - self.re * r) / d };
    }
    let r = o.re / o.im;
    let d = o.re * r + o.im;
    return Complex { re: (self.re * r + self.im) / d, im: (self.im * r - self.re) / d };
}

// |z| (without overflow, via hypot) and the argument in -pi..pi.
fn Complex.abs(self: *Complex) f64 { return hypot(self.re, self.im); }
fn Complex.arg(self: *Complex) f64 { return atan2(self.im, self.re); }
// |z|^2, cheaper than abs when only comparing sizes.
fn Complex.norm(self: *Complex) f64 { return self.re * self.re + self.im * self.im; }

// e^z = e^re * (cos(im) + i sin(im))
fn Complex.exp(self: *Complex) Complex {
    let m = exp(self.re);
    return Complex { re: m * cos(self.im), im: m * sin(self.im) };
}

// Principal natural logarithm: ln|z| + i arg(z).
fn Complex.ln(self: *Complex) Complex { return Complex { re: ln(self.abs()), im: self.arg() }; }

// Principal square root (real part >= 0).
fn Complex.sqrt(self: *Complex) Complex {
    if self.re == 0.0 && self.im == 0.0 { return Complex { re: 0.0, im: self.im }; }
    let t = sqrt((fabs(self.re) + self.abs()) * 0.5);
    if self.re >= 0.0 { return Complex { re: t, im: self.im / (2.0 * t) }; }
    return Complex { re: fabs(self.im) / (2.0 * t), im: copysign(t, self.im) };
}

// z^w = e^(w ln z) (principal value); 0^w is 0.
fn Complex.pow(self: *Complex, w: Complex) Complex {
    if self.re == 0.0 && self.im == 0.0 { return Complex { re: 0.0, im: 0.0 }; }
    let l = self.ln();
    let e = w.mul(l);
    return e.exp();
}
