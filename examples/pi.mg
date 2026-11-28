// Digits of pi with an integer spigot:   magnesium run examples/pi.mg [DIGITS]
//
// The Rabinowitz-Wagon spigot in base 10000 (after Dik Winter's famous C one-liner):
// pi is held as a mixed-radix number whose digits are repeatedly multiplied by 10000
// and normalized from right to left; every pass releases the next four decimal digits.
// Only 64-bit integer arithmetic is used. Time grows with the square of the digit count
// (10000 digits take about a second).

const BASE = 10000;

fn main(argc: i64, argv: **u8) i64 {
    var n = 1000;                          // digits after the decimal point
    if argc > 1 { n = parse_int(argv[1]); }
    if n < 1 || n > 1000000 {
        eprint("usage: pi [DIGITS]   (1 to 1000000)\n");
        return 1;
    }
    // each pass yields 4 digits and consumes 14 terms; compute a few spare digits so that
    // a late carry can still reach the last digit we print
    let chunks = (n + 1) / 4 + 3;
    var c = chunks * 14;
    let f: *i64 = alloc((c + 1) * sizeof(i64));
    defer free(f);
    for i in 0..c + 1 { f[i] = BASE / 5; }
    let digits: *u8 = alloc(chunks * 4 + 8);
    defer free(digits);
    var nd = 0;
    var e = 0;
    while c > 0 {
        var d = 0;
        var g = c * 2;
        var b = c;
        loop {
            d += f[b] * BASE;
            g -= 1;
            f[b] = d % g;
            d /= g;
            g -= 1;
            b -= 1;
            if b == 0 { break; }
            d *= b;
        }
        var chunk = e + d / BASE;
        e = d % BASE;
        // a chunk can reach 10000: carry into the digits already produced
        if chunk >= BASE {
            chunk -= BASE;
            var k = nd - 1;
            while digits[k] == 9 {
                digits[k] = 0;
                k -= 1;
            }
            digits[k] += 1;
        }
        digits[nd] = (chunk / 1000) as u8;
        digits[nd + 1] = (chunk / 100 % 10) as u8;
        digits[nd + 2] = (chunk / 10 % 10) as u8;
        digits[nd + 3] = (chunk % 10) as u8;
        nd += 4;
        c -= 14;
    }
    // digits[0] is the leading 3
    print_char('3');
    print_char('.');
    for i in 1..n + 1 {
        print_char(digits[i] + '0');
        if i % 64 == 0 && i != n { print_char('\n'); print("  "); }
    }
    print_char('\n');
    return 0;
}
