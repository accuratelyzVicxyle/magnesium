// error: unknown register or label `nowhere`
fn main() {
    asm x86_64 { "jmp nowhere" }
}
