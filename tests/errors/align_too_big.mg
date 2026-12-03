// error: an alignment must be a power of two from 1 to 4096, not 8192
align(8192) var g: u8;
fn main() { g = 1; }
