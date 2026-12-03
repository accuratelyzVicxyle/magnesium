// error: `match` on `(bool, bool)` does not handle every value: missing `(false, false)`
fn main() {
    let p = (true, false);
    match p {
        (true, _) => {}
        (_, true) => {}
    }
}
