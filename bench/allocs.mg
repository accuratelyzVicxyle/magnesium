// Allocation: a realistic mix of small and medium blocks with random lifetimes.
// A table of live blocks; each step frees a random one, allocates another of a
// random size, or grows one with realloc. Every block is written at both ends
// and checked before it is freed, so a broken allocator gives a wrong checksum.
const SLOTS = 8192;
const STEPS = 6_000_000;

var rng: u64 = 0x2545f4914f6cdd1d;

fn next() u64 {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

// 60% 8..64 bytes, 25% 64..512, 12% 512..4096, 3% 4 KiB..64 KiB
fn pick_size() i64 {
    let r = (next() % 100) as i64;
    let x = (next() >> 20) as i64;
    if r < 60 { return 8 + x % 57; }
    if r < 85 { return 64 + x % 449; }
    if r < 97 { return 512 + x % 3585; }
    return 4096 + x % 61441;
}

fn main() {
    var ptrs: [SLOTS]*u8;
    var sizes: [SLOTS]i64;
    var sum: u64 = 0;
    for step in 0..STEPS {
        let i = ((next() >> 7) % SLOTS) as i64;
        let p = ptrs[i];
        if p != null {
            let n = sizes[i];
            sum += (p[0] as u64) + (p[n - 1] as u64) * 3;
            if next() % 8 == 0 {
                // grow it by half
                let m = n + n / 2 + 1;
                let q: *u8 = realloc(p, m);
                if q[0] != (i & 255) as u8 { sum += 1000000; }
                q[m - 1] = (m & 255) as u8;
                ptrs[i] = q;
                sizes[i] = m;
                continue;
            }
            free(p);
            ptrs[i] = null;
        } else {
            let n = pick_size();
            let q: *u8 = alloc(n);
            q[0] = (i & 255) as u8;
            q[n - 1] = (n & 255) as u8;
            ptrs[i] = q;
            sizes[i] = n;
        }
    }
    var live = 0;
    for i in 0..SLOTS {
        if ptrs[i] != null {
            live += 1;
            free(ptrs[i]);
        }
    }
    println(sum, " ", live);
}
