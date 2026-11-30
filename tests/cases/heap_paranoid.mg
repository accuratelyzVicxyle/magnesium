// Paranoid mode runs heap_check before every operation, so damage is found at
// the next call into the heap, wherever it is. (With continue, the program
// goes on after each report.)
fn main() {
    heap_set_mode(HEAP_PARANOID | HEAP_CONTINUE);
    let a: *u8 = alloc(40);
    let b: *u8 = alloc(5000);
    a[40] = 1;                          // overflow of a block nobody frees
    println("damaged a live block");
    let c: *u8 = alloc(10);             // found here, before this allocation
    println("allocated again");
    free(b);
    free(c);
    let s = heap_stats();
    println("errors ", s.errors, ", mode ", s.mode);
}
