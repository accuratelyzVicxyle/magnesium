// error: generic function `geom.twice` needs type arguments here: `geom.twice[...]`
import "../cases/modules/geom" as geom;
fn main() { let f = geom.twice; }
