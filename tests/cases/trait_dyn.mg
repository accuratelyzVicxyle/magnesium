// Trait objects: `*dyn Trait` is a data pointer and a vtable; calls go through the vtable.
// Values in arrays, slices, Vec, struct fields; passed and returned through several calls;
// default and derived methods in vtables; built-in types; `null` and `==`.
import "std/vec";

trait Shape {
    fn area(self: *Self) f64;
    fn name(self: *Self) *u8 { return "shape"; }           // a default: in the vtable too
    fn scale(self: *Self, k: f64, times: i64);
    fn label(self: *Self, buf: *FmtOut, a: i64, b: f32, c: u8, d: f64, e: i16, f: bool) {
        format(buf, "{}:{}:{}:{}:{}:{}:{}", self.name(), a, b, c, d, e, f);
    }
    fn unit() Self;                                        // not callable through *dyn (no receiver)
}

struct Circle { r: f64 }
struct Square { s: f64, tag: i64 }

impl Shape for Circle {
    fn area(self: *Circle) f64 { return 3.0 * self.r * self.r; }
    fn name(self: *Circle) *u8 { return "circle"; }
    fn scale(self: *Circle, k: f64, times: i64) { for i in 0..times { self.r *= k; } }
    fn unit() Circle { return Circle { r: 1.0 }; }
}
impl Shape for Square {
    fn area(self: *Square) f64 { return self.s * self.s; }
    fn scale(self: *Square, k: f64, times: i64) { for i in 0..times { self.s *= k; } }
    fn unit() Square { return Square { s: 1.0 }; }
}
impl Display for Circle {}
impl Display for Square {}

struct Scene { main: *dyn Shape, extra: *dyn Shape, count: i64 }

fn biggest(xs: []*dyn Shape) *dyn Shape {
    var best = xs[0];
    for x in xs { if x.area() > best.area() { best = x; } }
    return best;
}

// a *dyn value through several calls, with other arguments around it
fn pass3(a: i64, s: *dyn Shape, b: f64) *dyn Shape { return pass2(s, a, b); }
fn pass2(s: *dyn Shape, a: i64, b: f64) *dyn Shape { return pass1(b, a, s); }
fn pass1(b: f64, a: i64, s: *dyn Shape) *dyn Shape { s.scale(b, a); return s; }

fn total(s: Scene) f64 { return s.main.area() + s.extra.area(); }

fn describe(d: *dyn Display) { printfln("<{}>", d); }

fn main() {
    var c = Circle { r: 1.0 };
    var q = Square { s: 2.0, tag: 5 };
    var shapes: [2]*dyn Shape = [&c, &q];
    for s in shapes { println(s.name(), " ", s.area()); }
    let big = biggest(&shapes);
    println("biggest: ", big.name());

    let back = pass3(2, shapes[0], 2.0);   // scales c twice by 2
    println(back.area(), " ", c.r, " ", back == shapes[0], " ", back != shapes[1]);

    var scene = Scene { main: &q, extra: &c, count: 2 };
    println(total(scene));
    scene.extra.scale(0.5, 1);
    println(c.r, " ", total(scene));

    let sq: *dyn Shape = &q;
    var sb: [96]u8;
    let m = format(&sb, "[{}]", c);
    println(m, " ", &sb);

    var v: Vec[*dyn Shape];
    defer v.free();
    var circles: [3]Circle = [Circle { r: 1.0 }, Circle { r: 2.0 }, Circle { r: 3.0 }];
    for i in 0..3 { v.push(&circles[i]); }
    v.push(&q);
    var sum = 0.0;
    for s in v.items() { sum += s.area(); }
    println(v.len(), " ", sum);

    // `*dyn Display`: print through the vtable; built-in types have Display too
    let dc: *dyn Display = &c;
    let x: i64 = -42;
    let flag = true;
    let word: *u8 = "word";
    describe(dc);
    describe(&q);
    describe(&x);
    describe(&flag);
    describe(&word);
    println(dc, " ", sizeof(*dyn Shape));

    // null
    var none: *dyn Shape = null;
    println(none == null, " ", none != null, " ", sq == null);
    none = &c;
    println(none == null, " ", none.name());

    // a longer signature through the vtable (integer and float registers, small types)
    var o = FmtOut { write: to_stdout };
    for sh in shapes { sh.label(&o, 1, 2.5, 'x', 3.25, -7, true); print_char('\n'); }
}

fn to_stdout(out: *FmtOut, p: *u8, n: i64) { print_bytes(p, n); }
