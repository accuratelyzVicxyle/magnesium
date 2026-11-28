// `&a[len]` is a valid end pointer; one element further is out of range.
fn main() i64 {
    var a: [4]i64 = [1, 2, 3, 4];
    var i = 4;
    let end = &a[i];
    println(end - &a[0]);
    i += 1;
    let past = &a[i];
    println("not reached ", past - &a[0]);
    return 0;
}
