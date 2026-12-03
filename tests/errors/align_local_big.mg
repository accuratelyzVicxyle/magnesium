// error: a local variable can be aligned to at most 16 bytes
fn main() {
    align(64) var buf: [64]u8;
    buf[0] = 1;
}
