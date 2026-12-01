// Integer division by zero at run time ends the program with SIGFPE (exit status 136)
// on every target (AArch64 checks explicitly: its sdiv returns 0).
var zero: i64 = 0;
var seven: i64 = 7;

fn main() i64 {
    // these do not trap
    println(seven / 2, " ", seven % 2, " ", -seven / 2, " ", -seven % 2);
    flush();
    println((seven as u64) / 3, " ", (-1 as u64) % 10);
    flush();
    let q = seven / zero;
    println("not reached ", q);
    flush();
    return 0;
}
