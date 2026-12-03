// error: a tuple has no field `x`: its elements are `.0` to `.1`
fn main() {
    let t = (1, 2);
    println(t.x);
}
