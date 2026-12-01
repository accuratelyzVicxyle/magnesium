// No runtime at all: build with   magnesium build --no-std examples/tiny.mg
// The whole executable is a few hundred bytes of code that calls the kernel directly.
fn main() i64 {
    let msg = "hello, kernel\n";
    if OS_MACOS { syscall(0x2000004, 1, msg, 14); } else if ARCH_AARCH64 { syscall(64, 1, msg, 14); } else { syscall(1, 1, msg, 14); }
    return 0;
}
