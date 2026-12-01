// error: unterminated string literal
// Lexer errors: all of them are reported; a file with lexer errors is not parsed.
fn main() {
    let s = "abc;
    let c = @;
    let d = 'xy';
    let n = 0x;
    let t = "\q";
}
