// error: the `len` and `ptr` of a slice are read-only; assign a new slice instead
struct B { data: []u8 }
fn main() { var b: B; b.data.ptr = null; }
