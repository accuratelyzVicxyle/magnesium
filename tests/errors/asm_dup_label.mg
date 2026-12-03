// error: label `again` is defined twice in this asm block
fn main() {
    asm x86_64 { "again:" "nop" "again:" }
}
