// error: the error type of `Result[i64, *u8]` is `*u8`, but the function returns `Result[i64, i64]`, whose error type is `i64`
import "std/option";
fn get() Result[i64, *u8] { return Result.Err("bad"); }
fn f() Result[i64, i64] { let x = try get(); return Result.Ok(x); }
fn main() { f(); }
