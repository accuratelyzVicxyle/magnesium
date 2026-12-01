// error: did you mean `length`?
struct Line { length: i64 }
fn main() { let l = Line { length: 3 }; println(l.lenght); }
