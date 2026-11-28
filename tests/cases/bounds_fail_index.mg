// An array index that is out of range stops the program with a message and status 1.
// Output printed before the failure is not lost.
var table: [10]i64;

fn lookup(i: i64) i64 { return table[i]; }

fn main() i64 {
    for i in 0..10 { table[i] = i * 3; }
    println("lookup(9) = ", lookup(9));
    print("lookup(12) = ");
    println(lookup(12));
    println("not reached");
    return 0;
}
