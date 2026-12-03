// error: unknown register modifier `:q` (x86-64: `:r` `:e` `:x` `:l`)
fn main() {
    var x: i64 = 1;
    asm x86_64 (inout(reg) x) { "inc {x:q}" }
}
