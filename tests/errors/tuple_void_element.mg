// error: a tuple element cannot be `void`
fn nothing() {}
fn main() { let t = (1, nothing()); }
