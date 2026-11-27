// A hex dump tool:   magnesium run examples/hexdump.mg FILE
// Reads stdin when no file is given. Output matches `xxd -g 1`-style layouts:
// offset, sixteen bytes in hex, then the printable characters.
import "std/fs";

const DIGITS = "0123456789abcdef";

fn hex(value: i64, digits: i64) {
    var shift = (digits - 1) * 4;
    while shift >= 0 {
        print_char(DIGITS[(value >> shift) & 15]);
        shift -= 4;
    }
}

fn main(argc: i64, argv: **u8) i64 {
    var len = 0;
    var data: *u8 = null;
    if argc > 1 { data = read_file(argv[1], &len); } else { data = read_fd(STDIN, &len); }
    if data == null {
        eprint("hexdump: cannot read input\n");
        return 1;
    }
    defer free(data);

    var off = 0;
    while off < len {
        hex(off, 8);
        print(": ");
        for i in 0..16 {
            if off + i < len { hex(data[off + i] as i64, 2); } else { print("  "); }
            print_char(' ');
            if i == 7 { print_char(' '); }
        }
        print(" |");
        for i in 0..16 {
            if off + i >= len { break; }
            let c = data[off + i];
            if c >= ' ' && c < 127 { print_char(c); } else { print_char('.'); }
        }
        println("|");
        off += 16;
    }
    return 0;
}
