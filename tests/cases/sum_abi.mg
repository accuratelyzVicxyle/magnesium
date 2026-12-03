// Enums with payloads are passed and returned by value like structs (a pointer to a private
// copy, and a hidden pointer for the result), through several calls, with mixed payloads.
enum Val {
    Int(i64),
    Real(f64),
    Pair(i32, f32),
    Text { s: *u8, n: i64 },
    Bytes([5]u8),
    Nothing,
}

enum Small { A(u8), B(bool), C }

fn show(v: Val) {
    match v {
        Val.Int(i) => { println("int ", i); }
        Val.Real(f) => { println("real ", f); }
        Val.Pair(a, b) => { println("pair ", a, " ", b); }
        Val.Text { s, n } => { println("text ", s, " ", n); }
        Val.Bytes(b) => { println("bytes ", b[0], b[1], b[2], b[3], b[4]); }
        Val.Nothing => { println("nothing"); }
    }
}

fn bump(v: Val) Val {
    match v {
        Val.Int(i) => { return Val.Int(i + 1); }
        Val.Real(f) => { return Val.Real(f * 2.0); }
        Val.Pair(a, b) => { return Val.Pair(a * 10, b + 0.5); }
        Val.Text { s, n } => { return Val.Text { s: s, n: n + 1 }; }
        Val.Bytes(b) => {
            var c = b;
            c[0] = 9;
            return Val.Bytes(c);
        }
        Val.Nothing => { return Val.Int(0); }
    }
}

// many arguments: some in registers, some on the stack
fn pick(a: Val, b: Small, c: i64, d: Val, e: f64, f: Small, g: Val, h: i64, i: Val, k: i64) Val {
    if c + h + k == 0 { return a; }
    match f {
        Small.A(x) => { if x == 1 { return d; } }
        Small.B(t) => { if t { return g; } }
        Small.C => { return i; }
    }
    if b is Small.C { return Val.Real(e); }
    return a;
}

fn chain(v: Val, depth: i64) Val {
    if depth == 0 { return bump(v); }
    let w = chain(v, depth - 1);
    return bump(w);
}

fn make(i: i64) Val {
    match i % 6 {
        0 => { return Val.Int(i); }
        1 => { return Val.Real(i as f64 / 4.0); }
        2 => { return Val.Pair(i as i32, 1.25); }
        3 => { return Val.Text { s: "abc", n: i }; }
        4 => { return Val.Bytes([1, 2, 3, 4, 5]); }
        _ => { return Val.Nothing; }
    }
}

fn smalls(a: Small, b: Small) Small {
    if a is Small.A(x) && b is Small.A(y) { return Small.A(x + y); }
    return Small.C;
}

fn main() {
    for i in 0..6 {
        show(make(i));
        show(chain(make(i), 3));
    }
    let r = pick(make(0), Small.A(2), 1, make(1), 2.5, Small.A(1), make(2), 2, make(3), 3);
    show(r);
    show(pick(make(0), Small.C, 1, make(1), 2.5, Small.B(true), make(2), 2, make(3), 3));
    show(pick(make(0), Small.C, 1, make(1), 2.5, Small.C, make(2), 2, make(4), 3));
    show(pick(make(0), Small.C, 1, make(1), 2.5, Small.B(false), make(2), 2, make(3), 3));
    show(pick(make(5), Small.C, 0, make(1), 2.5, Small.B(false), make(2), 0, make(3), 0));
    let s = smalls(Small.A(20), Small.A(22));
    if s is Small.A(x) { println("small ", x, " ", sizeof(Small), " ", sizeof(Val)); }
}
