// Generic enums with payloads: instances, inference of the type arguments, methods and
// static functions, generic functions that take and return them.
enum Maybe[T] {
    Nothing,
    Just(T),
}

enum Either[L, R] {
    Left(L),
    Right(R),
}

fn Maybe[T].just(x: T) Maybe[T] { return Maybe[T].Just(x); }

fn Maybe[T].or(self: Maybe[T], other: T) T {
    match self {
        Just(v) => { return v; }
        Nothing => { return other; }
    }
}

fn Maybe[T].map[U](self: Maybe[T], f: fn(T) U) Maybe[U] {
    if self is Just(v) { return Maybe[U].Just(f(v)); }
    return Maybe[U].Nothing;
}

fn Either[L, R].flip(self: Either[L, R]) Either[R, L] {
    match self {
        Left(l) => { return Either[R, L].Right(l); }
        Right(r) => { return Either[R, L].Left(r); }
    }
}

fn first[T](xs: []T) Maybe[T] {
    if xs.len == 0 { return Maybe.Nothing; } // the expected type supplies T
    return Maybe.Just(xs[0]);
}

fn unwrap_all[T](xs: []Maybe[T], dflt: T) T {
    var last = dflt;
    for x in xs { last = x.or(last); }
    return last;
}

fn len_of(s: *u8) i64 { return strlen(s); }

struct Point { x: i64, y: i64 }

fn main() {
    let a = Maybe.Just(42);          // Maybe[i64], inferred from the payload
    let b: Maybe[u8] = Maybe.Just(7); // Maybe[u8]: the 7 takes the expected type
    let n = Maybe[f64].Nothing;
    println(a.or(0), " ", b.or(0), " ", n.or(1.5), " ", sizeof(Maybe[u8]), " ", sizeof(Maybe[i64]));
    let s = Maybe.just("seven");
    println(s.map(len_of).or(-1), " ", Maybe[*u8].Nothing.map(len_of).or(-1));
    let xs = [3, 4, 5];
    let empty: []i64 = xs[0..0];
    println(first(&xs).or(-1), " ", first(empty).or(-1));
    let ms = [Maybe.Just(1), Maybe[i64].Nothing, Maybe.Just(3), Maybe[i64].Nothing];
    println(unwrap_all(&ms, 0));
    let e: Either[i64, *u8] = Either.Left(5);
    match e.flip() {
        Left(text) => { println("left ", text); }
        Right(num) => { println("right ", num); }
    }
    let p = Maybe.Just(Point { x: 1, y: 2 });
    if p is Just(pt) { println(pt.x + pt.y); }
    let nested = Maybe.Just(Maybe.Just(9));
    match nested {
        Just(Just(v)) => { println("just just ", v); }
        Just(Nothing) => { println("just nothing"); }
        Nothing => { println("nothing"); }
    }
}
