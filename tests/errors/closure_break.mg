// error: `break` outside of a loop
fn main() {
    loop {
        let f = || { break; };
        f();
    }
}
