// A long randomized stress run of the heap in five phases with different
// shapes of workload: a random mix, a stack (last in, first out), a queue
// (first in, first out), realloc chains with heavy-tailed sizes, and
// fragmentation (allocate a spread of sizes, free every other one, fill the
// holes). Every block carries a pattern derived from its id and size; it is
// checked at both ends and at a stride through the middle before the block is
// freed or resized. heap_check runs after each phase.

const N = 4096;

var ptr: [N]*u8;
var size: [N]i64;
var id: [N]i64;
var next_id = 1;
var rng: u64 = 0x2545f4914f6cdd1d;
var bad = 0;
var ops = 0;

fn rnd() u64 {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

fn byte_of(k: i64, i: i64) u8 { return ((k * 0x9e37 + i * 31 + (i >> 8)) & 255) as u8; }

// The bytes that carry the pattern: the first 64, every 29th, and the last
// one of the current size. They do not depend on the size, so a resized
// block keeps them.
fn fill(j: i64, from: i64) {
    let p = ptr[j];
    let n = size[j];
    var i = from;
    while i < n && i < 64 {
        p[i] = byte_of(id[j], i);
        i += 1;
    }
    i = (i + 28) / 29 * 29;
    while i < n {
        p[i] = byte_of(id[j], i);
        i += 29;
    }
    if n > 0 { p[n - 1] = byte_of(id[j], n - 1); }
}

// check the first n bytes (and the last byte, if `last`)
fn check(j: i64, n: i64, last: bool) {
    let p = ptr[j];
    var i = 0;
    var ok = true;
    while i < n && i < 64 {
        if p[i] != byte_of(id[j], i) { ok = false; }
        i += 1;
    }
    i = 87;
    while i < n {
        if p[i] != byte_of(id[j], i) { ok = false; }
        i += 29;
    }
    if last && n > 0 && p[n - 1] != byte_of(id[j], n - 1) { ok = false; }
    if !ok { bad += 1; }
}

fn take(j: i64, n: i64) {
    size[j] = n;
    id[j] = next_id;
    next_id += 1;
    if rnd() % 5 == 0 {
        ptr[j] = alloc_zeroed(n);
        let p = ptr[j];
        if n > 0 && (p[0] != 0 || p[n - 1] != 0 || p[n / 2] != 0) { bad += 1; }
    } else {
        ptr[j] = alloc(n);
    }
    if (ptr[j] as u64) & 15 != 0 { bad += 1; }
    fill(j, 0);
    ops += 1;
}

fn drop(j: i64) {
    check(j, size[j], true);
    free(ptr[j]);
    ptr[j] = null;
    ops += 1;
}

fn resize(j: i64, n: i64) {
    let old = size[j];
    check(j, old, true);
    let q: *u8 = realloc(ptr[j], n);
    if (q as u64) & 15 != 0 { bad += 1; }
    if n <= old && q != ptr[j] { bad += 1; }         // shrinking never moves a block
    ptr[j] = q;
    size[j] = n;
    if n < old {
        check(j, n, false);
        if n > 0 { q[n - 1] = byte_of(id[j], n - 1); }
    } else {
        check(j, old, true);
        fill(j, old);
    }
    ops += 1;
}

fn small() i64 { return (rnd() % 300) as i64; }

// heavy-tailed: mostly small, sometimes large, rarely huge
fn heavy() i64 {
    let r = rnd() % 1000;
    let x = (rnd() >> 12) as i64;
    if r < 600 { return x % 128; }
    if r < 850 { return x % 2048; }
    if r < 960 { return x % 30000; }
    if r < 997 { return 30000 + x % 500000; }
    return 1100000 + x % 2000000;
}

fn release_all() {
    for j in 0..N { if ptr[j] != null { drop(j); } }
}

fn phase_end(name: *u8) {
    let problems = heap_check();
    let s = heap_stats();
    var live = 0;
    for j in 0..N { if ptr[j] != null { live += 1; } }
    println(name, ": problems ", bad, ", heap_check ", problems, ", live blocks agree ", s.live == live);
}

fn main() i64 {
    // 1. random mix
    for step in 0..150000 {
        let j = (rnd() % N) as i64;
        if ptr[j] == null { take(j, heavy()); }
        else if rnd() % 4 == 0 { resize(j, heavy()); }
        else { drop(j); }
    }
    phase_end("random mix");
    release_all();
    // 2. stack: grow to depth, unwind, repeatedly
    for round in 0..20 {
        let depth = 500 + (rnd() % 3000) as i64;
        for j in 0..depth { take(j, small()); }
        var j = depth - 1;
        while j >= 0 {
            drop(j);
            j -= 1;
        }
    }
    phase_end("stack");
    // 3. queue: a sliding window of live blocks
    var head = 0;
    var tail = 0;
    for step in 0..60000 {
        take(tail % N, 16 + (rnd() % 5000) as i64);
        tail += 1;
        if tail - head > 3000 {
            drop(head % N);
            head += 1;
        }
    }
    phase_end("queue");
    release_all();
    // 4. realloc chains: blocks grow and shrink in steps
    for j in 0..512 { take(j, small()); }
    for step in 0..40000 {
        let j = (rnd() % 512) as i64;
        var n = size[j];
        if rnd() % 3 == 0 { n = n / 2; } else { n = n + n / 2 + (rnd() % 64) as i64; }
        if n > 4000000 { n = 100; }
        resize(j, n);
    }
    phase_end("realloc chains");
    release_all();
    // 5. fragmentation: a spread of sizes, every other one freed, holes refilled
    for round in 0..6 {
        for j in 0..N { take(j, 1 + (j * 37 + round * 1001) % 70000); }
        var j = round % 2;
        while j < N {
            drop(j);
            j += 2;
        }
        j = round % 2;
        while j < N {
            take(j, 1 + (rnd() % 20000) as i64);
            j += 2;
        }
        release_all();
    }
    phase_end("fragmentation");
    heap_trim();
    let s = heap_stats();
    println("operations ", ops, "; after heap_trim: live ", s.live, ", chunks ", s.chunks, ", huge ", s.huge,
        ", memory behind the heap ", s.mapped - s.metadata - s.clean);
    return bad;
}
