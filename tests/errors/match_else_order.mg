// error: the `else` arm must come last
fn main() { let x = 1; match x { else => { } 1 => { } } }
