// error: this value is already matched by an earlier arm
fn main() { let x = 1; match x { 1 => { } 2, 1 => { } } }
