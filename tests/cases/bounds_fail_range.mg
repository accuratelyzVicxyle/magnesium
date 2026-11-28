// Taking a slice checks both ends.
fn middle(xs: []u8, from: i64, to: i64) []u8 { return xs[from..to]; }

fn main() i64 {
    let s: []u8 = "0123456789";
    println(middle(s, 2, 5), " ", middle(s, 0, 10), " [", middle(s, 10, 10), "]");
    println(middle(s, 4, 11));
    println("not reached");
    return 0;
}
