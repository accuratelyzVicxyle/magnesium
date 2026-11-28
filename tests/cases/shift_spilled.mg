// Regression test: a shift by a variable count whose value, count and result all live on
// the stack (found by tools/fuzz; the old code generator computed it in a wrong register).
// Expected output comes from the equivalent C program.
var g: i64 = 1;
fn main() i64 {
    let a: i64 = g + 1;
    let b: i64 = g + 2;
    var x: i64 = 0;
    var y: i64 = 0;
    for k in 0..3 {
        let a2: i64 = a;
        let t: i64 = a2 << (b & 63);
        var v0: i64 = g * 3 + k;
        var v1: i64 = g * 4 + k;
        var v2: i64 = g * 5 + k;
        var v3: i64 = g * 6 + k;
        var v4: i64 = g * 7 + k;
        var v5: i64 = g * 8 + k;
        var v6: i64 = g * 9 + k;
        var v7: i64 = g * 10 + k;
        var v8: i64 = g * 11 + k;
        var v9: i64 = g * 12 + k;
        var v10: i64 = g * 13 + k;
        var v11: i64 = g * 14 + k;
        var v12: i64 = g * 15 + k;
        var v13: i64 = g * 16 + k;
        var v14: i64 = g * 17 + k;
        var v15: i64 = g * 18 + k;
        var v16: i64 = g * 19 + k;
        var v17: i64 = g * 20 + k;
        var v18: i64 = g * 21 + k;
        var v19: i64 = g * 22 + k;
        y = y + v0 + v1 + v2 + v3 + v4 + v5 + v6 + v7 + v8 + v9 + v10 + v11 + v12 + v13 + v14 + v15 + v16 + v17 + v18 + v19;
        x = t + a2;
    }
    println(x, " ", y);
    return 0;
}
