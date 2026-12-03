// error: `volatile_load` needs a pointer, found `i64`
fn main() { let x = 1; let y = volatile_load(x); }
