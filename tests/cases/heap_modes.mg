// Strict mode (here with continue, so that errors are reported and the
// program goes on): a 4096-block quarantine, new blocks filled with junk
// (0xa5) instead of whatever was there, every canary byte and every poison
// byte checked, and a full heap_check every so often.
var blocks: [1000]*u8;

fn main() {
    println("set strict mode: ", heap_set_mode(HEAP_STRICT | HEAP_CONTINUE));
    let p: *u8 = alloc(64);
    var junk = true;
    for i in 0..64 { if p[i] != 0xa5 { junk = false; } }
    println("too late to change it: ", !heap_set_mode(HEAP_FAST), "; mode ", heap_stats().mode,
        "; new blocks are junk-filled ", junk);
    free(p);

    for i in 0..1000 { blocks[i] = alloc(100); }
    for i in 0..1000 { free(blocks[i]); }
    println("quarantine after 1001 frees: ", heap_stats().quarantine.count, " blocks (fast mode keeps 64)");

    // an overflow 10 bytes past the end: beyond the 8 canary bytes fast mode checks
    let q: *u8 = alloc(90);             // 112-byte slot: 14 fill bytes, then the trailer
    q[100] = 0;
    free(q);

    // a use after free at byte 200 of 300: fast mode poisons only the first 64
    let u: *u8 = alloc(300);
    free(u);
    u[200] = 0;
    let problems = heap_check();
    println("heap_check found ", problems, " problem");
    let s = heap_stats();
    println("errors ", s.errors, ", condemned ", s.condemned.count);
}
