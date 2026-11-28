// error: slice [2..9] is out of range for an array of length 4
var arr: [4]i32;
var part: []i32 = arr[2..9];
fn main() { }
