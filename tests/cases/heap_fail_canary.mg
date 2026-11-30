// Writing one byte past the end of a block damages its canary, which free checks.
fn main() {
    let n = 100;
    let p: *u8 = alloc(n);
    for i in 0..=n { p[i] = 'x'; }      // off by one: writes p[100]
    println("wrote ", n + 1, " bytes into a ", n, "-byte block");
    free(p);
    println("not reached");
}
