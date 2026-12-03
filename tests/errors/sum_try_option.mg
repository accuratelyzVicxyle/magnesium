// error: a `None` can only be passed on by a function that returns an Option-like enum (`Some(T)`, `None`), not `i64`
import "std/option";
fn get() Option[i64] { return Option.Some(1); }
fn f() i64 { let x = try get(); return x; }
fn main() { f(); }
