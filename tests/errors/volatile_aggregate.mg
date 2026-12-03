// error: volatile accesses are for integers, bools, floats and pointers, not `[4]u8`
var a: [4]u8;
fn main() { volatile_store(&a, a); }
