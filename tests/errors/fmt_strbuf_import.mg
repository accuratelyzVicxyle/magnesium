// error: `format` into a `StrBuf` needs `import "std/str";`
struct StrBuf { data: *u8 }
fn main() { var sb: StrBuf; format(&sb, "x"); }
