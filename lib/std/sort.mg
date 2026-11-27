// std/sort - sorting.

fn sort_insertion(xs: *i64, lo: i64, hi: i64) {
    for i in lo + 1..hi + 1 {
        let v = xs[i];
        var j = i;
        while j > lo && xs[j - 1] > v {
            xs[j] = xs[j - 1];
            j -= 1;
        }
        xs[j] = v;
    }
}

fn sort_range(xs: *i64, lo_in: i64, hi_in: i64) {
    var lo = lo_in;
    var hi = hi_in;
    while hi - lo > 16 {
        // median of three as the pivot
        let mid = lo + (hi - lo) / 2;
        if xs[mid] < xs[lo] { let t = xs[mid]; xs[mid] = xs[lo]; xs[lo] = t; }
        if xs[hi] < xs[lo] { let t = xs[hi]; xs[hi] = xs[lo]; xs[lo] = t; }
        if xs[hi] < xs[mid] { let t = xs[hi]; xs[hi] = xs[mid]; xs[mid] = t; }
        let pivot = xs[mid];
        var i = lo;
        var j = hi;
        while i <= j {
            while xs[i] < pivot { i += 1; }
            while xs[j] > pivot { j -= 1; }
            if i <= j {
                let t = xs[i];
                xs[i] = xs[j];
                xs[j] = t;
                i += 1;
                j -= 1;
            }
        }
        // recurse into the smaller half, loop on the larger: stack depth stays logarithmic
        if j - lo < hi - i {
            sort_range(xs, lo, j);
            lo = i;
        } else {
            sort_range(xs, i, hi);
            hi = j;
        }
    }
    sort_insertion(xs, lo, hi);
}

// Sort `n` integers in ascending order (quicksort, finishing with insertion sort).
fn sort_i64(xs: *i64, n: i64) {
    if n > 1 { sort_range(xs, 0, n - 1); }
}

// Sort `n` elements of `size` bytes each (at most 256) with a caller-supplied
// ordering: `less(a, b)` says whether a belongs before b. Insertion sort.
fn sort_by(base: *void, n: i64, size: i64, less: fn(*void, *void) bool) {
    let p = base as *u8;
    var tmp: [256]u8 = undefined;
    if size > 256 { panic("sort_by: element too large"); }
    for i in 1..n {
        mem_copy(&tmp, p + i * size, size);
        var j = i;
        while j > 0 && less(&tmp, p + (j - 1) * size) {
            mem_copy(p + j * size, p + (j - 1) * size, size);
            j -= 1;
        }
        mem_copy(p + j * size, &tmp, size);
    }
}
