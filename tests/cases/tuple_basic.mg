// Tuples: literals, element access, multiple results, destructuring, assignment, equality,
// tuples in structs, arrays, generics and globals.
import "std/option";
import "std/vec";

struct Rect { origin: (i64, i64), size: (u32, u32) }

fn divmod(a: i64, b: i64) (i64, i64) { return (a / b, a % b); }

fn minmax(xs: []i64) (i64, i64) {
    var lo = xs[0];
    var hi = xs[0];
    for x in xs {
        if x < lo { lo = x; }
        if x > hi { hi = x; }
    }
    return (lo, hi);
}

fn swap[A, B](p: (A, B)) (B, A) { return (p.1, p.0); }

fn first[A, B](p: *(A, B)) *A { return &p.0; }

var g_pair: (i64, *u8) = (7, "seven");
var g_nested: ((u8, bool), f64) = ((1, true), 2.5);
const ORIGIN = (0, 0);

fn main() {
    // literals and element access
    let t = (1, 2.5, true, "text");
    println(t.0, " ", t.1, " ", t.2, " ", t.3);
    var m = (10, (20, 30));
    m.1.0 = 21;
    m.0 += 1;
    println(m.0, " ", m.1.0, " ", m.1.1);
    let pm = &m;
    pm.1.1 = 31;
    println(m.1.1, " ", (*pm).0);

    // multiple results and destructuring
    let (q, r) = divmod(17, 5);
    println(q, " ", r);
    let (lo, hi) = minmax([4, -2, 9, 3][..]);
    println(lo, " ", hi);
    var (a, b) = (1, 2);
    a += 10;
    let (_, second) = divmod(9, 4);
    let ((x, y), z) = ((1, 2), 3);
    let (u, v): (u8, f32) = (200, 1.5);
    println(a, " ", b, " ", second, " ", x + y + z, " ", u, " ", v);

    // assignment to several places at once: the right side is evaluated first
    (a, b) = (b, a);
    println(a, " ", b);
    var arr = [1, 2, 3];
    (arr[0], arr[2]) = (arr[2], arr[0]);
    var s = Rect { origin: (5, 6), size: (7, 8) };
    (s.origin.0, _, s.size) = (50, 99, (70, 80));
    println(arr[0], arr[1], arr[2], " ", s.origin.0, " ", s.origin.1, " ", s.size.0, " ", s.size.1);
    var pair = (1, 2);
    (pair.0, pair.1) = (pair.1, pair.0);
    println(pair.0, " ", pair.1);

    // equality: element by element
    println((q, r) == (3, 2), " ", (q, r) != (3, 2), " ", ((1, 2), 3) == ((1, 2), 4));
    let w = (1, 'a', true);
    if w == (1, 'a', true) { println("same"); }

    // arrays, slices and for loops over tuples
    let pts = [(1, 10), (2, 20), (3, 30)];
    var sum = 0;
    for (i, j) in pts { sum += i * j; }
    for p in pts[1..] { sum += p.0; }
    println(sum, " ", pts[2].1);

    // generics: inference through tuples, tuples as type arguments
    let sw = swap((7, "seven"));
    println(sw.0, " ", sw.1);
    var pp = (3, 4.5);
    *first(&pp) = 30;
    println(pp.0);
    let o: Option[(i64, i64)] = Option.Some((1, 2));
    let o2 = Option.Some(("x", 2.5));
    if o is Some((oa, ob)) { println(oa + ob, " ", o2.unwrap().0); }
    var v = Vec[(i64, *u8)].new();
    v.push((2, "two"));
    v.push((1, "one"));
    for (n, name) in v.items() { print(n, "=", name, " "); }
    println();

    // globals and constants
    println(g_pair.0, " ", g_pair.1, " ", g_nested.0.0, " ", g_nested.0.1, " ", g_nested.1);
    g_pair = (8, "eight");
    let o3 = ORIGIN;
    println(g_pair.0, g_pair.1, " ", o3.0, o3.1);
    println(sizeof((u8, i64)), " ", sizeof(((i64, i64), u8)));
}
