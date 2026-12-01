// error: unexpected `+` in the format spec (the order is [[fill]align][+][#][0][width][.precision][type])
fn main() { printfln("{:5+}", 1); }
