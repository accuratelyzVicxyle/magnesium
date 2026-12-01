// error: type `geom.Point` is not generic: it takes no type arguments
import "../cases/modules/geom" as geom;
fn main() { var p: geom.Point[i64]; }
