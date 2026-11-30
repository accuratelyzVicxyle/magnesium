// A write after free into a page-run block (above 16 KiB) is found when the
// run is reused from the unsorted bin for a block of the same size: recently
// freed runs are poison-checked before they are handed out again.
fn main() {
    heap_set_mode(HEAP_FAST);           // the numbers below are for fast mode, whatever MG_HEAP says
    let p: *u8 = alloc(40000);
    free(p);
    // free 64 small blocks: p leaves the quarantine for the unsorted bin
    var tmp: [64]*u8;
    for i in 0..64 { tmp[i] = alloc(1500); }
    for i in 0..64 { free(tmp[i]); }
    p[3] = 9;                           // use after free
    println("allocating 40000 bytes again");
    let q: *u8 = alloc(40000);
    println("not reached ", q != null);
}
