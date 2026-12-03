// error: `.0` is an element of a tuple, but this value has type `P`
struct P { x: i64 }
fn main() {
    let p = P { x: 1 };
    println(p.0);
}
