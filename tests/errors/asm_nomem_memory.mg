// error: `nomem` contradicts `clobber(memory)`
fn main() {
    asm x86_64 (nomem, clobber(memory)) { "nop" }
}
