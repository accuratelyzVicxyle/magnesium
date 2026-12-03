// error: `try` works on enums shaped like `Option` (`Some(T)`, `None`) or `Result` (`Ok(T)`, `Err(E)`); `Shape` is neither
enum Shape { Circle(f64), Empty }
fn f(s: Shape) i64 { let x = try s; return 0; }
fn main() { f(Shape.Empty); }
