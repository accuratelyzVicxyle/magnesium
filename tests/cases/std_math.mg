// std/math: elementary functions, rounding, classification and integer helpers.
// Float results are printed to a few digits that are far from a rounding boundary, and
// accuracy is checked against correctly rounded reference values (computed with mpmath).
import "std/math";
import "std/complex";

var checked: i64;
var failed: i64;
var worst: i64;

// Distance in units in the last place between two finite doubles.
fn ulp_dist(a: f64, b: f64) i64 {
    var ia = f64_bits(a) as i64;
    var ib = f64_bits(b) as i64;
    if ia < 0 { ia = (0x8000000000000000 as i64) - ia; }   // map to a monotonic integer line
    if ib < 0 { ib = (0x8000000000000000 as i64) - ib; }
    return abs(ia - ib);
}

fn check(name: *u8, got: f64, want: f64) {
    checked += 1;
    let d = ulp_dist(got, want);
    if d > worst { worst = d; }
    if d > 2 {
        failed += 1;
        println("FAIL ", name, ": got ", got, " want ", want, " (", d, " ulp)");
    }
}

fn show(name: *u8, x: f64) {
    print(name, " = ");
    if is_nan(x) { println("nan"); return; }
    if signbit(x) && x == 0.0 { println("-0"); return; }
    print_fixed(x, 10);
    println("");
}

fn showc(name: *u8, z: Complex) {
    print(name, " = ");
    print_fixed(z.re, 9);
    print(" ");
    print_fixed(z.im, 9);
    println("i");
}

fn main() i64 {
    // ---- constants and values printed to 10 decimals
    show("PI", PI);
    show("EULER", EULER);
    show("TAU", TAU);
    show("sin(1)", sin(1.0));
    show("cos(1)", cos(1.0));
    show("tan(0.5)", tan(0.5));
    show("asin(0.5)", asin(0.5));
    show("acos(-0.5)", acos(-0.5));
    show("atan(1)", atan(1.0));
    show("atan2(-1, -1)", atan2(-1.0, -1.0));
    show("exp(1)", exp(1.0));
    show("exp(-3)", exp(-3.0));
    show("exp2(0.5)", exp2(0.5));
    show("expm1(0.001)", expm1(0.001));
    show("ln(10)", ln(10.0));
    show("log2(3)", log2(3.0));
    show("log10(2)", log10(2.0));
    show("log1p(0.5)", log1p(0.5));
    show("pow(2, 0.5)", pow(2.0, 0.5));
    show("pow(1.5, -2.25)", pow(1.5, -2.25));
    show("cbrt(10)", cbrt(10.0));
    show("hypot(1, 2)", hypot(1.0, 2.0));
    show("sinh(1)", sinh(1.0));
    show("cosh(1)", cosh(1.0));
    show("tanh(0.5)", tanh(0.5));
    show("asinh(1)", asinh(1.0));
    show("acosh(2)", acosh(2.0));
    show("atanh(0.5)", atanh(0.5));

    // ---- exact results
    println("exp(0)=", exp(0.0), " ln(1)=", ln(1.0), " log2(1024)=", log2(1024.0), " log10(1e5)=", log10(100000.0));
    println("pow(2,10)=", pow(2.0, 10.0), " pow(-2,3)=", pow(-2.0, 3.0), " pow(9,0.5)=", pow(9.0, 0.5), " cbrt(-27)=", cbrt(-27.0));
    println("exp2(-3)=", exp2(-3.0), " hypot(5,12)=", hypot(5.0, 12.0), " sqrt(2)^2=", sqrt(2.0) * sqrt(2.0));
    println("round: ", round(2.5), " ", round(-2.5), " ", round(0.49999999999999994), " ", round(-0.4), " ", round(1e300));
    println("floor/ceil/trunc(-2.5): ", floor(-2.5), " ", ceil(-2.5), " ", trunc(-2.5), "  (2.5): ", floor(2.5), " ", ceil(2.5), " ", trunc(2.5));
    println("fmod: ", fmod(10.5, 3.0), " ", fmod(-10.5, 3.0), " ", fmod(10.5, -3.0), " ", fmod(1e300, 7.0), " ", fmod(5.0, 0.75));
    var e = 0;
    let m = frexp(48.0, &e);
    println("frexp(48) = ", m, " * 2^", e, "  ldexp(0.75, 6) = ", ldexp(0.75, 6), "  ldexp(1, -1074) > 0: ", ldexp(1.0, -1074) > 0.0);
    println("copysign(3,-1)=", copysign(3.0, -1.0), " fclamp(7.5,0,5)=", fclamp(7.5, 0.0, 5.0), " fabs(-0)=", signbit(fabs(-0.0)));

    // ---- special values
    show("sin(inf)", sin(F64_INF));
    show("ln(0)", ln(0.0));
    show("ln(-1)", ln(-1.0));
    show("sqrt(-1)", sqrt(-1.0));
    show("exp(1000)", exp(1000.0));
    show("exp(-1000)", exp(-1000.0));
    show("atan(-inf)", atan(-F64_INF));
    show("atan2(0, -1)", atan2(0.0, -1.0));
    show("atan2(-0, -1)", atan2(-0.0, -1.0));
    show("pow(-8, 1/3)", pow(-8.0, 1.0 / 3.0));
    show("pow(0, -1)", pow(0.0, -1.0));
    show("pow(-0, -1)", pow(-0.0, -1.0));
    show("pow(nan, 0)", pow(F64_NAN, 0.0));
    show("pow(1, nan)", pow(1.0, F64_NAN));
    show("pow(-1, inf)", pow(-1.0, F64_INF));
    show("asin(2)", asin(2.0));
    show("tanh(inf)", tanh(F64_INF));
    show("sin(-0)", sin(-0.0));
    show("tan(-0)", tan(-0.0));
    show("cbrt(-0)", cbrt(-0.0));
    show("round(-0.3)", round(-0.3));
    show("trunc(-0.5)", trunc(-0.5));
    show("fmod(1, 0)", fmod(1.0, 0.0));
    show("hypot(inf, nan)", hypot(F64_INF, F64_NAN));
    println("is_nan: ", is_nan(F64_NAN), " ", is_nan(1.0), "  is_inf: ", is_inf(-F64_INF), " ", is_inf(F64_MAX),
            "  is_finite: ", is_finite(F64_MAX), " ", is_finite(F64_INF), " ", is_finite(F64_NAN));
    print("bits(1.0) = ");
    print_hex(f64_bits(1.0));
    println("  from_bits(0x4000000000000000) = ", f64_from_bits(0x4000000000000000));

    // ---- accuracy against correctly rounded references
    check("sin(0.5)", sin(0.5), 0.479425538604203);
    check("sin(3.0)", sin(3.0), 0.1411200080598672);
    check("sin(-100.0)", sin(-100.0), 0.5063656411097588);
    check("sin(1000000.0)", sin(1000000.0), -0.34999350217129294);
    check("sin(1e+22)", sin(1e+22), -0.8522008497671888);
    check("sin(1e+300)", sin(1e+300), -0.8178819121159085);
    check("sin(3.141592653589793)", sin(3.141592653589793), 1.2246467991473532e-16);
    check("cos(0.5)", cos(0.5), 0.8775825618903728);
    check("cos(1.5707963267948966)", cos(1.5707963267948966), 6.123233995736766e-17);
    check("cos(10000000000.0)", cos(10000000000.0), 0.873119622676856);
    check("cos(-1e+200)", cos(-1e+200), 0.7650518214752429);
    check("tan(1.0)", tan(1.0), 1.5574077246549023);
    check("tan(1.5707963267948966)", tan(1.5707963267948966), 1.633123935319537e+16);
    check("tan(-7.5)", tan(-7.5), -2.706013866772691);
    check("tan(1e+100)", tan(1e+100), -0.4116229628832498);
    check("asin(0.3)", asin(0.3), 0.3046926540153975);
    check("asin(-0.99)", asin(-0.99), -1.4292568534704693);
    check("acos(0.3)", acos(0.3), 1.2661036727794992);
    check("acos(-0.99)", acos(-0.99), 3.000053180265366);
    check("atan(0.3)", atan(0.3), 0.2914567944778671);
    check("atan(-50.0)", atan(-50.0), -1.550798992821746);
    check("atan(1e+20)", atan(1e+20), 1.5707963267948966);
    check("atan2(1.0, -2.0)", atan2(1.0, -2.0), 2.677945044588987);
    check("atan2(-3.0, -0.5)", atan2(-3.0, -0.5), -1.7359450042095235);
    check("atan2(1e-300, 1e+300)", atan2(1e-300, 1e+300), 0.0);
    check("sinh(0.1)", sinh(0.1), 0.10016675001984403);
    check("sinh(-5.0)", sinh(-5.0), -74.20321057778875);
    check("sinh(700.0)", sinh(700.0), 5.0711602736750225e+303);
    check("cosh(2.0)", cosh(2.0), 3.7621956910836314);
    check("cosh(-700.0)", cosh(-700.0), 5.0711602736750225e+303);
    check("tanh(0.3)", tanh(0.3), 0.2913126124515909);
    check("tanh(-3.0)", tanh(-3.0), -0.9950547536867305);
    check("asinh(2.5)", asinh(2.5), 1.6472311463710958);
    check("acosh(3.0)", acosh(3.0), 1.762747174039086);
    check("atanh(0.75)", atanh(0.75), 0.9729550745276566);
    check("exp(1.0)", exp(1.0), 2.718281828459045);
    check("exp(-20.5)", exp(-20.5), 1.2501528663867426e-09);
    check("exp(700.0)", exp(700.0), 1.0142320547350045e+304);
    check("exp(-740.0)", exp(-740.0), 4.2e-322);
    check("exp2(0.3)", exp2(0.3), 1.2311444133449163);
    check("exp2(-1070.5)", exp2(-1070.5), 5.4e-323);
    check("expm1(1e-10)", expm1(1e-10), 1.00000000005e-10);
    check("expm1(-0.7)", expm1(-0.7), -0.5034146962085905);
    check("ln(2.0)", ln(2.0), 0.6931471805599453);
    check("ln(1e-300)", ln(1e-300), -690.7755278982137);
    check("ln(1.0000000001)", ln(1.0000000001), 1.000000082690371e-10);
    check("log2(10.0)", log2(10.0), 3.321928094887362);
    check("log2(3e-310)", log2(3e-310), -1028.212746914361);
    check("log10(2.0)", log10(2.0), 0.3010299956639812);
    check("log10(1e+250)", log10(1e+250), 250.0);
    check("log1p(1e-12)", log1p(1e-12), 9.999999999995e-13);
    check("log1p(3.5)", log1p(3.5), 1.5040773967762742);
    check("pow(2.0, 0.5)", pow(2.0, 0.5), 1.4142135623730951);
    check("pow(10.0, -3.3)", pow(10.0, -3.3), 0.0005011872336272725);
    check("pow(1.0000001, 100000000.0)", pow(1.0000001, 100000000.0), 22026.454910182532);
    check("pow(-2.5, 7.0)", pow(-2.5, 7.0), -610.3515625);
    check("pow(0.3, 600.0)", pow(0.3, 600.0), 1.873927704e-314);
    check("cbrt(2.0)", cbrt(2.0), 1.2599210498948732);
    check("cbrt(-1e-300)", cbrt(-1e-300), -1e-100);
    check("hypot(3e+200, 4e+200)", hypot(3e+200, 4e+200), 4.9999999999999995e+200);
    check("hypot(1e-300, 2e-310)", hypot(1e-300, 2e-310), 1e-300);
    println(checked, " reference checks, ", failed, " failed, worst ", worst, " ulp");

    // ---- identities over many arguments
    var bad = 0;
    var x = -50.0;
    while x < 50.0 {
        let s = sin(x);
        let c = cos(x);
        if fabs(s * s + c * c - 1.0) > 4.0e-16 { bad += 1; }
        if fabs(ln(exp(x / 10.0)) - x / 10.0) > 1.0e-15 * (1.0 + fabs(x)) { bad += 1; }
        if fabs(atan(tan(x / 40.0)) - x / 40.0) > 4.0e-16 { bad += 1; }
        if fabs(cbrt(x) * cbrt(x) * cbrt(x) - x) > 1.0e-14 * (1.0 + fabs(x)) { bad += 1; }
        if fabs(pow(fabs(x) + 1.0, 1.5) - sqrt(fabs(x) + 1.0) * (fabs(x) + 1.0)) > 1.0e-13 * (fabs(x) + 1.0) * (fabs(x) + 1.0) { bad += 1; }
        x += 0.01171875;
    }
    println("identity failures: ", bad);

    // ---- integers
    println("abs/min/max/clamp: ", abs(-9), " ", min(3, -4), " ", max(3, -4), " ", clamp(17, 0, 10), " ", clamp(-3, 0, 10));
    println("gcd: ", gcd(84, -36), " ", gcd(0, 0), "  lcm: ", lcm(4, 6), " ", lcm(-21, 6), " ", lcm(0, 5));
    println("isqrt: ", isqrt(0), " ", isqrt(15), " ", isqrt(16), " ", isqrt(1000000007), " ", isqrt(9223372036854775807), " ", isqrt(-4));
    var isq_bad = 0;
    for i in 0..5000 {
        let n = i * i * 7919 + i;
        let r = isqrt(n);
        if r * r > n || (r + 1) * (r + 1) <= n { isq_bad += 1; }
    }
    println("isqrt failures: ", isq_bad);
    println("ipow: ", ipow(3, 13), " ", ipow(-2, 63), " ", ipow(2, 64), " ", ipow(7, 0), " ", ipow(2, -1), " ", ipow(-1, -3), " ", ipow(10, 19));
    println("powi: ", powi(2.0, 10), " ", powi(2.0, -2));

    // ---- std/complex
    let a = Complex.new(1.0, 2.0);
    let b = Complex.new(-3.0, 0.5);
    showc("a*b", a.mul(b));
    showc("a/b", a.div(b));
    showc("exp(a)", a.exp());
    showc("ln(b)", b.ln());
    showc("sqrt(b)", b.sqrt());
    showc("a^b", a.pow(b));
    showc("polar(2, pi/3)", Complex.polar(2.0, PI / 3.0));
    let big = Complex.new(1e300, 1e300);
    showc("big/big", big.div(Complex.new(2e300, 1e300)));
    print("|a| = ");
    print_fixed(a.abs(), 9);
    print("  arg(b) = ");
    print_fixed(b.arg(), 9);
    println("");
    return 0;
}
