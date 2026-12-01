// error: method `Point.reset` is private to `tests/errors/../cases/modules/geom.mg`
import "../cases/modules/geom" as geom;
fn main() { var p = geom.ORIGIN; p.reset(); }
