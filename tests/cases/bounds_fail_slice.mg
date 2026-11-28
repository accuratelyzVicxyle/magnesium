// Indexing a slice past its length fails even though the array behind it is larger.
fn nth(xs: []i32, i: i64) i32 { return xs[i]; }

fn main() i64 {
    var a: [8]i32 = [1, 2, 3, 4, 5, 6, 7, 8];
    let part = a[2..5];
    println(nth(part, 0), " ", nth(part, 2));
    println(nth(part, 3));
    println("not reached");
    return 0;
}
