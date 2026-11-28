// A loop that runs one past the end of a fixed array.
var grid: [3][4]i32;

fn main() i64 {
    var n = 0;
    for r in 0..3 {
        for c in 0..=4 {
            grid[r][c] = (r * 4 + c) as i32;
            n += 1;
        }
    }
    println("not reached ", n);
    return 0;
}
