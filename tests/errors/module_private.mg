// error: `helper` is private to `tests/errors/../cases/modules/geom.mg`
import "../cases/modules/geom" as geom;
fn main() { println(geom.helper(1)); }
