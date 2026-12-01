// Generic functions, structs, methods and aliases: inference, explicit type arguments,
// literals that take the type another argument fixed, nesting, recursion.

fn max[T](a: T, b: T) T {
    if a > b { return a; }
    return b;
}

fn sum[T](xs: []T) T {
    var total: T;
    for x in xs { total = total + x; }
    return total;
}

fn apply[A, B](f: fn(A) B, x: A) B { return f(x); }
fn half(x: i64) f64 { return x as f64 / 2.0; }
fn size_of[T](p: *T) i64 { return sizeof(T); }

struct Pair[A, B] { first: A, second: B }

fn Pair[A, B].new(a: A, b: B) Pair[A, B] { return Pair[A, B] { first: a, second: b }; }
fn Pair[A, B].swap(self: *Pair[A, B]) Pair[B, A] { return Pair[B, A] { first: self.second, second: self.first }; }
fn Pair[A, B].with_second[C](self: *Pair[A, B], c: C) Pair[A, C] { return Pair[A, C] { first: self.first, second: c }; }

// a generic linked list, with a generic struct inside a generic struct
struct Node[T] { value: T, next: *Node[T] }
struct List[T] { head: *Node[T], count: i64 }

fn List[T].push(self: *List[T], v: T) {
    let n: *Node[T] = alloc(sizeof(Node[T]));
    *n = Node[T] { value: v, next: self.head };
    self.head = n;
    self.count += 1;
}

fn length[T](n: *Node[T]) i64 { // recursion at the same types
    if n == null { return 0; }
    return 1 + length(n.next);
}

struct Counter { n: i64 }
fn Counter.zero() Counter { return Counter { n: 0 }; }
fn make[T]() T { return T.zero(); } // T.f(): a static function of the type argument

type Grid[T] = [2][3]T;

fn total[T](g: *Grid[T]) T {
    var t: T;
    for row in g {
        for v in row { t = t + v; }
    }
    return t;
}

fn main() {
    let small: u8 = 200;
    println(max(3, 9), " ", max(small, 7), " ", max(7, small), " ", max(2.5, -1.0), " ", max[i32](-4, -7));
    println(max('a', 'z'), " ", max[u64](1, 2));
    var xs = [1.5, 2.5, 3.0];
    let ints: [4]i16 = [1, 2, 3, 4];
    println(sum(&xs), " ", sum(&ints), " ", sum(xs[1..]));
    println(apply(half, 7), " ", size_of(&xs), " ", size_of(&small));
    let f = max[i64];
    let g: fn(f64, f64) f64 = max[f64];
    println(f(10, 20), " ", g(0.5, 0.25));

    var p = Pair.new(1, "one");
    let q = p.swap();
    println(p.first, " ", p.second, " | ", q.first, " ", q.second);
    let r = p.with_second(true);
    println(r.first, " ", r.second);
    let lit: Pair[i64, bool] = Pair { first: 5, second: false }; // type arguments from the expected type
    println(lit.first, " ", lit.second);
    var nested: Pair[Pair[i64, u8], [2]i64];
    nested.first.second = 255;
    nested.second[1] = -1;
    println(nested.first.second, " ", nested.second[1], " ", sizeof(Pair[Pair[i64, u8], [2]i64]));

    var l: List[[]u8];
    l.push("a");
    l.push("bc");
    l.push("def");
    println(l.count, " ", length(l.head), " ", l.head.value, " ", l.head.next.value.len);
    var ln: List[List[i64]];
    ln.push(List[i64] { });
    ln.head.value.push(42);
    println(ln.head.value.head.value);

    let c = make[Counter]();
    println(c.n);
    var grid: Grid[i64] = [[1, 2, 3], [4, 5, 6]];
    println(total(&grid));
}
