// Freeing a block twice is reported (and the program exits with status 1).
fn main() {
    let p: *u8 = alloc(40);
    let q: *u8 = alloc(40);
    free(p);
    free(q);
    println("freed both once");
    free(p);
    println("not reached");
}
