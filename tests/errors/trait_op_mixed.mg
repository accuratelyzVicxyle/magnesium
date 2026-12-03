// error: mismatched types for `+`: `P` and `i64`
struct P { x: i64 }
impl Add for P { fn add(self: P, o: P) P { return P { x: self.x + o.x }; } }
fn main() {
    let a = P { x: 1 };
    let b = a + 1;
}
