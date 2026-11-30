// Every size-class boundary of the heap. For each of the 272 classes, the
// largest request that fits (class size - 8, the canary) must land in it and
// one byte more in the next class (or, after the last, in a huge mapping).
// Both are allocated, filled, checked and freed; heap_block_size must give the
// requested size back and every block must be 16-byte aligned. The table at
// the end shows the worst internal waste of each range of classes.

fn fill(p: *u8, n: i64, seed: i64) {
    for i in 0..n { p[i] = ((i * 13 + seed) & 255) as u8; }
}

fn same(p: *u8, n: i64, seed: i64) bool {
    for i in 0..n {
        if p[i] != ((i * 13 + seed) & 255) as u8 { return false; }
    }
    return true;
}

// allocate n bytes, check and free; returns 1 on a problem
fn probe(n: i64, seed: i64) i64 {
    let p: *u8 = alloc(n);
    var bad = 0;
    if (p as u64) % 16 != 0 { bad = 1; }
    fill(p, n, seed);
    if heap_block_size(p) != n { bad = 1; }
    if !same(p, n, seed) { bad = 1; }
    free(p);
    return bad;
}

fn pad(x: i64, width: i64) {
    var d = 1;
    var v = x;
    while v >= 10 {
        v /= 10;
        d += 1;
    }
    for i in d..width { print_char(' '); }
    print(x);
}

fn main() i64 {
    let n = heap_class_count();
    println("size classes: ", n);
    var problems = 0;
    var prev = 0;
    var monotone = true;
    for c in 0..n {
        let size = heap_class_size(c);
        if size <= prev || size % 16 != 0 { monotone = false; }
        let fit = size - 8;
        if heap_size_class(fit) != c { problems += 1; println("class ", c, ": ", fit, " bytes go to ", heap_size_class(fit)); }
        let next = heap_size_class(fit + 1);
        if c + 1 < n && next != c + 1 { problems += 1; println("class ", c, ": ", fit + 1, " bytes go to ", next); }
        if c + 1 == n && next != -1 { problems += 1; }
        problems += probe(fit, c);
        problems += probe(fit + 1, c + 7);
        prev = size;
    }
    println("sizes strictly increasing multiples of 16: ", monotone);
    println("boundary problems: ", problems);
    println("smallest ", heap_class_size(0), ", largest slab class ", heap_class_size(175),
        ", largest page-run class ", heap_class_size(n - 1));
    println("alloc(0) is class ", heap_size_class(0), "; alloc(1048577) is huge: ", heap_size_class(1048569));

    // which tier serves the sizes around the two thresholds
    let s0 = heap_stats();
    let a: *u8 = alloc(16376);      // 16384 with the canary: the last slab size
    let s1 = heap_stats();
    let b: *u8 = alloc(16377);      // a page run of 5 pages
    let s2 = heap_stats();
    let c: *u8 = alloc(1048568);    // 1 MiB with the canary: the last page-run size
    let s3 = heap_stats();
    let d: *u8 = alloc(1048569);    // a huge mapping
    let s4 = heap_stats();
    println("16376 bytes: slab ", s1.slabs >= s0.slabs && s1.large == s0.large,
        "; 16377 bytes: page run ", s2.large == s1.large + 1,
        "; 1048568 bytes: page run ", s3.large == s2.large + 1,
        "; 1048569 bytes: huge ", s4.huge == s3.huge + 1);
    free(a);
    free(b);
    free(c);
    free(d);

    // worst rounding waste per range: the share of a block that its smallest
    // request leaves unused (request + 8-byte canary = need; page-run blocks
    // are whole pages)
    println("blocks              classes  step   worst rounding waste");
    var c0 = 0;
    var worst = 0;
    for c in 0..n {
        let cs = heap_class_stats(c);
        var block = cs.size;
        if c >= 176 { block = cs.slab_pages * 4096; }
        var lo_need = 8;
        if c > 0 { lo_need = heap_class_size(c - 1) + 1; }
        let w = (block - lo_need) * 1000 / block;
        if w > worst { worst = w; }
        if c + 1 == n || c == 15 || c == 63 || c == 127 || c == 175 || c == 207 {
            var step = 16;
            if c > 127 { step = heap_class_size(c) - heap_class_size(c - 1); }
            print("  ");
            pad(heap_class_size(c0), 7);
            print(" .. ");
            pad(block, 7);
            pad(c - c0 + 1, 6);
            pad(step, 8);
            println("   ", worst / 10, ".", worst % 10, "%");
            c0 = c + 1;
            worst = 0;
        }
    }
    println("heap_check: ", heap_check());
    return problems;
}
