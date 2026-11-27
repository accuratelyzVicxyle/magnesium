// Count lines, words and bytes on stdin:   magnesium run examples/wc.mg < file
fn is_space(c: i64) bool {
    return c == ' ' || c == '\n' || c == '\t' || c == '\r';
}

fn main() {
    var lines = 0;
    var words = 0;
    var bytes = 0;
    var in_word = false;
    loop {
        let c = read_byte();
        if c < 0 { break; }
        bytes += 1;
        if c == '\n' { lines += 1; }
        if is_space(c) {
            in_word = false;
        } else if !in_word {
            in_word = true;
            words += 1;
        }
    }
    println(lines, " lines, ", words, " words, ", bytes, " bytes");
}
