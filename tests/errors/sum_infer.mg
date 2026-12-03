// error: cannot infer the type parameter `T` of `Option` for `Option.None`; write `Option[...].None` or give the expected type (`let x: Option[...] = ...`)
import "std/option";
fn main() { let n = Option.None; }
