// Traits: declarations, impls (functions written in the impl, existing methods, defaults),
// static functions, `Self`, impls for built-in types, trait methods as values, modules.
import "traits/shapes" as sh;

trait Animal {
    fn name(self: *Self) *u8;
    fn legs(self: *Self) i64 { return 4; }                    // a default
    fn describe(self: *Self) {                                  // a default that calls the others
        println(self.name(), " has ", self.legs(), " legs");
    }
    fn make(id: i64) Self;                                      // a static function
    fn renamed(self: Self, id: i64) Self;                       // takes and returns Self by value
}

struct Dog { id: i64 }
struct Bird { id: i64, wings: i64 }

impl Animal for Dog {
    fn name(self: *Dog) *u8 { return "dog"; }
    fn make(id: i64) Dog { return Dog { id: id }; }
    fn renamed(self: Self, id: i64) Self { return Self { id: id }; }   // `Self` is Dog here
}

// conformance over methods declared elsewhere: the impl only names the trait
fn Bird.name(self: *Bird) *u8 { return "bird"; }
fn Bird.legs(self: *Bird) i64 { return 2; }
fn Bird.make(id: i64) Bird { return Bird { id: id, wings: 2 }; }
fn Bird.renamed(self: Bird, id: i64) Bird { var b = self; b.id = id; return b; }
impl Animal for Bird {}

// generic code over the trait: static dispatch, one instance per type
fn census[T: Animal](n: i64) i64 {
    var legs = 0;
    for i in 0..n {
        let a = T.make(i);
        legs += a.legs();
    }
    return legs;
}

fn first_of[T: Animal](xs: []T) *u8 { return xs[0].name(); }

// a trait of the program implemented for built-in types
trait Size { fn size_of(self: *Self) i64; fn zero() Self; }
impl Size for i64 { fn size_of(self: *i64) i64 { return 8; } fn zero() i64 { return 0; } }
impl Size for bool { fn size_of(self: *bool) i64 { return 1; } fn zero() bool { return false; } }
impl Size for f32 { fn size_of(self: *f32) i64 { return 4; } fn zero() f32 { return 0.0; } }

fn total_size[T: Size](xs: []T) i64 {
    var n = 0;
    for x in xs { n += x.size_of(); }
    return n;
}

fn main() {
    let d = Dog { id: 1 };
    var b = Bird.make(7);
    d.describe();
    b.describe();
    println(Dog.name(&d), " ", Bird.legs(&b), " ", d.renamed(5).id, " ", b.renamed(9).id, " ", b.wings);
    println(census[Dog](3), " ", census[Bird](3));
    var dogs = [Dog { id: 1 }, Dog { id: 2 }];
    println(first_of(&dogs));

    // trait methods are ordinary methods: values, symbols
    let f: fn(*Dog) i64 = Dog.legs;
    let g = Bird.name;
    println(f(&d), " ", g(&b));

    let x: i64 = 40;
    var flags = [true, false, true];
    var fs = [1.5 as f32, 2.5 as f32];
    println(x.size_of(), " ", total_size(&flags), " ", total_size(&fs), " ", i64.zero(), " ", bool.zero());
    let p = &x;
    println(p.size_of());   // through a pointer to a built-in type

    // a trait and its impls in another module
    let r = sh.Rect { w: 3.0, h: 4.0 };
    let c = sh.Circle { r: 1.0 };
    println(r.area(), " ", r.perimeter(), " ", c.area(), " ", sh.total_area(&r, &c));
}
