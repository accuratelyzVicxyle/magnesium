// `while i < n` proves `a[i]` only until the body changes `i`.
var a: [8]i64 = [1, 2, 3, 4, 5, 6, 7, 8];

fn pairs() i64 {
    var i = 0;
    var t = 0;
    while i < a.len {
        t += a[i];          // in range: the loop condition says so
        i += 1;
        t += a[i] * 10;     // not any more: fails when i reaches 8
    }
    return t;
}

fn main() i64 {
    var i = 0;
    var t = 0;
    while i < 8 {
        t += a[i];
        i += 1;
    }
    println(t);
    println(pairs());
    println("not reached");
    return 0;
}
