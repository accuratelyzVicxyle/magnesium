// error: `format` writes into a `[]u8`, a `*[N]u8`, a `*StrBuf` or a `*FmtOut`, not into a `*[4]i64`
fn main() { var a: [4]i64; format(&a, "{}", 1); }
