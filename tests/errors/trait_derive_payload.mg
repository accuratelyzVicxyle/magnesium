// error: cannot derive `Ord` for `E`: the payload `B.flag` (`bool`) does not implement `Ord`
enum E { A(i64), B { n: i64, flag: bool } }
impl Ord for E {}
fn main() {}
