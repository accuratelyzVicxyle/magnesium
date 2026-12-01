// error: `Square` is already defined
// shapes.mg is imported with a name here, but modules/opener.mg imports it plainly, which
// opens it: its `Square` is then shared and collides with this one.
import "../cases/modules/shapes" as s;
import "../cases/modules/opener";
struct Square { n: i64 }
fn main() { }
