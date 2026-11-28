// Bounds checks that pass: every access here is in range, including the edges.
// (The failing ones each need their own program: see bounds_fail_*.mg.)

struct Ring { data: [8]i64, head: i64, count: i64 }
struct Matrix { cells: []f64, rows: i64, cols: i64 }

var g_table: [16]i32;
var g_hist: [256]i64;

fn Ring.push(self: *Ring, v: i64) {
    self.data[(self.head + self.count) % 8] = v;
    if self.count < 8 { self.count += 1; } else { self.head = (self.head + 1) % 8; }
}

fn Ring.get(self: *Ring, i: i64) i64 { return self.data[(self.head + i) % 8]; }

fn Matrix.at(self: *Matrix, r: i64, c: i64) f64 { return self.cells[r * self.cols + c]; }
fn Matrix.set(self: *Matrix, r: i64, c: i64, v: f64) { self.cells[r * self.cols + c] = v; }

fn get(xs: []i64, i: i64) i64 { return xs[i]; }

fn bubble_sort(xs: []i64) {
    var n = xs.len;
    while n > 1 {
        var swapped = false;
        for i in 0..n - 1 {
            if xs[i] > xs[i + 1] {
                let t = xs[i];
                xs[i] = xs[i + 1];
                xs[i + 1] = t;
                swapped = true;
            }
        }
        if !swapped { break; }
        n -= 1;
    }
}

fn binary_search(xs: []i64, want: i64) i64 {
    var lo = 0;
    var hi = xs.len;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if xs[mid] == want { return mid; }
        if xs[mid] < want { lo = mid + 1; } else { hi = mid; }
    }
    return -1;
}

fn histogram(text: []u8) {
    for c in text { g_hist[c] += 1; }
}

fn main() i64 {
    // first and last elements, constant and computed indexes
    var a: [10]i64;
    for i in 0..10 { a[i] = i * i; }
    var last = a.len - 1;
    println(a[0], " ", a[9], " ", a[last], " ", a[last - 9], " ", get(&a, 0), " ", get(&a, last), " ", get(a[9..], 0));

    // the same index used several times, then changed
    var k = 3;
    a[k] = a[k] + a[k];
    a[k] += 1;
    k = 9;
    a[k] = a[k] - 1;
    k -= 9;
    a[k] = 7;
    println(a[3], " ", a[9], " ", a[0]);

    // an index that changes inside a loop, and loops whose bounds prove the access
    var total = 0;
    var j = 9;
    while j >= 0 {
        total += a[j];
        j -= 1;
    }
    for i in 0..a.len { total += a[i]; }
    for i in 2..=9 { total += a[i] - a[i - 2]; }
    let s = a[..];
    for i in 0..s.len { total += s[i]; }
    for i in 0..s.len - 1 { total += s[i + 1] - s[i]; }
    println(total);

    // indexes of every integer type; unsigned ones reach the top of a 256-entry table
    let top: u8 = 255;
    g_hist[top] = 1;
    let i16v: i16 = 200;
    g_hist[i16v] = 2;
    let u64v: u64 = 15;
    g_table[u64v] = 3;
    histogram("hello bounds");
    println(g_hist[255], " ", g_hist[200], " ", g_table[15], " ", g_hist['o'], " ", g_hist['l'], " ", g_hist[' ']);

    // arrays in structs, through pointers
    var ring: Ring;
    for v in 1..=11 { ring.push(v * 10); }
    println(ring.get(0), " ", ring.get(7), " ", ring.count, " ", ring.head);

    // a slice in a struct (its length is read from memory each time)
    var cells: [12]f64;
    var m = Matrix { cells: &cells, rows: 3, cols: 4 };
    for r in 0..3 {
        for c in 0..4 { m.set(r, c, (r * 10 + c) as f64); }
    }
    println(m.at(0, 0), " ", m.at(2, 3), " ", m.at(1, 2), " ", cells[11]);

    // pointer to an array keeps the array's length
    let pa = &a;
    pa[9] = 81;
    println(pa[9], " ", pa.len);

    // raw pointers are not checked: this one walks a larger buffer
    var big: [32]u8;
    let raw: *u8 = &big;
    for i in 0..32 { raw[i] = i as u8; }
    let window = raw[8..16];
    println(window[0], " ", window[7], " ", window.len, " ", window.ptr[8]);

    // slicing at the very edges
    let none1 = a[10..];
    let none2 = a[..0];
    let none3 = s[s.len..s.len];
    let all = s[0..s.len];
    println(none1.len, " ", none2.len, " ", none3.len, " ", all.len);

    // algorithms that live on their bounds
    var nums: [9]i64 = [5, 2, 9, 1, 5, 6, -3, 8, 0];
    bubble_sort(&nums);
    for x in nums { print(x, " "); }
    println();
    println(binary_search(&nums, 9), " ", binary_search(&nums, -3), " ", binary_search(&nums, 4), " ",
            binary_search(nums[..0], 4));

    // the address just past the last element is a valid end pointer (it is never read through `a`)
    let first = &a[0];
    let end = &a[a.len];
    var n = a.len;
    let end2 = &s[n];
    let end3 = &a[10];
    println(end - first, " ", end2 == end, " ", end3 == end, " ", &s[n - 1] - s.ptr);
    println("done");
    return 0;
}
