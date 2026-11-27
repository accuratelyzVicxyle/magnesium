// Xorshift PRNG stream: 64-bit integer shifts and xors.
fn main() {
    var x: u64 = 88172645463325252;
    var sum: u64 = 0;
    for i in 0..1_000_000_000 {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        sum += x & 0xff;
    }
    println(sum);
}
