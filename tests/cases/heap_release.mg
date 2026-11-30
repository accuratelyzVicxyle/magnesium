// Memory goes back to the kernel: chunks that become completely free are
// unmapped (one is kept, so a program that allocates and frees in a loop does
// not map and unmap all the time), free pages beyond 4 MiB are decommitted,
// and heap_trim hands back everything that is not in use.

var blocks: [4000]*u8;

fn mib(n: i64) i64 { return (n + 524288) >> 20; }

fn main() {
    heap_set_mode(HEAP_FAST);           // the numbers below are for fast mode, whatever MG_HEAP says
    let s0 = heap_stats();
    // 70 MiB of small and medium blocks, all touched
    for i in 0..4000 {
        var n = 64;
        if i % 4 == 1 { n = 3000; }
        if i % 4 == 2 { n = 20000; }
        if i % 4 == 3 { n = 50000; }
        blocks[i] = alloc(n);
        mem_fill(blocks[i], 1, n);
    }
    let s1 = heap_stats();
    println("allocated: ", mib(s1.in_use), " MiB in use, ", s1.chunks, " chunks, at least as much mapped: ",
        s1.mapped - s1.metadata >= s1.in_use);
    for i in 0..4000 { free(blocks[i]); }
    let s2 = heap_stats();
    println("freed: live ", s2.live, ", chunks ", s2.chunks, ", chunks unmapped ", s1.chunks - s2.chunks > 0,
        ", pages decommitted ", s2.decommits > s1.decommits,
        ", memory behind free pages at most ", mib(s2.mapped - s2.metadata - s2.clean), " MiB");
    let back = heap_trim();
    let s3 = heap_stats();
    println("heap_trim: handed back ", back > 0, "; chunks ", s3.chunks, ", slabs ", s3.slabs,
        ", memory behind the heap ", s3.mapped - s3.metadata - s3.clean, " bytes, quarantine ", s3.quarantine.count,
        ", front caches ", s3.front.count);
    println("peak at least 70 MiB: ", mib(s1.peak_mapped - s1.metadata) >= 70, "; munmaps ", s3.munmaps > s0.munmaps);
    // and it all works again afterwards
    let p: *u8 = alloc(1000);
    p[999] = 1;
    free(p);
    println("heap_check: ", heap_check());
}
