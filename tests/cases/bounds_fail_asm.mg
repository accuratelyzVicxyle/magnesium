// An asm block changes the loop counter of `while i < 8`: the index check that the loop condition
// would otherwise make unnecessary must stay (the counter is not "only ever incremented"), and fails.
var buf: [8]i64;

fn main() i64 {
    var i: i64 = 0;
    while i < 8 {
        buf[i] = i;
        asm x86_64 (inout(reg) i) { "add {i}, 10" }
        asm aarch64 (inout(reg) i) { "add {i}, {i}, #10" }
        buf[i] = 0;
        i += 1;
    }
    println("not reached");
    return 0;
}
