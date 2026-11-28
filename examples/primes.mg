// Count the primes below N with a segmented sieve:   magnesium run examples/primes.mg [N]
//
// The sieve of Eratosthenes over odd numbers only, one 32 KB segment at a time so the
// working set stays in the L1 cache: first the primes up to sqrt(N) are found, then each
// segment is crossed off with them. Memory use is O(sqrt(N)), so N = 10^10 works too
// (it just takes a while). N = 10^8 takes about a quarter of a second.

const SEGMENT = 32768;           // odd numbers per segment (one byte each)

fn main(argc: i64, argv: **u8) i64 {
    var n = 10000000;
    if argc > 1 { n = parse_int(argv[1]); }
    if n < 0 || n > 4000000000000000000 {
        eprint("usage: primes [N]\n");
        return 1;
    }
    if n <= 2 {
        println("primes below ", n, ": 0");
        return 0;
    }

    // small primes up to sqrt(n) with a plain sieve
    var root = sqrt(n as f64) as i64;
    while root * root > n { root -= 1; }
    while (root + 1) * (root + 1) <= n { root += 1; }
    let small: *u8 = alloc_zeroed(root + 1);
    defer free(small);
    var nbase = 0;
    let base: *i64 = alloc((root / 2 + 2) * sizeof(i64));     // odd primes <= root
    defer free(base);
    let next: *i64 = alloc((root / 2 + 2) * sizeof(i64));     // next odd multiple to cross off
    defer free(next);
    var p = 3;
    while p <= root {
        if small[p] == 0 {
            base[nbase] = p;
            next[nbase] = p * p;
            nbase += 1;
            var m = p * p;
            while m <= root {
                small[m] = 1;
                m += 2 * p;
            }
        }
        p += 2;
    }

    // segments: byte i of the segment starting at `lo` stands for the odd number lo + 2i
    var seg: [SEGMENT]u8 = undefined;
    var count = 1;               // the prime 2
    var largest = 2;
    var lo = 3;
    while lo < n {
        var len = SEGMENT;
        if lo + 2 * len > n { len = (n - lo + 1) / 2; }    // odd numbers lo .. n-1
        mem_fill(&seg, 0, len);
        let hi = lo + 2 * len;
        for k in 0..nbase {
            let q = base[k];
            var m = next[k];
            if m >= hi { continue; }
            var i = (m - lo) / 2;
            while i < len {
                seg[i] = 1;
                i += q;
            }
            next[k] = lo + 2 * i;
        }
        for i in 0..len {
            if seg[i] == 0 {
                count += 1;
                largest = lo + 2 * i;
            }
        }
        lo = hi;
    }
    println("primes below ", n, ": ", count, " (largest ", largest, ")");
    return 0;
}
