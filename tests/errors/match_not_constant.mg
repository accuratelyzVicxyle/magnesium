// error: match patterns must be compile-time constants
fn main() { let x = 1; let y = 2; match x { y => { } } }
