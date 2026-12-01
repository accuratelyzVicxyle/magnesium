// error: the format string of `printfln` must be a string literal (it is checked when the program is compiled)
fn main() { let f = "{}"; printfln(f, 1); }
