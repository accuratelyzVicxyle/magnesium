// error: cannot format a value of type `[]i64` (only `[]u8` formats as text; format the elements in a loop)
fn main() { var a: [3]i64; let s: []i64 = &a; printfln("{}", s); }
