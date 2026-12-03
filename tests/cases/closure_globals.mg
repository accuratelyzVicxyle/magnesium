// Closures, plain functions and tuples in global initializers and constants.
fn double(x: i64) i64 { return x * 2; }
var g1: |i64| i64 = |x| x + 1;
var g2: fn(i64) i64 = |x| x * 10;
var g3: (i64, |i64| i64) = (5, double);
var g4: |i64| i64 = double;
var g5: [2]|i64| i64 = [double, |x| x - 1];
var g6: |i64| i64 = null;
const ORIGIN = (0, 0);
var g7: ((i64, bool), *u8) = ((1, true), "s");
fn main() {
    println(g1(1), " ", g2(2), " ", g3.1(g3.0), " ", g4(4), " ", g5[0](3), g5[1](3), " ", g6 == null, " ", ORIGIN.0,
            " ", g7.0.0, g7.1);
    g6 = |x| x + 100;
    println(g6(1));
}
