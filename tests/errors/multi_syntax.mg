// error: expected `)`, found `b`
// Several syntax errors: each statement or declaration with an error is skipped,
// and parsing goes on with the next one. (The whole output is in multi_syntax.err.)
fn f(a: i64 b: i64) i64 {
    return a;
}

fn g() {
    let x = 1
    let y = 2;
    if x == { }
    let z = (1 + ;
    while true { break }
    h(1, 2;
    if y > 0 {
        let w = [1, 2;
    } else {
        y = ;
    }
}

struct S { x: i64 y: i64 }

const C = ;

fn main() {
    let ok = 1;
    println(ok);
}
