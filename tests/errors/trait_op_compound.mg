// error: operator `*` cannot be applied to `P` and `P`: `P` does not implement `Mul`
struct P { x: i64 }
impl Add for P { fn add(self: P, o: P) P { return P { x: self.x + o.x }; } }
fn main() {
    var a = P { x: 1 };
    a += a;
    a *= a;
}
