// Matching through a pointer changes the payload in place; enums with payloads inside
// structs, arrays and globals; a recursive type through a pointer.
enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }
enum List { Nil, Cons(i64, *List) }
enum Tree { Leaf(i64), Node { left: *Tree, right: *Tree } }

struct Item {
    name: *u8,
    shape: Shape,
    count: i64,
}

var g_shape: Shape = Shape.Rect { w: 2.0, h: 3.0 };
var g_items: [2]Shape = [Shape.Circle(1.0), Shape.Empty];
var g_zero: Shape; // the zero value: the first variant, zeroed

fn scale(s: *Shape, k: f64) {
    match s {
        Shape.Circle(r) => { *r *= k; }
        Shape.Rect { w, h } => {
            *w *= k;
            *h *= k;
        }
        Shape.Empty => { }
    }
}

fn area(s: Shape) f64 {
    match s {
        Shape.Circle(r) => { return 3.0 * r * r; }
        Shape.Rect { w, h } => { return w * h; }
        Shape.Empty => { return 0.0; }
    }
}

fn sum(l: *List) i64 {
    var total = 0;
    var p = l;
    while *p is List.Cons(v, next) {
        total += v;
        p = next;
    }
    return total;
}

fn tree_sum(t: *Tree) i64 {
    match t {
        Tree.Leaf(v) => { return *v; }
        Tree.Node { left, right } => { return tree_sum(*left) + tree_sum(*right); }
    }
}

fn double_leaves(t: *Tree) {
    match t {
        Tree.Leaf(v) => { *v *= 2; }
        Tree.Node { left, right } => {
            double_leaves(*left);
            double_leaves(*right);
        }
    }
}

fn main() {
    var item = Item { name: "box", shape: Shape.Rect { w: 1.0, h: 2.0 }, count: 3 };
    scale(&item.shape, 2.0);
    println(item.name, " ", area(item.shape), " ", item.count);
    match &item.shape {
        Shape.Rect { w, h: _ } => { *w = 10.0; }
        _ => { }
    }
    println(area(item.shape));
    var shapes: [3]Shape;
    shapes[0] = Shape.Circle(1.0);
    shapes[1] = Shape.Rect { w: 2.0, h: 2.0 };
    for i in 0..3 { scale(&shapes[i], 3.0); }
    var total = 0.0;
    for s in shapes { total += area(s); }
    println(total, " ", shapes[2] is Shape.Circle(_));
    scale(&g_shape, 0.5);
    scale(&g_items[0], 2.0);
    println(area(g_shape), " ", area(g_items[0]), " ", g_items[1] is Shape.Empty, " ", area(g_zero));
    var n3 = List.Nil;
    var n2 = List.Cons(3, &n3);
    var n1 = List.Cons(2, &n2);
    var n0 = List.Cons(1, &n1);
    println(sum(&n0), " ", sizeof(List));
    match &n1 {
        List.Cons(v, _) => { *v = 20; }
        List.Nil => { }
    }
    println(sum(&n0));
    var l1 = Tree.Leaf(1);
    var l2 = Tree.Leaf(2);
    var l3 = Tree.Leaf(3);
    var inner = Tree.Node { left: &l2, right: &l3 };
    var root = Tree.Node { left: &l1, right: &inner };
    println(tree_sum(&root));
    double_leaves(&root);
    println(tree_sum(&root), " ", tree_sum(&inner));
}
