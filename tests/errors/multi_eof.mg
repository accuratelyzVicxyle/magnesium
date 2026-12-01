// error: unclosed `{`
// One unclosed block is one error, however many blocks end at the end of the file.
fn main() {
    if true {
        while false {
            let x = 1;
