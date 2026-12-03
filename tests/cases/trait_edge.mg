// Edge cases: impls for generic types (block methods, defaults, derived), a *dyn Display field in a
// derived Display, derived traits for a many-variant enum and an empty struct, Vec of Option of enum.
import "std/option";
import "std/vec";
trait Shape { fn area(self: *Self) f64; fn describe(self: *Self) { println("area ", self.area()); } }
struct Pair[A, B] { a: A, b: B }
impl Shape for Pair[A: Shape, B: Shape] { fn area(self: *Self) f64 { return self.a.area() + self.b.area(); } }
impl Display for Pair[A: Display, B: Display] {}
impl Eq for Pair[A: Eq, B: Eq] {}
struct Sq { s: f64 }
impl Shape for Sq { fn area(self: *Sq) f64 { return self.s * self.s; } }
impl Display for Sq {}
struct Holder { label: *u8, item: *dyn Display, more: [2]Option[i64] }
impl Display for Holder {}
enum Big { V0, V1(i64), V2, V3(u8, u8), V4 { x: i64 }, V5, V6, V7, V8, V9, V10(Option[i64]) }
impl Eq for Big {}
impl Ord for Big {}
impl Hash for Big {}
impl Display for Big {}
struct Unit {}
impl Eq for Unit {}
impl Ord for Unit {}
impl Hash for Unit {}
impl Display for Unit {}
// built-in types' trait functions as values, also through a type parameter
fn apply_less[T: Ord](a: T, b: T) bool { let f = T.less; return f(&a, &b); }

fn main() {
    let lt = i64.less;
    var i3: i64 = 3;
    var i4: i64 = 4;
    let hb: fn(*u8) u64 = u8.hash;
    var c7: u8 = 7;
    println(lt(&i3, &i4), " ", apply_less(5, 2), " ", apply_less(1.5, 2.5), " ", hb(&c7) == c7.hash());
    let p = Pair[Sq, Sq] { a: Sq { s: 1.0 }, b: Sq { s: 2.0 } };
    p.describe();
    let d: *dyn Shape = &p;
    d.describe();
    println(p, " ", Pair[i64, bool] { a: 1, b: true } == Pair[i64, bool] { a: 1, b: true });
    var x: i64 = 5;
    let h = Holder { label: "h", item: &x, more: [Option.Some(1), Option[i64].None] };
    println(h);
    let bs = [Big.V0, Big.V1(3), Big.V3(1, 2), Big.V4 { x: -1 }, Big.V10(Option.Some(7)), Big.V9];
    for b in bs { print(b, " "); }
    println("");
    println(Big.V1(3) == Big.V1(3), " ", Big.V1(3) < Big.V1(4), " ", Big.V9 < Big.V1(0), " ", Big.V3(1, 2) < Big.V3(1, 3),
            " ", Big.V10(Option.Some(7)).hash() == Big.V10(Option.Some(7)).hash(), " ", Big.V2.hash() == Big.V5.hash());
    println(Unit {} == Unit {}, " ", Unit {} < Unit {}, " ", Unit {}.hash() == Unit {}.hash(), " ", Unit {});
    var v: Vec[Option[Big]];
    v.push(Option.Some(Big.V2));
    v.push(Option[Big].None);
    println(v);
}
