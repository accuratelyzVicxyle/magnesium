// Taking the address `&s[len]` does not make reading `s[len]` acceptable.
fn main() i64 {
    var a: [4]i64 = [1, 2, 3, 4];
    let s = a[..3];
    var i = 3;
    let end = &s[i];
    println(*(end - 1), " ", end - s.ptr);
    println(s[i]);
    println("not reached");
    return 0;
}
