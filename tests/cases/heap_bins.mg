// Each kind of bin in the heap, shown doing its job through heap_stats.
// (The condemned bin needs continue mode: see heap_condemned.mg. The memory
// handed back by the decommitted bin is checked with mincore in
// heap_decommit.mg.) Only booleans and counts that do not depend on where the
// kernel puts mappings are printed, so the output is the same on every run.

// Push everything out of the quarantine (64 blocks in fast mode) by freeing
// blocks of a class the sections below do not use.
fn flush_quarantine() {
    var tmp: [70]*u8;
    for i in 0..70 { tmp[i] = alloc(1500); }
    for i in 0..70 { free(tmp[i]); }
}

var many: [2000]*u8;

fn front_cache() {
    // 2000 live blocks fill four slabs; then free one and allocate one, 200 times
    for i in 0..2000 { many[i] = alloc(40); }
    let s0 = heap_stats();
    for i in 0..200 {
        free(many[i * 7]);
        many[i * 7] = alloc(40);
    }
    let s1 = heap_stats();
    println("front cache:   ", s1.front.hits - s0.front.hits, " of 200 allocations served from it; new slabs: ",
        s1.slabs_created - s0.slabs_created, "; holds ", s1.front.count, " blocks");
    for i in 0..2000 { free(many[i]); }
    flush_quarantine();
}

var blocks: [512]*u8;

fn partial_and_full() {
    let cls = heap_size_class(1000);
    let n = heap_class_stats(cls).slots;
    for i in 0..3 * n { blocks[i] = alloc(1000); }      // three full slabs, in order
    free(blocks[0]);                                     // slab 1 has one free slot
    for i in n..n + n / 2 { free(blocks[i]); }           // slab 2 has half of them free
    heap_trim();                                         // (empties the quarantine and the front caches into the slabs)
    let s0 = heap_stats();
    let a: *u8 = alloc(1000);
    let b: *u8 = alloc(1000);
    let s1 = heap_stats();
    var b_in_slab2 = false;
    for i in n..n + n / 2 { if blocks[i] == b { b_in_slab2 = true; } }
    println("partial slabs: ", n, " slots per slab; the fullest slab was chosen first: ", a == blocks[0],
        ", then the next one: ", b_in_slab2, "; chosen ", s1.partial.hits - s0.partial.hits, " times");
    println("full slabs:    ", s1.full.count >= 2, " (full slabs are kept off the partial list, which holds ",
        heap_class_stats(cls).partial, ")");
    free(a);
    free(b);
    for i in 1..n { free(blocks[i]); }
    for i in n + n / 2..3 * n { free(blocks[i]); }
    flush_quarantine();
}

fn empty_slabs() {
    let cls = heap_size_class(3000);
    let n = heap_class_stats(cls).slots;
    var created = 0;
    var mmaps = 0;
    let s0 = heap_stats();
    for round in 0..20 {
        for i in 0..2 * n { blocks[i] = alloc(3000); }
        for i in 0..2 * n { free(blocks[i]); }
        flush_quarantine();
        let s = heap_stats();
        if round == 0 {
            created = s.slabs_created;
            mmaps = s.mmaps;
        }
        if round == 19 {
            println("empty slabs:   20 rounds of filling and draining two slabs: slabs reused from the bin ",
                s.empty.hits - s0.empty.hits, ", new slabs after the first round ", s.slabs_created - created,
                ", new mappings ", s.mmaps - mmaps);
        }
    }
}

fn tiny() {
    let s0 = heap_stats();
    for i in 0..200 { blocks[i] = alloc(10); }
    let s1 = heap_stats();
    var adjacent = 0;
    for i in 1..200 {
        if blocks[i] == blocks[i - 1] + 16 { adjacent += 1; }
    }
    println("tiny bitmap:   ", s1.tiny.hits - s0.tiny.hits, " blocks from bitmap slabs (", s1.tiny.count, " slab); ",
        "consecutive blocks rarely adjacent: ", adjacent < 50);
    for i in 0..200 { free(blocks[i]); }
}

fn unsorted() {
    let p: *u8 = alloc(40000);
    free(p);
    flush_quarantine();
    let s0 = heap_stats();
    let q: *u8 = alloc(40000);
    let s1 = heap_stats();
    println("unsorted:      held ", s0.unsorted.count >= 1, "; the freed run came back for the same size: ", q == p,
        "; exact fits ", s1.unsorted.hits - s0.unsorted.hits);
    free(q);
    flush_quarantine();
}

fn run_bins() {
    let a: *u8 = alloc(100000);         // 25 pages each, side by side
    let b: *u8 = alloc(100000);
    let c: *u8 = alloc(100000);         // keeps them from merging with the free pages after
    let adjacent = b == a + 25 * 4096;
    free(a);
    free(b);
    flush_quarantine();
    let s0 = heap_stats();
    let x: *u8 = alloc(60000);          // 15 pages: no exact fit, so a and b are sorted, merged, split
    let y: *u8 = alloc(139256);         // 34 pages: the rest of the merged run is the best fit
    let s1 = heap_stats();
    println("run bins:      neighbours merged and best fit used: ", adjacent && x == a && y == a + 15 * 4096,
        "; best fits ", s1.runs.hits - s0.runs.hits);
    free(x);
    free(y);
    free(c);
    flush_quarantine();
}

fn decommitted() {
    let s0 = heap_stats();
    for i in 0..80 {
        blocks[i] = alloc(65528);       // 16 pages each, 5 MiB in all
        mem_fill(blocks[i], 7, 65528);
    }
    blocks[80] = alloc(100);
    for i in 0..80 { free(blocks[i]); }
    flush_quarantine();
    let s1 = heap_stats();
    // free pages are handed back once they stay unused through a decay epoch
    // (262144 calls of free): run two epochs of small-block work
    for i in 0..524288 {
        let p: *u8 = alloc(24);
        free(p);
    }
    let s2 = heap_stats();
    println("decommitted:   5 MiB freed: kept at first ", s1.decommits == s0.decommits, ", handed back after two epochs ",
        s2.decommits > s1.decommits, " (", s2.decommitted.count > 0, "), free pages with memory left at most 1 MiB ",
        s2.runs.bytes <= 1048576, " (reuse: heap_decommit.mg)");
    free(blocks[80]);
    flush_quarantine();
}

fn retained() {
    let h: *u8 = alloc(3000000);
    h[0] = 1;
    free(h);
    let s0 = heap_stats();
    let h2: *u8 = alloc(2900000);
    let s1 = heap_stats();
    println("retained huge: reused without a system call: ", s1.mmaps == s0.mmaps, "; reused ", s1.retained.hits - s0.retained.hits);
    free(h2);
    var hs: [6]*u8;
    for i in 0..6 { hs[i] = alloc(2000000 + i * 100000); }
    for i in 0..6 { free(hs[i]); }
    println("               after freeing 6 more, the bin keeps ", heap_stats().retained.count, " (its bound)");
}

fn zeroed() {
    let s0 = heap_stats();
    let p: *u8 = alloc_zeroed(500);     // a fresh slab from untouched pages
    let s1 = heap_stats();
    var zero = true;
    for i in 0..500 { if p[i] != 0 { zero = false; } }
    let n = heap_class_stats(heap_size_class(500)).slots;
    for i in 1..n { blocks[i] = alloc(500); mem_fill(blocks[i], 0xee, 500); }   // use up the never-used slots
    for i in 1..n { free(blocks[i]); }
    flush_quarantine();
    let s2 = heap_stats();
    let q: *u8 = alloc_zeroed(500);     // a recycled slot: this one must be cleared
    let s3 = heap_stats();
    for i in 0..500 { if q[i] != 0 { zero = false; } }
    let h: *u8 = alloc_zeroed(5000000); // a fresh huge mapping
    let s4 = heap_stats();
    for i in 0..5000000 { if h[i] != 0 { zero = false; } }
    println("zeroed:        memset skipped for a fresh slot ", s1.zero_skipped - s0.zero_skipped == 500,
        ", done for a recycled one ", s3.zero_skipped == s2.zero_skipped,
        ", skipped for a new huge mapping ", s4.zero_skipped - s3.zero_skipped == 5000000, "; all zero ", zero);
    free(p);
    free(q);
    free(h);
}

fn quarantine() {
    let p: *u8 = alloc(200);
    mem_fill(p, 0x41, 200);
    free(p);
    let s0 = heap_stats();
    let q: *u8 = alloc(200);
    var poisoned = p[0] != 0x41;
    for i in 1..64 { if p[i] != p[0] { poisoned = false; } }
    flush_quarantine();
    let s1 = heap_stats();
    println("quarantine:    a freed block is not handed out again at once: ", q != p, "; it is poisoned: ", poisoned,
        "; holds ", s0.quarantine.count >= 1, "; released ", s1.quarantine.hits > s0.quarantine.hits);
    free(q);
}

fn main() {
    heap_set_mode(HEAP_FAST);           // the numbers below are for fast mode, whatever MG_HEAP says
    zeroed();                           // first, while the heap's pages are untouched
    front_cache();
    partial_and_full();
    empty_slabs();
    tiny();
    unsorted();
    run_bins();
    decommitted();
    retained();
    quarantine();
    println("heap_check: ", heap_check());
}
