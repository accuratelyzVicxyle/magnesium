// Ribbon against a simple model: random alloc, alloc_zeroed, realloc and free
// across all tiers. Every live block holds a pattern derived from its id; the
// model knows each block's size and checks contents, heap_block_size,
// 16-byte alignment and (by sorting) that no two live blocks overlap.
import "std/sort";

const SLOTS = 1500;
const STEPS = 120000;

struct Blk { p: *u8, size: i64, id: i64 }

var rng: u64 = 0x9e3779b97f4a7c15;
fn rnd() u64 {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

// mostly small, some page runs, a few huge blocks
fn pick_size() i64 {
    let r = rnd() % 1000;
    let x = (rnd() >> 11) as i64;
    if r < 500 { return x % 65; }
    if r < 800 { return x % 1100; }
    if r < 950 { return x % 20000; }
    if r < 995 { return 60000 + x % 400000; }
    return 1000000 + x % 3000000;
}

fn pat(id: i64, i: i64) u8 { return ((id * 31 + i * 7) & 255) as u8; }

fn fill(b: *Blk) {
    for i in 0..b.size { b.p[i] = pat(b.id, i); }
}

// check the first and last 64 bytes and a stride through the middle
fn verify(b: *Blk) bool {
    var i = 0;
    while i < b.size {
        if b.p[i] != pat(b.id, i) { return false; }
        if i >= 64 && i < b.size - 64 { i += 61; } else { i += 1; }
    }
    return true;
}

var order: [SLOTS]i64;
var blocks: [SLOTS]Blk;

fn by_addr(a: *void, b: *void) bool {
    return (blocks[*(a as *i64)].p as u64) < (blocks[*(b as *i64)].p as u64);
}

fn check_overlap() bool {
    var n = 0;
    for i in 0..SLOTS {
        if blocks[i].p != null { order[n] = i; n += 1; }
    }
    sort_by(&order[0] as *void, n, 8, by_addr);
    for k in 1..n {
        let a = &blocks[order[k - 1]];
        let b = &blocks[order[k]];
        if (a.p as u64) + (a.size as u64) > b.p as u64 { return false; }
    }
    return true;
}

fn main() i64 {
    var next_id = 1;
    var bad = 0;
    var nalloc = 0;
    var nfree = 0;
    var nreal = 0;
    for step in 0..STEPS {
        let i = (rnd() % SLOTS) as i64;
        let b = &blocks[i];
        if b.p == null {
            b.size = pick_size();
            b.id = next_id;
            next_id += 1;
            if rnd() % 4 == 0 {
                b.p = alloc_zeroed(b.size);
                for j in 0..b.size { if b.p[j] != 0 { bad += 1; break; } }
            } else {
                b.p = alloc(b.size);
            }
            if (b.p as u64) & 15 != 0 { bad += 1; }
            fill(b);
            nalloc += 1;
        } else {
            if !verify(b) || heap_block_size(b.p) != b.size { bad += 1; }
            if rnd() % 3 == 0 {
                let n = pick_size();
                b.p = realloc(b.p, n);
                if (b.p as u64) & 15 != 0 { bad += 1; }
                // the common prefix must have survived
                for j in 0..rb_min(n, b.size) { if b.p[j] != pat(b.id, j) { bad += 1; break; } }
                b.size = n;
                fill(b);
                nreal += 1;
            } else {
                free(b.p);
                b.p = null;
                nfree += 1;
            }
        }
        if step % 20000 == 0 {
            if !check_overlap() { bad += 1; }
            if heap_check() != 0 { bad += 1; }
        }
    }
    if !check_overlap() { bad += 1; }
    let s = heap_stats();
    var live = 0;
    var bytes = 0;
    for i in 0..SLOTS {
        if blocks[i].p != null { live += 1; bytes += blocks[i].size; }
    }
    println("allocs ", nalloc, ", frees ", nfree, ", reallocs ", nreal, ", problems ", bad);
    println("live blocks agree: ", s.live == live, ", bytes in use agree: ", s.in_use == bytes);
    for i in 0..SLOTS { free(blocks[i].p); }
    let t = heap_stats();
    println("after freeing everything: live ", t.live, ", in use ", t.in_use, ", heap_check ", heap_check());
    heap_trim();
    let u = heap_stats();
    println("after heap_trim: chunks ", u.chunks, ", slabs ", u.slabs, ", huge ", u.huge, ", retained ", u.retained.count);
    return bad;
}
