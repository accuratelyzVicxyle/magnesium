// Checked indexing inside every kind of loop, nested, with break/continue/defer:
// the checks must never change what a correct program computes.

const N = 24;
var grid: [N][N]i32;
var hist: [16]i64;
var events: i64;

struct Rng { state: u64 }

fn Rng.next(self: *Rng, bound: i64) i64 {
    self.state ^= self.state << 13;
    self.state ^= self.state >> 7;
    self.state ^= self.state << 17;
    return (self.state % bound as u64) as i64;
}

fn checksum(xs: []i64) i64 {
    var h = 17;
    for x in xs { h = h * 31 + x; }
    return h;
}

// for inside while inside loop, indexes computed from several variables
fn scatter(rng: *Rng, out: []i64, rounds: i64) {
    var r = 0;
    loop {
        if r == rounds { break; }
        var k = 0;
        while k < out.len {
            let span = rng.next(4) + 1;
            for j in k..k + span {
                if j >= out.len { break; }
                defer events += 1;
                if (j + r) % 3 == 0 { continue; }
                out[j] += out[(j * 7 + r) % out.len] % 5 + span;
                out[out.len - 1 - j] ^= j;
            }
            k += span;
        }
        r += 1;
    }
}

// triangular loops over a square array; the inner bounds depend on the outer variable
fn triangle() i64 {
    var t = 0;
    for i in 0..N {
        for j in i..N {
            grid[i][j] = (i * j) as i32;
            grid[j][i] = grid[i][j] - 1;
        }
    }
    for i in 0..N - 1 {
        for j in i + 1..N {
            t += (grid[i][j] - grid[j][i]) as i64 * (grid[j - 1][i + 1] as i64 % 3);
        }
    }
    for i in 0..=N - 1 {
        t += grid[i][N - 1 - i] as i64;
    }
    return t;
}

// a window sliding over a slice: slices of slices in a loop, sizes from data
fn windows(xs: []i64) i64 {
    var best = 0;
    var w = xs;
    while w.len >= 3 {
        let head = w[..3];
        var s = 0;
        for x in head { s += x % 7; }
        if s > best { best = s; }
        hist[s % 16] += 1;
        w = w[1..];
    }
    return best;
}

// two index variables moving toward each other, with early exits
fn partition(xs: []i64, pivot: i64) i64 {
    var lo = 0;
    var hi = xs.len - 1;
    while lo <= hi {
        while lo <= hi && xs[lo] < pivot { lo += 1; }
        while lo <= hi && xs[hi] >= pivot { hi -= 1; }
        if lo < hi {
            let t = xs[lo];
            xs[lo] = xs[hi];
            xs[hi] = t;
        }
    }
    return lo;
}

fn main() i64 {
    var rng = Rng { state: 0x9e3779b97f4a7c15 };
    var data: [100]i64;
    for i in 0..data.len { data[i] = rng.next(1000); }
    println(checksum(&data));

    scatter(&rng, &data, 5);
    println(checksum(&data), " ", events);
    scatter(&rng, data[10..37], 3);
    scatter(&rng, data[99..], 2);
    scatter(&rng, data[50..50], 2);
    println(checksum(&data), " ", events);

    println(triangle(), " ", grid[N - 1][N - 1], " ", grid[0][N - 1], " ", grid[N - 1][0]);

    println(windows(&data), " ", windows(data[..2]), " ", windows(data[40..45]));
    var seen = 0;
    for h in hist { seen += h; }
    println(seen);

    let split = partition(&data, 500);
    var ok = true;
    for i in 0..data.len {
        if (i < split) != (data[i] < 500) { ok = false; }
    }
    println(split, " ", ok, " ", checksum(data[..split]), " ", checksum(data[split..]));
    return 0;
}
