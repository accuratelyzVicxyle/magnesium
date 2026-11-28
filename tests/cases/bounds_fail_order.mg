// A slice whose start is past its end is rejected, on raw pointers too.
fn cut(p: *u8, from: i64, to: i64) []u8 { return p[from..to]; }

fn main() i64 {
    let p: *u8 = "abcdefgh";
    println(cut(p, 1, 4), " ", cut(p + 4, -2, 2), " [", cut(p, 3, 3), "]");
    println(cut(p, 5, 2));
    println("not reached");
    return 0;
}
