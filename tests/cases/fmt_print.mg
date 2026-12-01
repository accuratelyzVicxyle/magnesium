// printf / printfln: placeholders, specs, and the same default forms as println.
struct Pair { a: i64, b: i64 }

enum Color { Red, Green = 5, Blue }

fn get(n: i64) i64 {
    print("<get ", n, ">");
    return n;
}

fn main() {
    // `{}` prints exactly what println prints, for every printable type
    let i: i64 = -1234567;
    let u: u64 = 18446744073709551615;
    let small: i8 = -128;
    let byte: u8 = 200;
    let f = 2.5;
    let g: f32 = 0.1;
    let s = "text";
    var arr: [8]u8;
    arr[0] = 'h';
    arr[1] = 'i';
    let sl: []u8 = "bytes";
    let p = Pair { a: 1, b: 2 };
    let pa = &p;
    printfln("{} {} {} {} {} {} {} {} {} {} {}", i, u, small, byte, f, g, s, &arr, sl, true, Color.Green);
    println(i, " ", u, " ", small, " ", byte, " ", f, " ", g, " ", s, " ", &arr, " ", sl, " ", true, " ", Color.Green);
    printfln("{}", pa == pa);
    printfln("{} {} {} {} {}", 1.0e20, 0.000001, -0.0, 123456789.125, 1.0 / 3.0);
    println(1.0e20, " ", 0.000001, " ", -0.0, " ", 123456789.125, " ", 1.0 / 3.0);

    // literal braces, no arguments, printf without a newline
    printfln("{{}} {{x}} }}{{");
    printf("no newline");
    printf(" ... {}\n", "then one");
    printfln("100%d is not a placeholder");

    // width and alignment
    printfln("[{:6}] [{:<6}] [{:^6}] [{:>6}]", 42, 42, 42, 42);
    printfln("[{:6}] [{:<6}] [{:^6}] [{:>6}]", "ab", "ab", "ab", "ab");
    printfln("[{:-<7}] [{:*^7}] [{:.>7}] [{:_^8}]", 1, "mid", true, -5);
    printfln("[{:3}] [{:1}] [{:0}]", 12345, "toolong", 7);

    // signs, zero padding, bases
    printfln("[{:+}] [{:+}] [{:+}] [{:05}] [{:+06}] [{:05}]", 5, -5, 0, -42, 42, 0);
    printfln("[{:x}] [{:X}] [{:#x}] [{:#X}] [{:08x}] [{:#010x}]", 48879, 48879, 48879, 48879, 48879, 48879);
    printfln("[{:b}] [{:#b}] [{:o}] [{:#o}] [{:#018b}]", 10, 10, 64, 64, 5);
    printfln("[{:d}] [{:+d}] [{:x}] [{:x}] [{:x}] [{:b}]", -9, 9, -1 as i8, -1 as i16, -1 as i32, -2 as i8);
    printfln("[{:x}] [{:X}] [{:x}]", u, byte, 0);

    // characters
    printfln("[{:c}{:c}{:c}] [{:3c}] [{:<3c}|]", 'a', 66, 99 as u8, 'x', 'y');

    // floats: precision is print_fixed's, the default print_float's
    printfln("[{:.0}] [{:.1}] [{:.2}] [{:.3}] [{:.6}]", 2.5, 2.25, 3.14159, -1.0005, 0.1);
    printfln("[{:8.2}] [{:<8.2}] [{:^9.1}] [{:08.3}] [{:+.2}] [{:+08.1}]", 3.14159, 3.14159, 2.5, -3.14159, 1.0, 2.0);
    printfln("[{:.30}] [{:.2}] [{}] [{:.1}]", 1.5, 1.0e25, 2.0e15, -0.04);
    let nan = 0.0 / 0.0;
    let inf = 1.0 / 0.0;
    printfln("[{}] [{:6}] [{:<6}] [{:+}] [{:06}] [{:.2}]", nan, nan, inf, inf, -inf, -inf);

    // text: precision cuts, width counts code points
    printfln("[{:.3}] [{:.0}] [{:.10}] [{:6.2}] [{:>6.4}]", "abcdef", "abc", "ab", "abcdef", "abcdef");
    printfln("[{:6}] [{:>6}] [{:.2}] [{:^7}]", "héé", "naïve", "ñandú", "€");
    printfln("[{:7}] [{:.3}] [{:>8}]", sl, sl, &arr);
    printfln("[{:6}] [{:>6}] [{:^7}]", false, true, true);

    // pointers: 0x... by default, plain hex with x
    let np: *i64 = null;
    printfln("{} {:x} {:#x} {:18} {:#06x}", np, np, np, np, np);

    // arguments are evaluated (and printed) left to right, one at a time, like println
    printfln("a={} b={} c={}", get(1), get(2), get(3));
    printfln("{:>4}|{:<4}|", get(4), get(5));

    // a constant as the format string
    printfln(ROW, "x", 1, 2.5);
}

const ROW = "{:<4}|{:>3}|{:6.2}|";
