// Bounds on type parameters (functions, structs, enums, methods, impls), several bounds,
// bounds passed on to other generics, `if T: Trait` decided at compile time.
import "traits/shapes" as sh;

trait Describe { fn describe(self: *Self) *u8; }
struct A { n: i64 }
struct B { n: i64 }
impl Describe for A { fn describe(self: *A) *u8 { return "an A"; } }
impl Describe for B { fn describe(self: *B) *u8 { return "a B"; } }
impl Eq for B {}
impl Eq for A {}
impl Hash for A {}
impl Display for A {}

fn max[T: Ord](a: T, b: T) T { if a < b { return b; } return a; }
fn clamp[T: Ord](x: T, lo: T, hi: T) T { return max(lo, min(x, hi)); }   // bounds passed on
fn min[T: Ord](a: T, b: T) T { if b < a { return b; } return a; }

fn same_hash[T: Eq + Hash](a: T, b: T) bool { return a == b && a.hash() == b.hash(); }
fn show_both[X: Describe + Display, Y: Describe](x: *X, y: *Y) { println(x.describe(), " ", *x, " / ", y.describe()); }

// a generic struct with a bound, a method that needs one more
struct Sorted[T: Ord] { items: [4]T, n: i64 }
fn Sorted[T].insert(self: *Sorted[T], x: T) {
    var i = self.n;
    while i > 0 && x < self.items[i - 1] {
        self.items[i] = self.items[i - 1];
        i -= 1;
    }
    self.items[i] = x;
    self.n += 1;
}
fn Sorted[T: Display].show(self: *Sorted[T]) {
    for i in 0..self.n { print(self.items[i], " "); }
    println("");
}

enum Tree[T: Ord] { Leaf, Node(*Tree[T], T, *Tree[T]) }
fn Tree[T].contains(self: *Tree[T], x: T) bool {
    match self {
        Leaf => { return false; }
        Node(l, v, r) => {
            if x < *v { return (*l).contains(x); }
            if *v < x { return (*r).contains(x); }
            return true;
        }
    }
}

// an impl for every instance whose arguments satisfy its bounds
struct Pair[X, Y] { x: X, y: Y }
impl Describe for Pair[X: Describe, Y] { fn describe(self: *Pair[X, Y]) *u8 { return self.x.describe(); } }
impl Display for Pair[X: Display, Y: Display] {}

// compile-time `if`: only the chosen branch is compiled
fn show[T](x: T) {
    if T: Display { println("shown: ", x); } else if T: Describe { println("described: ", x.describe()); } else { println("opaque"); }
}
fn kind[T]() *u8 {
    if T: Scalar + Ord { return "ordered scalar"; }
    if T: Scalar { return "scalar"; }
    return "other";
}

fn area_of[S: sh.Shape](s: *S) f64 { return s.area(); }

// `if T:` in a generic with bounds: checked at the definition both ways
fn shown[T: Eq](x: T, y: T) {
    if T: Display { println(x, if_eq(x, y)); } else { println("(no Display)", if_eq(x, y)); }
}
fn if_eq[T: Eq](a: T, b: T) *u8 { if a == b { return " =="; } return " !="; }

fn main() {
    println(max(3, 9), " ", max(2.5, -1.0), " ", clamp(15, 0, 10), " ", clamp(-3, 0, 10), " ", clamp(4, 0, 10));
    println(same_hash(A { n: 1 }, A { n: 1 }), " ", same_hash(A { n: 1 }, A { n: 2 }), " ", same_hash(7, 7));
    let a = A { n: 5 };
    let b = B { n: 6 };
    show_both(&a, &b);

    var s: Sorted[i64];
    for x in [5, 1, 4, 2] { s.insert(x); }
    s.show();

    var leaf: Tree[i64] = Tree.Leaf;
    var t1 = Tree.Node(&leaf, 3, &leaf);
    var t2 = Tree.Node(&t1, 7, &leaf);
    println(t2.contains(3), " ", t2.contains(7), " ", t2.contains(5));

    let p = Pair[A, i64] { x: a, y: 9 };
    println(p.describe(), " ", p);
    show(42);
    show(b);
    show(Pair[B, B] { x: b, y: b });
    println(kind[i64](), ", ", kind[bool](), ", ", kind[*u8](), ", ", kind[A]());
    let max_f = max[f32];
    println(max_f(1.5, 0.5), " ", area_of(&sh.Rect { w: 2.0, h: 2.5 }));
    shown(7, 7);
    shown(b, b);
    shown(a, A { n: 6 });
}
