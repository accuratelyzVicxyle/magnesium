// The minimum value divided by -1 overflows: SIGFPE (exit status 136), at 32 and 64 bits.
var m: i32 = -2147483648;
var minus_one: i32 = -1;
var big: i64 = -9223372036854775807;

fn main() i64 {
    // dividing near the minimum, but not overflowing, works
    println(m / 2, " ", m % 3, " ", (m + 1) / minus_one, " ", big / (minus_one as i64), " ", (big - 1) % 7);
    flush();
    let q = m / minus_one;
    println("not reached ", q);
    flush();
    return 0;
}
