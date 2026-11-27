// Print the readable text hidden in a binary, like the Unix `strings` tool:
//   magnesium run examples/strings.mg FILE [MIN_LENGTH]
import "std/fs";

fn printable(c: u8) bool {
    return (c >= ' ' && c < 127) || c == '\t';
}

fn main(argc: i64, argv: **u8) i64 {
    if argc < 2 {
        eprint("usage: strings FILE [MIN_LENGTH]\n");
        return 2;
    }
    var min = 4;
    if argc > 2 { min = parse_int(argv[2]); }
    var len = 0;
    let data = read_file(argv[1], &len);
    if data == null {
        eprint("strings: cannot read file\n");
        return 1;
    }
    defer free(data);

    var start = 0;
    for i in 0..len + 1 {
        if i < len && printable(data[i]) { continue; }
        if i - start >= min {
            print_bytes(data + start, i - start);
            print_char('\n');
        }
        start = i + 1;
    }
    return 0;
}
