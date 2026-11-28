// `type Name = T;` gives an existing type another name.

type Meters = Length;            // an alias may be used before the thing it names
type Length = f64;
type Byte = u8;
type Text = []Byte;
type Id = u32;
type Row = [4]i64;
type Grid = [3]Row;
type NodeRef = *Node;
type BinOp = fn(i64, i64) i64;
type Vec2 = Pair;                // alias of a struct
type Shade = Color;              // alias of an enum
type Words = []Text;

struct Pair { x: i64, y: i64 }
struct Node { value: i64, next: NodeRef }
enum Color { Red, Green = 5, Blue }

const ORIGIN_NAME: Text = "origin";
var g_ids: [3]Id = [7, 8, 9];
var g_grid: Grid;

fn Pair.sum(self: *Pair) i64 { return self.x + self.y; }
fn Vec2.scaled(self: Vec2, k: i64) Vec2 { return Vec2 { x: self.x * k, y: self.y * k }; }
fn Vec2.unit() Vec2 { return Pair { x: 1, y: 1 }; }

fn add(a: i64, b: i64) i64 { return a + b; }
fn mul(a: i64, b: i64) i64 { return a * b; }
fn apply(op: BinOp, a: i64, b: i64) i64 { return op(a, b); }

fn length(t: Text) i64 { return t.len; }
fn first(row: Row) i64 { return row[0]; }
fn total(l: NodeRef) i64 {
    var t = 0;
    var n = l;
    while n != null {
        t += n.value;
        n = n.next;
    }
    return t;
}

fn shade_name(s: Shade) Text {
    match s {
        Shade.Red => { return "red"; }
        Color.Green => { return "green"; }
        else => { return "blue"; }
    }
}

fn main() i64 {
    // an alias is the same type: values mix freely with the original
    let d: Meters = 2.5;
    let e: f64 = d * 2.0;
    let l: Length = e + d;
    println(d, " ", e, " ", l);
    let b: Byte = 'A';
    let c: u8 = b + 1;
    println(b, " ", c, " ", sizeof(Byte), " ", sizeof(Id), " ", sizeof(Row), " ", sizeof(Grid), " ", sizeof(Text));

    let t: Text = "aliased text";
    println(t, " ", length(t), " ", length("xy"), " ", ORIGIN_NAME);
    var words: [2]Text = ["two", "words"];
    let w: Words = &words;
    println(w[1], " ", w.len);

    var row: Row = [4, 3, 2, 1];
    g_grid[1] = row;
    g_grid[2][3] = 99;
    println(first(row), " ", g_grid[1][1], " ", g_grid[2][3], " ", g_ids[2]);

    var n2 = Node { value: 20, next: null };
    var n1 = Node { value: 10, next: &n2 };
    let head: NodeRef = &n1;
    println(total(head));

    let op: BinOp = mul;
    println(apply(add, 6, 7), " ", apply(op, 6, 7));

    // an alias of a struct shares its literals and methods
    var v = Vec2 { x: 3, y: 4 };
    let p: Pair = v;
    let s = v.scaled(10);
    let u = Vec2.unit();
    println(v.sum(), " ", p.sum(), " ", s.x, " ", s.y, " ", u.sum(), " ", Pair.unit().x);

    // an alias of an enum shares its members
    let sh: Shade = Shade.Blue;
    println(sh, " ", Shade.Green, " ", shade_name(Color.Red), " ", shade_name(Shade.Green), " ", shade_name(sh));

    // `type` is still an ordinary name everywhere else
    var type = 3;
    type += 1;
    println(type);
    return 0;
}
