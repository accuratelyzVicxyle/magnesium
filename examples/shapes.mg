// Structs, methods, enums and function pointers.
import "std/math";

enum Kind { Circle, Rect }

struct Shape {
    kind: i32,
    w: f64, // radius for circles
    h: f64,
}

fn Shape.circle(r: f64) Shape { return Shape { kind: Kind.Circle, w: r }; }
fn Shape.rect(w: f64, h: f64) Shape { return Shape { kind: Kind.Rect, w: w, h: h }; }

fn Shape.area(self: *Shape) f64 {
    if self.kind == Kind.Circle { return PI * self.w * self.w; }
    return self.w * self.h;
}

fn Shape.grow(self: *Shape, factor: f64) {
    self.w *= factor;
    self.h *= factor;
}

fn total(shapes: *Shape, n: i64, measure: fn(*Shape) f64) f64 {
    var sum = 0.0;
    for i in 0..n { sum += measure(&shapes[i]); }
    return sum;
}

fn main() {
    var shapes: [3]Shape = [Shape.circle(1.0), Shape.rect(2.0, 3.0), Shape.rect(4.0, 0.5)];
    println("total area: ", total(&shapes, 3, Shape.area));
    for i in 0..3 { shapes[i].grow(2.0); }
    println("after grow: ", total(&shapes, 3, Shape.area));
    println("sizeof(Shape) = ", sizeof(Shape), " bytes");
}
