// Modules: `import "..." as name;` and `priv`. Names of a file imported with a name are
// reached as `name.x`; they do not collide with this file's names.
import "modules/geom" as geom;
import "modules/util";

struct Point { a: f64 }                 // geom has a `Point` too
fn helper(x: i64) i64 { return -x; }    // geom and util each have a private `helper`
priv fn local_only() i64 { return 3; }

fn main() {
    var p = geom.Point.new(1, 2);
    let q = geom.Point { x: 3, y: 4 };
    println(p.sum(), " ", q.sum(), " ", geom.area(q), " ", geom.created, " ", geom.SCALE * 2);
    geom.created = 40;
    geom.created += 2;
    println(geom.created, " ", geom.Color.Blue, " ", geom.ORIGIN.x, " ", geom.twice(21), " ", geom.twice[f64](1.5));
    var b = geom.Box[i64] { v: 7 };
    println(b.get(), " ", helper(5), " ", util_value(5), " ", local_only());
    let mine = Point { a: 2.5 };
    println(mine.a);
    let f = geom.area;
    let c: geom.Color = geom.Color.Green;
    let n: geom.Coord = 12;
    println(f(q), " ", c, " ", n);
    p.clear();
    println(p.x, " ", p.y);
    let w: *i64 = &geom.created;
    *w = 1;
    println(geom.created, " ", sizeof(geom.Point));
}
