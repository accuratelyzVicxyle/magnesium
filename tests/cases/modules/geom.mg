// A module meant to be imported with a name: `import "modules/geom" as geom;`
// (tests/cases/modules.mg). Its names do not enter the shared namespace.

struct Point { x: i64, y: i64 }

enum Color { Red, Green = 5, Blue }

const ORIGIN = Point { x: 0, y: 0 };
const SCALE = 10;
var created: i64;

struct Box[T] { v: T }
fn Box[T].get(self: *Box[T]) T { return self.v; }

priv fn helper(x: i64) i64 { return x * SCALE; } // private: only this file sees it
priv var secret: i64 = 7;

fn Point.new(x: i64, y: i64) Point {
    created += 1;
    return Point { x: helper(x), y: helper(y) };
}
fn Point.sum(self: *Point) i64 { return self.x + self.y + secret - 7; }
priv fn Point.reset(self: *Point) { *self = ORIGIN; } // a private method
fn Point.clear(self: *Point) { self.reset(); }

fn twice[T](x: T) T { return x + x; }
fn area(p: Point) i64 { return p.x * p.y; }
type Coord = i64;
