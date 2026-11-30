// The condemned bin, in continue mode: heap errors are reported and the
// program goes on, and every block found damaged is taken out of use for
// good. Two damaged blocks (a use after free and an overflow) must never be
// handed out again, however much the program allocates afterwards.

fn flush_quarantine() {
    var tmp: [70]*u8;
    for i in 0..70 { tmp[i] = alloc(1500); }
    for i in 0..70 { free(tmp[i]); }
}

var keep: [3000]*u8;

fn main() i64 {
    println("continue mode set: ", heap_set_mode(HEAP_CONTINUE));
    let p: *u8 = alloc(100);
    free(p);
    p[20] = 7;                          // use after free
    flush_quarantine();                 // p goes to its class's front cache
    let r: *u8 = alloc(100);            // finds p damaged, condemns it, takes another slot
    println("the damaged block was not returned: ", r != p);

    let q: *u8 = alloc(50);
    q[50] = 1;                          // one byte past the end: into the canary
    free(q);                            // reported; q is condemned instead of freed

    // much allocation and freeing in both classes: neither block comes back
    var seen = false;
    for round in 0..3 {
        for i in 0..3000 {
            if i % 2 == 0 { keep[i] = alloc(100); } else { keep[i] = alloc(50); }
            if keep[i] == p || keep[i] == q { seen = true; }
        }
        for i in 0..3000 { free(keep[i]); }
        flush_quarantine();
    }
    free(r);
    let s = heap_stats();
    println("a condemned block was handed out again: ", seen);
    println("condemned ", s.condemned.count, " blocks (", s.condemned.bytes, " bytes), errors ", s.errors,
        ", live blocks ", s.live, ", heap_check ", heap_check());
    return 0;
}
