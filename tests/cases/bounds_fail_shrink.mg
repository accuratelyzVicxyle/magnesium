// `for i in 0..s.len` proves `s[i]` only while `s` stays the same slice.
fn main() i64 {
    var data: [6]i64 = [1, 2, 3, 4, 5, 6];
    var s = data[..];
    var seen = 0;
    for i in 0..s.len { seen += s[i]; }       // provably in range: no check needed
    println(seen);
    for i in 0..s.len {
        println("s[", i, "] = ", s[i], " of ", s.len);
        if i == 2 { s = s[..3]; }             // the loop still runs to the old length
    }
    println("not reached");
    return 0;
}
