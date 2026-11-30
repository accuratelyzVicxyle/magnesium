// A write into a block after it was freed changes its poison; the heap checks
// the poison before it hands the block out again.
fn main() {
    heap_set_mode(HEAP_FAST);           // the numbers below are for fast mode, whatever MG_HEAP says
    let p: *u8 = alloc(100);
    free(p);
    p[20] = 7;                          // use after free
    // free 64 blocks of another size: p leaves the quarantine for its class's front cache
    var tmp: [64]*u8;
    for i in 0..64 { tmp[i] = alloc(1500); }
    for i in 0..64 { free(tmp[i]); }
    println("allocating again");
    let q: *u8 = alloc(100);            // the front cache would hand out p: the damage is found
    println("not reached ", q != null);
}
