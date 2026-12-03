// error: the local function `walk` can call itself, but cannot use itself as a value in its own body
fn main() {
    fn walk(n: i64) i64 {
        let me = walk;
        return n;
    }
}
