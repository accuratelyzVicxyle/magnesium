// A negative index is out of range, whatever the length.
fn main() i64 {
    var a: [4]i64 = [1, 2, 3, 4];
    var i = 3;
    var sum = 0;
    loop {
        sum += a[i];
        println("a[", i, "] ok, sum ", sum);
        i -= 1;
    }
    return 0;
}
