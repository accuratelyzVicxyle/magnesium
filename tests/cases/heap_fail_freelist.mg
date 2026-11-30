// A free slot holds the encoded address of the next free slot of its slab
// (encoded with a per-process secret and its own address). Overwriting it,
// here with a plausible pointer, is detected when the list is followed.
var blocks: [100]*u8;

fn main() {
    heap_set_mode(HEAP_FAST);           // the numbers below are for fast mode, whatever MG_HEAP says
    for i in 0..100 { blocks[i] = alloc(100); }
    // In fast mode the last 64 freed wait in the quarantine; of the first 36,
    // 16 go to the front cache and 20 back onto their slab's free list.
    for i in 0..100 { free(blocks[i]); }
    *(blocks[25] as **u8) = blocks[60];  // forge the next pointer of a slot on the free list
    println("forged a free-list pointer");
    for i in 0..30 { blocks[i] = alloc(100); }
    println("not reached");
}
