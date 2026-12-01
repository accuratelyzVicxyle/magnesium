// A file imported with `as` here, but plainly by another file (modules/opener.mg), is open:
// its names are shared by the whole program, and still reachable through the module name.
import "modules/shapes" as s;
import "modules/opener";

fn main() {
    var a = s.square_of(3);
    var b = square_of(4);        // unqualified: shapes.mg is open
    let c = s.Square { side: 5 };
    let d = Square { side: 6 };
    println(a.area(), " ", b.area(), " ", opener_area(7), " ", c.side + d.side);
}
