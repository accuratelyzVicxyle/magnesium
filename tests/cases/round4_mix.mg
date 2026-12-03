// Features of 0.4.0 used together: enums with payloads, tuples, closures, traits and inline
// assembly (each was built and tested on its own first).
import "std/vec";
import "std/option";
import "std/map";

trait Shape {
    fn area(self: *Self) f64;
}

struct Circle { r: f64 }
struct Sq { s: f64 }
impl Shape for Circle { fn area(self: *Circle) f64 { return 3.0 * self.r * self.r; } }
impl Shape for Sq { fn area(self: *Sq) f64 { return self.s * self.s; } }

struct P { x: i64, y: i64 }
impl Eq for P {}
impl Ord for P {}
impl Hash for P {}
impl Display for P {}
impl Add for P { fn add(self: P, o: P) P { return P { x: self.x + o.x, y: self.y + o.y }; } }

enum Tok { Num(i64), Op(u8), End }
impl Eq for Tok {}
impl Display for Tok {}

union Bits { f: f64, u: u64 }

// A closure inside a generic with a bound: the body is checked once for any `T: Shape`,
// and compiled per instance.
fn sum_areas[T: Shape](xs: []T, scale: f64) f64 {
    var total = 0.0;
    let t = &total;
    let add = |s: *T| { *t += s.area() * scale; };
    for i in 0..xs.len { add(&xs[i]); }
    return total;
}

fn describe(t: (Tok, Option[i64])) i64 {
    match t {
        (Tok.Num(n), Some(k)) => { return n + k; }
        (Tok.Num(n), None) => { return n; }
        (Tok.Op(c), _) => { return c as i64; }
        (Tok.End, _) => { return -1; }
    }
}

fn popcount(x: u64) u64 {
    var n: u64;
    asm x86_64 (out(reg) n, in(reg) x, nomem) { "popcnt {n}, {x}" }
    asm aarch64 (out(reg) n, in(reg) x, nomem, clobber(v31)) {
        "fmov d31, {x}"
        "cnt v31.8b, v31.8b"
        "addv b31, v31.8b"
        "fmov {n:w}, s31"
    }
    return n;
}

fn main() {
    // tuples of structs compare through the structs' Eq
    let a = (P { x: 1, y: 2 }, 3);
    println(a == (P { x: 1, y: 2 }, 3), " ", a != (P { x: 1, y: 9 }, 3));

    // a closure that uses an overloaded operator and Display
    let base = P { x: 10, y: 20 };
    let shift = |q: P| q + base;
    println(shift(P { x: 1, y: 1 }));

    // a trait object captured by a closure
    var c = Circle { r: 1.0 };
    let s: *dyn Shape = &c;
    let twice = || s.area() * 2.0;
    println(twice());

    // the bounded generic with a closure inside, two instances
    var circles: [2]Circle = [Circle { r: 1.0 }, Circle { r: 2.0 }];
    var squares: [2]Sq = [Sq { s: 2.0 }, Sq { s: 3.0 }];
    println(sum_areas(&circles, 1.0), " ", sum_areas(&squares, 0.5));

    // enums with payloads: derived Eq and Display, matched inside tuples
    println(Tok.Op('+'), " ", Tok.Num(7) == Tok.Num(7), " ", Tok.End != Tok.Num(0));
    println(describe((Tok.Num(40), Option.Some(2))), " ", describe((Tok.Op('A'), Option[i64].None)), " ", describe((Tok.End, Option.Some(5))));

    // inline assembly reached through a closure
    let pc = |x: u64| popcount(x);
    println(pc(0xFF), " ", pc(0x8000000000000001));

    // sorting: by a closure, and by Ord
    var pts: Vec[P];
    defer pts.free();
    pts.push(P { x: 3, y: 0 });
    pts.push(P { x: 1, y: 5 });
    pts.push(P { x: 2, y: 2 });
    pts.sort(|l, r| l.y < r.y);
    for p in pts.items() { print(p, " "); }
    println("");
    pts.sort_ord();
    for p in pts.items() { print(p, " "); }
    println("");

    // a struct as a Map key (Eq + Hash)
    var m: Map[P, i64];
    defer m.free();
    m.put(P { x: 1, y: 1 }, 100);
    m.put(P { x: 2, y: 2 }, 200);
    var found = false;
    println(m.get(P { x: 2, y: 2 }, &found), " ", found);

    // a union inside a tuple
    var b = Bits { f: 1.0 };
    let tb = (b, 7);
    printfln("{:#x} {}", tb.0.u, tb.1);
}
