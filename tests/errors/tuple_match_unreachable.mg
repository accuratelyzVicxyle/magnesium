// error: this pattern is unreachable
fn main() {
    let p = (true, 1);
    match p {
        (_, _) => {}
        (true, 1) => {}
    }
}
