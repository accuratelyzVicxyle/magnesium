// Freeing a pointer into the middle of a block is reported, with the offset.
fn main() {
    let p: *u8 = alloc(100);
    for i in 0..100 { p[i] = i as u8; }
    println("sum of the first ten: ", p[0] as i64 + p[9] as i64);
    free(p + 32);
    println("not reached");
}
