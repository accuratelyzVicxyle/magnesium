// error: unknown or unsupported instruction `mvo`
// Several mistakes in asm text, each reported at its column; the rest of each block is skipped.
fn main() {
    var x: i64 = 1;
    asm x86_64 (inout(reg) x) {
        "add {x}, 1"
        "mvo {x}, 2"
        "this would be an error too"
    }
    asm aarch64 (inout(reg) x) { "add {x}, {x}, #-1" }
    asm x86_64 (inout(reg) x) { "add {x}, [{x}+{x}*3]" }
    asm aarch64 (inout(reg) x) { "ldr {x}, [{x}, #1, lsl #2]" }
    asm x86_64 (inout(reg) x, clobber(rbx, rbx)) { "nop" }
}
