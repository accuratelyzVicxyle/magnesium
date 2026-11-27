import "std/math";

struct Pair { a: i64, b: i64 }
struct Matrix { m: [2][2]i64 }
struct Stack { data: *i64, len: i64, cap: i64 }

fn Pair.swapped(self: Pair) Pair { return Pair { a: self.b, b: self.a }; }
fn Pair.sum(self: *Pair) i64 { return self.a + self.b; }

fn Matrix.identity() Matrix {
    var r: Matrix;
    r.m[0][0] = 1;
    r.m[1][1] = 1;
    return r;
}

fn Matrix.mul(x: Matrix, y: Matrix) Matrix {
    var r: Matrix;
    for i in 0..2 {
        for j in 0..2 {
            for k in 0..2 { r.m[i][j] += x.m[i][k] * y.m[k][j]; }
        }
    }
    return r;
}

// fast Fibonacci by matrix exponentiation
fn fib(n: u64) i64 {
    var result = Matrix.identity();
    var base = Matrix { m: [[1, 1], [1, 0]] };
    var e = n;
    while e > 0 {
        if e & 1 == 1 { result = result.mul(base); }
        base = base.mul(base);
        e >>= 1;
    }
    return result.m[0][1];
}

fn Stack.push(self: *Stack, v: i64) {
    if self.len == self.cap {
        self.cap = max(8, self.cap * 2);
        self.data = realloc(self.data, self.cap * sizeof(i64));
    }
    self.data[self.len] = v;
    self.len += 1;
}

fn Stack.pop(self: *Stack) i64 {
    self.len -= 1;
    return self.data[self.len];
}

fn apply(p: Pair, f: fn(Pair) Pair) Pair { return f(p); }
fn double_pair(p: Pair) Pair { return Pair { a: p.a * 2, b: p.b * 2 }; }

fn in_range(x: i64, lo: i64, hi: i64) bool {
    return x >= lo && x < hi || x == -1 && lo == 0;
}

fn first_negative(xs: *i64, n: i64) i64 {
    var i = 0;
    while i < n && xs[i] >= 0 { i += 1; }
    return i;
}

fn search(grid: *[3][3]i32, want: i32) i64 {
    for i in 0..3 {
        defer print("row", i, " ");
        for j in 0..3 {
            if grid[i][j] == want { return i * 3 + j; }
        }
    }
    return -1;
}

fn after_return() i64 {
    return 1;
    println("never");
}

fn popcount(x: u64) i64 {
    var n = 0;
    var v = x;
    while v != 0 {
        v &= v - 1;
        n += 1;
    }
    return n;
}

fn main() {
    // struct values through methods, temporaries and function pointers
    var p = Pair { a: 1, b: 2 };
    p = p.swapped();
    println(p.a, " ", p.b, " ", p.swapped().swapped().sum());
    let q = apply(p, double_pair);
    let f = Pair.swapped;
    println(q.a, " ", q.b, " ", apply(q, f).a);
    println(fib(50), " ", fib(90));

    // growable stack
    var s: Stack;
    defer free(s.data);
    for i in 0..100 { s.push(i * i); }
    var top = 0;
    for i in 0..3 { top += s.pop(); }
    println(top, " ", s.len, " ", s.cap);

    // short-circuit chains, as values
    println(in_range(5, 0, 10), " ", in_range(10, 0, 10), " ", in_range(-1, 0, 10), " ", in_range(-1, 1, 10));
    var xs: [5]i64 = [3, 1, 4, -1, 5];
    println(first_negative(&xs, 5), " ", first_negative(&xs, 2));
    let both = xs[0] > 2 && xs[1] > 2;
    let either = xs[0] > 2 || xs[1] > 2;
    println(both, " ", either, " ", !both && either);

    // defers on early return from nested loops
    var grid: [3][3]i32 = [[1, 2, 3], [4, 5, 6], [7, 8, 9]];
    println("-> ", search(&grid, 5));
    println("-> ", search(&grid, 99));
    println(after_return());

    // address-of chains
    var x = 5;
    var px = &x;
    let pp = &px;
    **pp += 1;
    println(x, " ", px == *pp);

    // big locals, many allocations
    println(popcount(0xff00ff), " ", popcount(0xffff_ffff_ffff_ffff));
    var big: [100000]i64;
    big[99999] = 7;
    println(big[0], " ", big[99999], " ", sizeof([100000]i64));
    var blocks: [64]*u8;
    for i in 0..64 {
        blocks[i] = alloc(i * 37 + 1);
        mem_fill(blocks[i], i as u8, i * 37 + 1);
    }
    var check = 0;
    for i in 0..64 {
        check += blocks[i][i * 37] as i64;
        free(blocks[i]);
    }
    let again: *u8 = alloc(2000000);
    again[1999999] = 1;
    free(again);
    println(check);
}
