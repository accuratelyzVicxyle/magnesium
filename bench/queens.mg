// Recursion with memory and data-dependent branches: counting N-queens placements with
// column and diagonal occupancy arrays.
const SIZE = 12;

var cols: [SIZE]bool;
var diag_down: [2 * SIZE]bool;
var diag_up: [2 * SIZE]bool;
var placed: [SIZE]i64;
var first_sum: i64;

fn solve(row: i64) i64 {
    if row == SIZE {
        first_sum += placed[0] * 3 + placed[SIZE - 1];
        return 1;
    }
    var count = 0;
    for c in 0..SIZE {
        let d = row - c + SIZE;
        let u = row + c;
        if !cols[c] && !diag_down[d] && !diag_up[u] {
            cols[c] = true;
            diag_down[d] = true;
            diag_up[u] = true;
            placed[row] = c;
            count += solve(row + 1);
            cols[c] = false;
            diag_down[d] = false;
            diag_up[u] = false;
        }
    }
    return count;
}

fn main() {
    var total = 0;
    for round in 0..12 { total += solve(0); }
    println(total, " ", first_sum);
}
