// Function literals `fn(x: T) R { ... }` where a generic's type parameter comes from their result
// (the first closure of the program is one), and function literals in every position.
import "std/option";
import "std/vec";

fn apply2[T, U](x: T, f: |T| U) U { return f(x); }

fn main() {
    let o = Option.Some(4).map(fn(x: i64) i64 { return x + 1; });
    println(o.unwrap());
    let s = apply2(3, fn(x: i64) bool { return x > 2; });
    println(s);
    let base = 10;
    let r: Result[i64, *u8] = Result.Ok(5);
    let r2 = r.map(fn(v: i64) f64 {
        if v > base { return 1.5; }
        return v as f64 / 2.0;
    });
    println(r2.unwrap());
    var v = Vec[i64].new();
    for x in [3, 1, 2] { v.push(x); }
    v.sort(fn(a: i64, b: i64) bool { return a > b; });
    for x in v.items() { print(x, " "); }
    println();
    let inc = fn(x: i64) i64 { return x + 1; }; // captures nothing: a plain fn(i64) i64
    let f: fn(i64) i64 = inc;
    println(f(41));
}
