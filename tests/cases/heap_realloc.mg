// realloc across the tiers: a block grows from 1 byte through slabs and page
// runs to a huge mapping and shrinks back, keeping its contents all the way.
// Shrinking (and growing within its block) never moves it; a page run grows
// in place when the pages after it are free.

fn fill(p: *u8, from: i64, to: i64) {
    for i in from..to { p[i] = ((i * 7 + i / 251) & 255) as u8; }
}

fn ok(p: *u8, n: i64) bool {
    for i in 0..n {
        if p[i] != ((i * 7 + i / 251) & 255) as u8 { return false; }
    }
    return true;
}

fn tier(p: *u8) *u8 {
    let s = heap_stats();
    if s.huge > 0 { return "huge"; }
    if s.large > 0 { return "page run"; }
    return "slab";
}

fn main() i64 {
    var bad = 0;
    var p: *u8 = realloc(null, 1);      // realloc(null, n) allocates
    fill(p, 0, 1);
    var n = 1;
    var last: *u8 = "";
    var moves = 0;
    var steps = 0;
    while n < 6000000 {
        let m = n * 2 + 3;
        let q: *u8 = realloc(p, m);
        if q != p { moves += 1; }
        steps += 1;
        if !ok(q, n) || heap_block_size(q) != m { bad += 1; }
        fill(q, n, m);
        p = q;
        n = m;
        let t = tier(p);
        if !str_eq(t, last) {
            println("at ", n, " bytes: ", t);
            last = t;
        }
    }
    println("grew to ", n, " bytes in ", steps, " steps, moved ", moves, " times");
    var stayed = true;
    while n > 1 {
        let m = n / 3;
        let q: *u8 = realloc(p, m);
        if q != p { stayed = false; }
        if !ok(q, m) || heap_block_size(q) != m { bad += 1; }
        n = m;
    }
    println("shrank back to ", n, " byte without moving: ", stayed, "; contents kept: ", bad == 0);
    free(p);

    // growth in place within a slot, and of a page run into the free pages after it
    let a: *u8 = alloc(20);             // a 32-byte slot holds up to 24 bytes
    fill(a, 0, 20);
    println("20 -> 24 bytes in the same slot: ", realloc(a, 24) == a);
    let r: *u8 = alloc(40000);
    fill(r, 0, 40000);
    let r2: *u8 = realloc(r, 90000);
    println("page run 40000 -> 90000 bytes in place: ", r2 == r, ", contents kept ", ok(r2, 40000));
    let blocker: *u8 = alloc(40000);
    let r3: *u8 = realloc(r2, 200000);
    println("page run with a block after it moves: ", r3 != r2, ", contents kept ", ok(r3, 40000));
    let r4: *u8 = realloc(r3, 10);
    println("page run shrunk to 10 bytes stays: ", r4 == r3, ", block size ", heap_block_size(r4));
    let z: *u8 = realloc(a, 0);
    println("realloc to 0 bytes keeps the block: ", z == a, ", block size ", heap_block_size(z));
    free(z);
    free(r4);
    free(blocker);
    println("problems: ", bad, ", heap_check ", heap_check());
    return bad;
}
