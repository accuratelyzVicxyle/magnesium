// error: but a closure holds at most 56 bytes of captured values
fn main() {
    let a: []u8 = "a";
    let b: []u8 = "b";
    let c: []u8 = "c";
    let n = 1;
    let m = 2;
    let f = || a.len + b.len + c.len + n + m;
}
