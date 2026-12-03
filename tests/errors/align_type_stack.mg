// error: a value aligned to 64 bytes cannot be on the stack
align(64) struct Line { bytes: [64]u8 }
fn main() {
    var l: Line;
    l.bytes[0] = 1;
}
