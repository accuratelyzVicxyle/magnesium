// Strict mode: a use after free is found while the block is still in the
// quarantine, by the heap_check that strict mode runs every so often (after
// as many operations as there are live blocks, plus 1024).
fn main() {
    heap_set_mode(HEAP_STRICT);
    let p: *u8 = alloc(300);
    free(p);
    p[299] = 1;                         // the last byte: strict mode poisons all of the block
    var n = 0;
    for i in 0..5000 {
        let q: *u8 = alloc(24);
        free(q);
        n += 1;
    }
    println("not reached ", n);
}
