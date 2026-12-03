// Closures: literals, captures by value, closure and fn types, calls through variables,
// parameters, fields, tuple elements and call results, local functions and recursion.

fn apply(f: |i64| i64, x: i64) i64 { return f(x); }
fn apply_fn(f: fn(i64) i64, x: i64) i64 { return f(x); }
fn double(x: i64) i64 { return x * 2; }

fn make_adder(n: i64) |i64| i64 { return |x| x + n; }
fn make_counter_from(start: i64) || i64 { return || start; }

struct Button {
    label: *u8,
    clicks: i64,
    on_click: |*Button| i64,
}

fn count_paths(n: i64) i64 {
    fn walk(i: i64) i64 { // a local function: captures n, calls itself
        if i == n { return 1; }
        if i > n { return 0; }
        return walk(i + 1) + walk(i + 2);
    }
    return walk(0);
}

struct P { x: i32, y: i32 }
enum Shape { Circle(f64), Sq(f64) }

fn main() {
    // captures are copies, made when the closure is created
    var k = 10;
    let add_k = |x: i64| x + k;
    k = 1000;
    println(add_k(5), " ", k);
    println(apply(add_k, 1), " ", apply(double, 21), " ", apply(|x| x * x, 7), " ", apply_fn(|x| x - 1, 7));

    // `fn` literals; a literal that captures nothing is a plain function
    let twice = fn(x: i64) i64 { return 2 * x; };
    let plain: fn(i64) i64 = |x| x + 100;
    println(twice(4), " ", apply_fn(twice, 5), " ", plain(1), " ", apply(plain, 2));

    // returning closures: they keep their captured values after the function returned
    let add3 = make_adder(3);
    let c7 = make_counter_from(7);
    println(add3(4), " ", make_adder(100)(1), " ", c7());

    // closures in struct fields, called like methods
    var b = Button { label: "ok", clicks: 0, on_click: |bt| bt.clicks + 1 };
    b.clicks = b.on_click(&b);
    let bonus = 1000;
    b.on_click = |bt| bt.clicks + bonus;
    println(b.label, " ", b.clicks, " ", b.on_click(&b));

    // tuple elements, array elements
    let pair = (double, |x: i64| x + k);
    println(pair.0(4), " ", pair.1(1));
    let table = [make_adder(1), make_adder(2), make_adder(3)];
    var total = 0;
    for f in table { total += f(10); }
    println(total, " ", table[2](0));

    // local functions and recursion
    println(count_paths(10));
    fn fact(n: i64) i64 { if n <= 1 { return 1; } return n * fact(n - 1); }
    let ff: fn(i64) i64 = fact; // it captures nothing: a plain function
    println(ff(10));

    // capturing values of many kinds
    let f32v: f32 = 1.5;
    let byte: u8 = 200;
    let p = P { x: 3, y: -4 };
    let sh = Shape.Circle(2.0);
    let tu = (7, 'z');
    let text: []u8 = "hello";
    println((|| (f32v as f64) + (byte as f64))(), " ", (|m: i32| p.x * m + p.y)(10), " ", tu.1, " ", (|| text.len)());
    let area = || {
        match sh {
            Shape.Circle(r) => { return 3.0 * r * r; }
            Shape.Sq(s) => { return s * s; }
        }
    };
    println(area());

    // closures inside closures: each level captures what the inner ones need
    let a = 1;
    let lvl1 = |x: i64| {
        let bb = 10;
        let lvl2 = |y: i64| {
            let lvl3 = |z: i64| a + bb + x + y + z;
            return lvl3(1000);
        };
        return lvl2(100);
    };
    println(lvl1(5));
    let curried = |x: i64| |y: i64| x * 10 + y;
    println(curried(4)(2));

    // closures made in a loop each keep that iteration's value
    var fs: [3]|i64| i64;
    for i in 0..3 { fs[i] = |x| x + i * 100; }
    println(fs[0](1), " ", fs[1](1), " ", fs[2](1));

    // the zero value and null
    var g: |i64| i64;
    println(g == null, " ", add_k != null);
    g = |x| x + k;
    if g != null { println(g(1)); }
    g = null;
    println(g == null);

    // shared state through a captured pointer
    var count = 0;
    let pc = &count;
    let incr = || { *pc += 1; return *pc; };
    incr();
    incr();
    println(count, " ", incr());

    // a closure in a defer
    {
        let msg = "deferred";
        defer {
            let show = || println(msg);
            show();
        }
        println("block");
    }
}
