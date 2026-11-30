// Freeing an address the heap never handed out (here a local variable) is
// reported; the address is looked up in the heap's own map, never touched.
fn main() {
    let p: *u8 = alloc(16);
    var local: [4]i64;
    local[0] = 1;
    println("one block allocated");
    free(p);
    free(&local[0]);
    println("not reached");
}
