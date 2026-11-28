// Optimizer stress test: loop rotation, hoisting, induction variables, address arithmetic.
// Every result is compared with the C reference in tests/ref/opt_loops.c.

struct P { x: i64, y: i64, w: i32, tag: i32 }

var grid: [64]i64;
var pts: [10]P;
var text: [16]u8;
var bound: i64;

fn show(name: *u8, v: i64) { println(name, " ", v); }

// A division that never runs when n == 0: hoisting it would trap on d == 0.
fn div_loop(n: i64, x: i64, d: i64) i64 {
    var s = 0;
    for i in 0..n { s += x / d + i; }
    return s;
}

fn rem_loop(n: i64, x: i64, d: i64) i64 {
    var s = 1;
    var i = 0;
    while i < n {
        s = s * 3 + x % d;
        i += 1;
    }
    return s;
}

// The counter advances by different amounts on different paths.
fn iv_steps(n: i64) i64 {
    var s = 0;
    var i = 0;
    while i < n {
        s += i * 24;
        if i % 3 == 0 { i += 2; } else { i += 1; }
        s ^= i * 7;
    }
    return s * 100 + i;
}

// Counting down, and the counter is used after the loop.
fn countdown(n: i64) i64 {
    var i = n;
    var s = 0;
    while i >= 0 {
        s += pts[i % 10].x + i * 56;
        i -= 3;
    }
    return s * 10 + i;
}

// Rows and columns of one array: later iterations read what earlier ones wrote.
fn matrix(n: i64) i64 {
    var s = 0;
    for i in 0..n {
        for j in 0..n {
            grid[i * 8 + j] = grid[j * 8 + i] + i - j;
            s += grid[i * 8 + j] * (j + 1);
        }
    }
    return s;
}

fn traverse(n: i64, limit: i64) i64 {
    var s = 0;
    for i in 0..n {
        let p = &pts[i];
        if p.w < 0 { continue; }
        s += p.x * 2 + p.y;
        p.y += 1;
        if s > limit { break; }
    }
    return s;
}

// The bound lives in memory and changes while the loop runs.
fn moving_bound() i64 {
    bound = 10;
    var i = 0;
    var s = 0;
    while i < bound {
        s += i;
        if i == 4 { bound = 7; }
        i += 1;
    }
    return s * 100 + bound;
}

fn narrow_counter() i64 {
    var c: u8 = 250;
    var s = 0;
    var k = 0;
    while c != 4 {
        s += (c as i64) * 3;
        c += 1;
        k += 1;
    }
    var d: i32 = 2147483646;
    var t = 0;
    for q in 0..4 {
        d += 1;
        t += (d as i64) >> 28;
    }
    return s * 1000 + k * 100 + t;
}

// `inv` is fixed in the inner loop only.
fn invariants(a: i64, b: i64, n: i64) i64 {
    var s = 0;
    var k = a;
    for i in 0..n {
        let inv = k * b + (a << 3);
        for j in 0..3 { s += inv + j * (a & 7); }
        k += 1;
    }
    return s;
}

fn bytes_scan(p: *u8, n: i64) i64 {
    var s = 0;
    for i in 0..n { s = s * 31 + (p[i] as i64) + (p[n - 1 - i] as i64) * 2; }
    return s;
}

fn iv_alias(n: i64) i64 {
    var s = 0;
    for i in 0..n {
        grid[i] = i * 9;
        s += grid[i / 2];
    }
    return s;
}

fn find(p: *i64, n: i64, key: i64) i64 {
    var i = 0;
    loop {
        if i >= n { return -1; }
        if p[i] == key { break; }
        i += 1;
    }
    return i;
}

// Two counters, one derived from the other, both live after the loop.
fn two_counters(n: i64) i64 {
    var i = 0;
    var off = 3;
    var s = 0;
    while i < n {
        s += grid[(off + i * 5) % 64];
        off += i;
        i += 1;
    }
    return s + off * 1000 + i;
}

// The loop variable of a `for` is read after a `break`, and by an inner `while`.
fn search2d(key: i64) i64 {
    var found = -1;
    for i in 0..8 {
        var j = 0;
        while j < 8 && grid[i * 8 + j] != key { j += 1; }
        if j < 8 {
            found = i * 100 + j;
            break;
        }
    }
    return found;
}

fn main() {
    for i in 0..64 { grid[i] = (i * 37) % 23 - 5; }
    for i in 0..10 { pts[i] = P { x: i * 5 - 7, y: 100 - i, w: (i % 4) as i32 - 1, tag: i as i32 }; }
    for i in 0..16 { text[i] = (i * 17 + 3) as u8; }

    show("div_loop zero", div_loop(0, 5, 0));
    show("div_loop", div_loop(4, 100, 7));
    show("rem_loop zero", rem_loop(0, 5, 0));
    show("rem_loop", rem_loop(5, 100, 7));
    show("iv_steps", iv_steps(20));
    show("iv_steps 0", iv_steps(0));
    show("countdown", countdown(17));
    show("countdown 0", countdown(0));
    show("matrix", matrix(8));
    show("traverse", traverse(10, 1000000));
    show("traverse limit", traverse(10, 150));
    show("traverse none", traverse(0, 0));
    show("moving_bound", moving_bound());
    show("narrow_counter", narrow_counter());
    show("invariants", invariants(5, 3, 4));
    show("invariants 0", invariants(5, 3, 0));
    show("bytes_scan", bytes_scan(&text[0], 16));
    show("bytes_scan 1", bytes_scan(&text[3], 1));
    show("iv_alias", iv_alias(20));
    show("find", find(&grid[0], 64, grid[41]));
    show("find none", find(&grid[0], 64, 12345));
    show("find empty", find(&grid[0], 0, 0));
    show("two_counters", two_counters(9));
    show("search2d", search2d(grid[30]));
    show("search2d none", search2d(-999));
    var total = 0;
    for i in 0..64 { total = total * 7 + grid[i]; }
    for i in 0..10 { total = total * 7 + pts[i].y; }
    show("total", total);
}
