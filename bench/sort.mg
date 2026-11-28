// Sorting: quicksort with an insertion-sort finish, and heapsort, on 64-bit integers.
const N = 3_000_000;
const HEAP_N = 1_200_000;

fn insertion_sort(a: *i64, lo: i64, hi: i64) {
    var i = lo + 1;
    while i <= hi {
        let v = a[i];
        var j = i - 1;
        while j >= lo && a[j] > v {
            a[j + 1] = a[j];
            j -= 1;
        }
        a[j + 1] = v;
        i += 1;
    }
}

fn quick_sort(a: *i64, from: i64, to: i64) {
    var lo = from;
    var hi = to;
    while hi - lo > 12 {
        let mid = lo + (hi - lo) / 2;
        if a[mid] < a[lo] { let t = a[mid]; a[mid] = a[lo]; a[lo] = t; }
        if a[hi] < a[lo] { let t = a[hi]; a[hi] = a[lo]; a[lo] = t; }
        if a[hi] < a[mid] { let t = a[hi]; a[hi] = a[mid]; a[mid] = t; }
        let pivot = a[mid];
        var i = lo;
        var j = hi;
        while i <= j {
            while a[i] < pivot { i += 1; }
            while a[j] > pivot { j -= 1; }
            if i <= j {
                let t = a[i];
                a[i] = a[j];
                a[j] = t;
                i += 1;
                j -= 1;
            }
        }
        if j - lo < hi - i { // recurse into the smaller part, loop on the larger
            quick_sort(a, lo, j);
            lo = i;
        } else {
            quick_sort(a, i, hi);
            hi = j;
        }
    }
    insertion_sort(a, lo, hi);
}

fn sift_down(a: *i64, start: i64, end: i64) {
    var root = start;
    loop {
        var child = 2 * root + 1;
        if child > end { break; }
        if child + 1 <= end && a[child] < a[child + 1] { child += 1; }
        if a[root] >= a[child] { break; }
        let t = a[root];
        a[root] = a[child];
        a[child] = t;
        root = child;
    }
}

fn heap_sort(a: *i64, n: i64) {
    var start = (n - 2) / 2;
    while start >= 0 {
        sift_down(a, start, n - 1);
        start -= 1;
    }
    var end = n - 1;
    while end > 0 {
        let t = a[end];
        a[end] = a[0];
        a[0] = t;
        end -= 1;
        sift_down(a, 0, end);
    }
}

fn fill(a: *i64, n: i64, seed0: u64) {
    var x = seed0;
    for i in 0..n {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        a[i] = (x >> 16) as i64;
    }
}

fn digest(a: *i64, n: i64) u64 {
    var h: u64 = 0;
    var sorted = true;
    for i in 0..n {
        h = h * 31 + (a[i] as u64);
        if i > 0 && a[i - 1] > a[i] { sorted = false; }
    }
    if !sorted { println("NOT SORTED"); }
    return h;
}

fn main() {
    let a: *i64 = alloc(N * 8);
    let b: *i64 = alloc(HEAP_N * 8);
    fill(a, N, 88172645463325252);
    fill(b, HEAP_N, 2463534242);
    quick_sort(a, 0, N - 1);
    heap_sort(b, HEAP_N);
    println(digest(a, N), " ", digest(b, HEAP_N));
    println(a[0], " ", a[N / 2], " ", a[N - 1], " ", b[HEAP_N / 3]);
    free(a);
    free(b);
}
