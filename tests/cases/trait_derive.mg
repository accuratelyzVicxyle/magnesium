// Derived implementations of Eq, Ord, Hash and Display: an impl of one of std's traits that does
// not write the function gets one that goes through the fields (structs) or the tag and then the
// payload (enums with payloads). println, printf and format print any type with Display.
struct Inner { a: i64, tag: u8 }
impl Eq for Inner {}
impl Ord for Inner {}
impl Hash for Inner {}
impl Display for Inner {}

struct Rec {
    id: u16,
    name: *u8,
    text: []u8,
    grid: [2][3]i8,
    inner: Inner,
    ratio: f64,
    next: *Rec,
}
impl Eq for Rec { fn eq(self: *Rec, o: *Rec) bool { return self.id == o.id; } } // written by hand
impl Display for Rec {}

struct Empty {}
impl Display for Empty {}
impl Eq for Empty {}

enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Pair(Inner, Inner), Empty }
impl Eq for Shape {}
impl Ord for Shape {}
impl Display for Shape {}

enum Key { Id(i64), Name { first: u8, last: u8, proper: bool }, Nothing }
impl Eq for Key {}
impl Hash for Key {}
impl Display for Key {}

struct Box[T] { item: T, count: i64 }
impl Eq for Box[T: Eq] {}
impl Display for Box[T: Display] {}

fn main() {
    let i1 = Inner { a: 1, tag: 2 };
    let i2 = Inner { a: 1, tag: 0 };
    let i3 = Inner { a: 0, tag: 2 };
    println(i1, " ", i1 == i2, " ", i1 == Inner { a: 1, tag: 2 }, " ", i2 < i1, " ", i3 < i2, " ", i1 < i1);
    println(i1.hash() == Inner { a: 1, tag: 2 }.hash(), " ", i1.hash() == i2.hash());

    var r = Rec { id: 7, name: "seven", text: "bytes", inner: i1, ratio: 0.25 };
    r.grid[1][2] = -3;
    r.next = null;          // pointers print in hexadecimal
    let other = Rec { id: 7 };
    println(r == other, " ", r != Rec { id: 8 });
    printfln("{}", r);
    println(Empty {}, " ", Empty {} == Empty {});

    let shapes = [Shape.Circle(1.5), Shape.Rect { w: 2.0, h: 3.0 }, Shape.Pair(i1, i3), Shape.Empty];
    for s in shapes { print(s, "; "); }
    println("");
    println(shapes[0] == Shape.Circle(1.5), " ", shapes[0] == Shape.Circle(2.0), " ", shapes[1] == shapes[0],
            " ", Shape.Empty == Shape.Empty, " ", shapes[2] == Shape.Pair(i1, i3));
    // Ord: by variant first, then by the payload
    println(Shape.Circle(9.0) < Shape.Rect { w: 0.0, h: 0.0 }, " ", Shape.Circle(1.0) < Shape.Circle(2.0),
            " ", Shape.Empty > Shape.Pair(i1, i1), " ", Shape.Pair(i3, i1) < Shape.Pair(i1, i1),
            " ", Shape.Rect { w: 1.0, h: 2.0 } <= Shape.Rect { w: 1.0, h: 2.0 });

    let k1 = Key.Name { first: 'a', last: 'z', proper: true };
    let k2 = Key.Name { first: 'a', last: 'z', proper: true };
    println(k1, " ", Key.Id(-4), " ", Key.Nothing, " ", k1 == k2, " ", k1.hash() == k2.hash(), " ", Key.Id(1) == Key.Id(2),
            " ", Key.Id(1).hash() == Key.Nothing.hash());

    let b = Box[Inner] { item: i1, count: 2 };
    println(b, " ", b == Box[Inner] { item: i1, count: 2 }, " ", b == Box[Inner] { item: i2, count: 2 });
    let bs = Box[*u8] { item: "text", count: 1 };
    println(bs);

    var buf: [80]u8;
    let n = format(&buf, "[{}|{}]", k1, Shape.Circle(0.5));
    println(n, " ", &buf);
}
