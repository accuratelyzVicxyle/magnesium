// More closures: capturing `self`, pattern bindings and loop variables; `try` and `defer` in
// closure bodies; closures in globals and in returned structs; local functions inside closures
// and closures inside local functions; aggregate results of recursive local functions.
import "std/option";
import "std/vec";

struct Counter { name: *u8, step: i64 }

// a closure that captures `self` (a pointer): it sees later changes of the counter
fn Counter.stepper(self: *Counter) |i64| i64 { return |x| x + self.step; }

struct Widget { id: i64, on_event: |i64| *u8 }

fn make_widget(id: i64, label: *u8) Widget {
    return Widget { id: id, on_event: |code| if_code(code, label) };
}

fn if_code(code: i64, label: *u8) *u8 {
    if code == 0 { return "none"; }
    return label;
}

var g_handler: |i64| i64;

fn install(k: i64) { g_handler = |x| x * k; }

fn parse_digit(c: u8) Option[i64] {
    if c >= '0' && c <= '9' { return Option.Some((c - '0') as i64); }
    return Option.None;
}

fn twice[T](x: T) (T, T) { return (x, x); }

fn main() {
    var c = Counter { name: "c", step: 1 };
    let s = c.stepper();
    c.step = 10;
    println(s(5)); // 15: the closure holds the pointer, not a copy of the counter

    // pattern bindings and loop variables
    let o = Option.Some(7);
    if o is Some(v) {
        let add_v = |x: i64| x + v;
        println(add_v(1));
    }
    match o {
        Some(w) => {
            let mul = || w * 3;
            println(mul());
        }
        None => { }
    }
    var fs = Vec[|i64| i64].new();
    for x in [1, 2, 3] { fs.push(|y| x * 100 + y); }
    var total = 0;
    for f in fs.items() { total += f(0); }
    println(total);

    // `try` and `defer` inside closures
    let digits_sum = fn(s: []u8) Option[i64] {
        var sum = 0;
        for ch in s { sum += try parse_digit(ch); }
        return Option.Some(sum);
    };
    println(digits_sum("1234").unwrap(), " ", digits_sum("12x4").is_none());
    var log = Vec[i64].new();
    let pl = &log;
    let with_defer = |x: i64| {
        defer { pl.push(x); }
        return x * 2;
    };
    println(with_defer(21), " ", log.len());

    // a closure stored in a global, used after the function that made it returned
    install(6);
    println(g_handler(7));

    // closures in structs returned from functions
    let w = make_widget(1, "clicked");
    println(w.on_event(0), " ", w.on_event(1));

    // a local function inside a closure, and a closure inside a local function
    let outer = |n: i64| {
        fn down(i: i64) i64 {
            if i == 0 { return 0; }
            return n + down(i - 1);
        }
        return down(3);
    };
    println(outer(5));
    let base = 1000;
    fn with_inner(k: i64) i64 {
        let inner = |j: i64| j + k + base;
        return inner(1);
    }
    println(with_inner(20));

    // a recursive local function with captures and an aggregate result
    let scale = 2;
    fn build(n: i64) (i64, i64) {
        if n == 0 { return (0, 1); }
        let (a, b) = build(n - 1);
        return (a + scale, b * scale);
    }
    let (sa, sb) = build(5);
    println(sa, " ", sb);

    // captured arrays and sum values; a closure as a generic argument
    let arr = [1, 2, 3, 4];
    let opt = Option.Some(9);
    let use_both = || arr[3] + opt.unwrap_or(0);
    println(use_both());
    let (f1, f2) = twice(|x: i64| x - base);
    println(f1(1), " ", f2(2));

    // the callee is copied before arguments that are calls run: they cannot change it
    var h: |i64| i64 = |x| x + 1;
    let ph = &h;
    let r = h(reset(ph));
    println(r, " ", h(0));
}

fn reset(p: *|i64| i64) i64 {
    *p = |x| x + 100;
    return 1;
}
