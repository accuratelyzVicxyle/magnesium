// error: a closure inside the local function `walk` cannot use it
fn main() {
    fn walk(n: i64) i64 {
        let again = |m: i64| walk(m);
        return again(n);
    }
}
