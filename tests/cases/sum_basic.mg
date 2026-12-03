// Enums with payloads: declaration, construction, `match` with bindings, methods, `is`.
enum Shape {
    Circle(f64),
    Rect { w: f64, h: f64 },
    Empty,
}

fn Shape.area(self: *Shape) f64 {
    match self { // a pointer: the bindings are pointers into the value
        Shape.Circle(r) => { return 3.0 * *r * *r; }
        Shape.Rect { w, h } => { return *w * *h; }
        Shape.Empty => { return 0.0; }
    }
}

fn Shape.unit() Shape { return Shape.Rect { w: 1.0, h: 1.0 }; }

fn describe(s: Shape) {
    match s {
        Shape.Circle(r) if r > 10.0 => { println("big circle ", r); }
        Circle(r) => { println("circle ", r); } // the variant alone: the matched value's enum
        Rect { w, h: height } => { println("rect ", w, " x ", height); }
        _ => { println("empty"); }
    }
}

fn grow(s: *Shape) {
    match s {
        Shape.Circle(r) => { *r = *r * 2.0; }
        Shape.Rect { w, h: _ } => { *w += 1.0; }
        Shape.Empty => { }
    }
}

type Figure = Shape;

fn main() {
    var c = Shape.Circle(2.0);
    var r = Shape.Rect { w: 1.5, h: 2.0 };
    let e = Shape.Empty;
    let partial = Shape.Rect { w: 4.0 }; // fields not given are zero
    describe(c);
    describe(r);
    describe(e);
    describe(partial);
    describe(Shape.Circle(20.0));
    grow(&c);
    grow(&r);
    describe(c);
    describe(r);
    println(c.area(), " ", r.area(), " ", e.area(), " ", Shape.unit().area());
    let f: Figure = Figure.Circle(1.0);
    describe(f);
    if c is Shape.Circle(x) && x > 3.0 { println("is a circle of radius ", x); }
    if r is Shape.Circle(x) { println("not reached ", x); } else { println("r is not a circle"); }
    let b = r is Shape.Rect;
    println(b, " ", e is Shape.Circle, " ", !(e is Empty));
    var count = 0;
    let all = [c, r, e, f];
    for s in all {
        if s is Shape.Circle(_) { count += 1; }
    }
    println(count, " circles, ", sizeof(Shape), " bytes each");
    // `match` on a plain enum and on integers works as before, now also with `_`
    match count {
        1 => { println("one"); }
        _ => { println("several"); }
    }
}
