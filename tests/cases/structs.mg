struct Vec3 { x: f64, y: f64, z: f64 }

struct Body {
    pos: Vec3,
    mass: f64,
    id: i32,
    tag: u8,
}

struct Node {
    value: i64,
    next: *Node,
}

struct Rgb { r: u8, g: u8, b: u8 }

fn Vec3.new(x: f64, y: f64, z: f64) Vec3 {
    return Vec3 { x: x, y: y, z: z };
}

fn Vec3.add(a: Vec3, b: Vec3) Vec3 {
    return Vec3 { x: a.x + b.x, y: a.y + b.y, z: a.z + b.z };
}

fn Vec3.dot(self: *Vec3, o: *Vec3) f64 {
    return self.x * o.x + self.y * o.y + self.z * o.z;
}

fn Vec3.scale(self: *Vec3, k: f64) {
    self.x *= k;
    self.y *= k;
    self.z *= k;
}

fn Vec3.len(self: Vec3) f64 {
    return sqrt(self.dot(&self));
}

fn mutate_copy(v: Vec3) f64 {
    var local = v;
    local.x = 100.0;
    return local.x + v.x;
}

fn push(head: *Node, value: i64) *Node {
    let n: *Node = alloc(sizeof(Node));
    n.value = value;
    n.next = head;
    return n;
}

fn sum_array(xs: [4]i64) i64 {
    var s = 0;
    for i in 0..4 { s += xs[i]; }
    return s;
}

fn make_array(k: i64) [4]i64 {
    return [k, k * 2, k * 3, k * 4];
}

fn brighten(c: Rgb) Rgb {
    return Rgb { r: c.r + 10, g: c.g + 10, b: c.b + 10 };
}

fn main() i64 {
    let a = Vec3.new(1.0, 2.0, 3.0);
    var b = Vec3 { x: 4.0, y: 5.0, z: 6.0 };
    let c = a.add(b);
    println(c.x, " ", c.y, " ", c.z);
    println(a.dot(&b));
    b.scale(2.0);
    println(b.x, " ", b.y, " ", b.z);
    println(Vec3.new(3.0, 4.0, 0.0).len());

    // value semantics
    var d = a;
    d.x = 42.0;
    println(a.x, " ", d.x);
    println(mutate_copy(a), " ", a.x);

    // nested structs, partial literals are zero-filled
    var body = Body { pos: a, mass: 2.5, id: 7 };
    body.pos.y += 10.0;
    let bp = &body;
    bp.pos.z = -1.0;
    println(body.pos.x, " ", body.pos.y, " ", body.pos.z, " ", body.mass, " ", body.id, " ", body.tag);
    println(sizeof(Vec3), " ", sizeof(Body), " ", sizeof(Node), " ", sizeof(Rgb));

    // heap-allocated linked list
    var head: *Node = null;
    for i in 1..6 { head = push(head, i * i); }
    var total = 0;
    var it = head;
    while it != null {
        total += it.value;
        let dead = it;
        it = it.next;
        free(dead);
    }
    println(total);

    // arrays by value
    var xs = make_array(3);
    xs[0] = 100;
    let ys = xs;
    xs[1] = 0;
    println(sum_array(xs), " ", sum_array(ys), " ", sum_array(make_array(1)));
    var grid: [3][3]i32;
    for i in 0..3 { for j in 0..3 { grid[i][j] = (i * 3 + j) as i32; } }
    println(grid[0][0], " ", grid[1][1], " ", grid[2][2]);
    var points: [2]Vec3;
    points[1] = Vec3.new(7.0, 8.0, 9.0);
    points[0] = points[1];
    points[0].x = 1.0;
    println(points[0].x, " ", points[1].x, " ", points[0].z);

    // tiny structs (3 bytes) by value
    let px = brighten(Rgb { r: 250, g: 20, b: 30 });
    var palette: [3]Rgb;
    palette[2] = px;
    println(px.r, " ", px.g, " ", palette[2].b, " ", palette[0].r);
    return 0;
}
