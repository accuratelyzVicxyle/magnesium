// error: division by zero in constant expression
// Declarations whose own error is reported once: using them later is silent. (Errors come
// in the order the compiler checks things: enum values, type aliases, structs, functions,
// globals, then function bodies.)
struct Body { pos: Vec3, mass: f64 }

fn weigh(b: *Body) f64 { return b.mass * 9.81; }

fn broken(x: Missing) i64 { return 0; }

var counter: Nope = 0;

type Alias = *Unknown;

enum E { A = 1 / 0, B }

fn main() {
    var b: Body;
    println(weigh(&b));
    println(broken(1));
    counter += 1;
    var p: Alias;
    let e = E.B;
    println(undefined_here);
}
