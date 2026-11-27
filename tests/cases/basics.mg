const LIMIT = 10;
const SCALE: f64 = 2.5;
const MASK = 0xff << 8;

var counter: i64 = 0;
var table: [4]i32 = [10, 20, 30, 40];
var greeting = "hi";

enum Color { Red, Green = 5, Blue }

fn fib(n: i64) i64 {
    if n < 2 { return n; }
    return fib(n - 1) + fib(n - 2);
}

fn bump() i64 {
    counter += 1;
    return counter;
}

fn classify(c: i32) *u8 {
    if c == Color.Red { return "red"; }
    else if c == Color.Green { return "green"; }
    else { return "other"; }
}

fn main() i64 {
    // integers, inference, literal typing
    let a = 7;
    let b: i32 = 3;
    let c: u8 = 250;
    var d: u8 = c + 10;          // wraps to 4
    println(a, " ", b, " ", d);
    println(a / 2, " ", a % 4, " ", -a);
    println(1 + b * 2);
    println(1 as u64 << 40);
    println(MASK);

    // floats
    let x = 1.5;
    let y: f32 = 0.25;
    println(x * SCALE, " ", y, " ", x / 4.0);
    let half: f64 = 1 / 2;
    println(half);

    // casts
    println(300 as u8, " ", -1 as i8 as i64, " ", 7 as f64 / 2.0);
    println(3.99 as i32);
    println(-1 as i32 as u32);

    // bools and short circuit
    let t = true;
    let f = !t;
    if t && !f || bump() == 99 { println("short-circuit ok"); }
    println(counter);
    if f && bump() == 1 { println("bad"); }
    if f || bump() == 1 { println("bumped"); }
    println(counter);

    // loops
    var sum = 0;
    for i in 0..LIMIT { sum += i; }
    println(sum);
    var n = 0;
    while n < 100 {
        n += 7;
        if n % 2 == 0 { continue; }
        if n > 50 { break; }
    }
    println(n);
    var k: u32 = 0;
    loop {
        k += 1;
        if k == 5 { break; }
    }
    println(k);
    for i in 2..5 as u8 { print(i, " "); }
    println("");

    // bit ops
    println(6 & 3, " ", 6 | 3, " ", 6 ^ 3, " ", ~6);
    println(-16 >> 2, " ", 1 << 10);
    let ub: u8 = 0x80;
    println(ub >> 3);

    // globals, enums, chars, strings
    table[1] += 2;
    println(table[1], " ", table[3]);
    println(classify(Color.Red), " ", classify(Color.Green), " ", classify(Color.Blue));
    print(Color.Blue, " ");
    print_char('A' + 2);
    println(" ", greeting);
    println(fib(20));
    println(sizeof(i32), " ", sizeof([10]f64));
    return 0;
}
