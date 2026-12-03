// Operators on structs and enums with payloads, through std's traits (Add, Sub, Mul, Div, Rem,
// Neg, Eq, Ord): values, conditions, compound assignment, through pointers, in generic code.
struct V2 { x: f64, y: f64 }
impl Add for V2 { fn add(self: V2, o: V2) V2 { return V2 { x: self.x + o.x, y: self.y + o.y }; } }
impl Sub for V2 { fn sub(self: V2, o: V2) V2 { return V2 { x: self.x - o.x, y: self.y - o.y }; } }
impl Mul for V2 { fn mul(self: V2, o: V2) V2 { return V2 { x: self.x * o.x, y: self.y * o.y }; } }
impl Div for V2 { fn div(self: V2, o: V2) V2 { return V2 { x: self.x / o.x, y: self.y / o.y }; } }
impl Neg for V2 { fn neg(self: V2) V2 { return V2 { x: -self.x, y: -self.y }; } }
impl Eq for V2 { fn eq(self: *V2, o: *V2) bool { return self.x == o.x && self.y == o.y; } }

// a number type with every arithmetic operator; Ord written by hand
struct Mod7 { v: i64 }
fn m7(v: i64) Mod7 { return Mod7 { v: ((v % 7) + 7) % 7 }; }
impl Add for Mod7 { fn add(self: Mod7, o: Mod7) Mod7 { return m7(self.v + o.v); } }
impl Sub for Mod7 { fn sub(self: Mod7, o: Mod7) Mod7 { return m7(self.v - o.v); } }
impl Mul for Mod7 { fn mul(self: Mod7, o: Mod7) Mod7 { return m7(self.v * o.v); } }
impl Rem for Mod7 { fn rem(self: Mod7, o: Mod7) Mod7 { return m7(self.v % o.v); } }
impl Neg for Mod7 { fn neg(self: Mod7) Mod7 { return m7(-self.v); } }
impl Eq for Mod7 {}
impl Ord for Mod7 { fn less(self: *Mod7, o: *Mod7) bool { return self.v < o.v; } }

var calls: i64;
struct Counted { n: i64 }
impl Eq for Counted { fn eq(self: *Counted, o: *Counted) bool { calls += 1; return self.n == o.n; } }

enum Token { Num(i64), Op(u8), End }
impl Eq for Token {}

fn sum[T: Add](xs: []T) T {
    var total: T;                       // the zero value
    for x in xs { total = total + x; }
    return total;
}

fn largest[T: Ord](xs: []T) T {
    var best = xs[0];
    for x in xs { if x > best { best = x; } }
    return best;
}

fn count_eq[T: Eq](xs: []T, v: T) i64 {
    var n = 0;
    for x in xs { if x == v { n += 1; } }
    return n;
}

fn main() {
    let a = V2 { x: 1.0, y: 2.0 };
    let b = V2 { x: 3.0, y: 5.0 };
    let c = a + b * b - a / V2 { x: 2.0, y: 4.0 };
    println(c.x, " ", c.y, " ", (-c).x, " ", a == a, " ", a == b, " ", a != b);
    var acc = a;
    acc += b;
    acc -= V2 { x: 0.5, y: 0.5 };
    acc *= b;
    println(acc.x, " ", acc.y);
    let pa = &a;
    let pb = &b;
    println(*pa == *pb, " ", *pa + *pb == V2 { x: 4.0, y: 7.0 });
    if a + b == (V2 { x: 4.0, y: 7.0 }) && !(a == b) { println("conditions"); }

    let x = m7(5);
    let y = m7(4);
    println((x + y).v, " ", (x - y).v, " ", (y - x).v, " ", (x * y).v, " ", (x % y).v, " ", (-x).v);
    println(x < y, " ", x > y, " ", x <= y, " ", x >= y, " ", x <= m7(12), " ", x == m7(12), " ", x != m7(12));
    var ms = [m7(3), m7(6), m7(2)];
    println(sum(&ms).v, " ", largest(&ms).v, " ", count_eq(&ms, m7(9)));
    var vs = [a, b, a];
    let s = sum(&vs);
    println(s.x, " ", s.y, " ", count_eq(&vs, a));
    var ints = [3, 1, 4, 1, 5];
    println(sum(&ints), " ", largest(&ints), " ", count_eq(&ints, 1));

    // the receivers of Eq get the operands' addresses: one call per comparison
    let p = Counted { n: 1 };
    let q = Counted { n: 1 };
    if p == q && p != (Counted { n: 2 }) { println("eq calls: ", calls); }

    // `==` on an enum with payloads (derived: the tag, then the payload)
    let t1 = Token.Num(3);
    let t2 = Token.Op('+');
    println(t1 == Token.Num(3), " ", t1 == Token.Num(4), " ", t1 == t2, " ", t2 == Token.Op('+'), " ", Token.End == Token.End,
            " ", t2 != Token.End);
    var toks = [Token.Num(1), Token.End, Token.Num(1)];
    println(count_eq(&toks, Token.Num(1)));
}
