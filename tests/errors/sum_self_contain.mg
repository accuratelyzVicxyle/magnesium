// error: enum `List` contains itself by value (use a pointer)
enum List { Nil, Cons(i64, List) }
fn main() { let l = List.Nil; }
