// error: an alignment must be a power of two from 1 to 4096, not 24
align(24) struct S { a: u8 }
fn main() { println(sizeof(S)); }
