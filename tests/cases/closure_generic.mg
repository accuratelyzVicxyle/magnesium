// Closures and generics: generic functions taking and returning closures, closures inside
// generic functions (one per instance), closure types as type arguments, inference of type
// parameters from a closure's parameter and result types.
import "std/option";
import "std/vec";

fn apply_twice[T](f: |T| T, x: T) T { return f(f(x)); }

fn map_all[T, U](xs: []T, f: |T| U) Vec[U] {
    var out = Vec[U].new();
    for x in xs { out.push(f(x)); }
    return out;
}

fn fold[T, A](xs: []T, init: A, f: |A, T| A) A {
    var acc = init;
    for x in xs { acc = f(acc, x); }
    return acc;
}

fn count_if[T](xs: []T, keep: |T| bool) i64 {
    var n = 0;
    for x in xs { if keep(x) { n += 1; } }
    return n;
}

// a closure in a generic function: captures a value of type T
fn constant[T](x: T) || T { return || x; }

// composing closures: a closure cannot hold another closure (64 bytes each), so the two are
// copied to memory that lives as long as the result and captured by pointer
fn compose[A, B, C](f: |A| B, g: |B| C) |A| C {
    let fg: *(|A| B, |B| C) = alloc(sizeof((|A| B, |B| C)));
    *fg = (f, g);
    return |x| fg.1(fg.0(x));
}

struct Counter[T] { items: Vec[T], on_add: |T| }

fn Counter[T].add(self: *Counter[T], x: T) {
    self.items.push(x);
    self.on_add(x);
}

fn main() {
    let inc = |x: i64| x + 1;
    println(apply_twice(inc, 5), " ", apply_twice(|s: f64| s * s, 3.0), " ", apply_twice(|s| s * 10, 2));
    let xs = [1, 2, 3, 4];
    let k = 10;
    let ys = map_all(xs[..], |x| x * k);
    for y in ys.items() { print(y, " "); }
    let names = map_all(xs[..], |x| x % 2 == 0);
    for b in names.items() { print(b, " "); }
    println();
    println(fold(xs[..], 0, |acc, x| acc + x * x), " ", fold(xs[..], 1.0, |acc, x| acc * x as f64 / 2.0));
    let limit = 2;
    println(count_if(xs[..], |x| x > limit), " ", count_if(["a", "bb", "ccc"][..], |s| s[1] != 0));
    let c1 = constant(42);
    let c2 = constant("text");
    let c3 = constant((1, 2.5));
    println(c1(), " ", c2(), " ", c3().1);
    let twice_then_check = compose(|x: i64| x * 2, |y: i64| y > 5);
    println(twice_then_check(2), " ", twice_then_check(3));
    var total = 0;
    let pt = &total;
    var c = Counter[i64] { items: Vec[i64].new(), on_add: |x| *pt += x };
    c.add(5);
    c.add(7);
    println(total, " ", c.items.len());
    var handlers = Vec[|i64| i64].new();
    for i in 1..4 { handlers.push(|x| x * i); }
    var sum = 0;
    for h in handlers.items() { sum += h(10); }
    println(sum);
    let maybe: Option[|i64| i64] = Option.Some(inc);
    if maybe is Some(f) { println(f(99)); }
}
