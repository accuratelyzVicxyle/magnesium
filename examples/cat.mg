// cat: copy files (or stdin) to stdout.
//     magnesium run examples/cat.mg [FILE | -]...
// With no FILE, or for "-", reads standard input. Data goes straight from
// read(2) to write(2) through one 64 KiB buffer.
import "std/os";

const CHUNK = 65536;
var chunk: [CHUNK]u8;

// Copy everything from `fd` to stdout; 0 or a negative errno.
fn copy_fd(fd: i64) i64 {
    loop {
        let n = os_read(fd, &chunk[0], CHUNK);
        if n <= 0 { return n; }
        let w = os_write_all(STDOUT, &chunk[0], n);
        if w < 0 { return w; }
    }
    return 0;
}

fn complain(name: *u8, err: i64) {
    eprint("cat: ");
    eprint(name);
    eprint(": ");
    eprint(os_errno_text(err));
    eprint("\n");
}

fn main(argc: i64, argv: **u8) i64 {
    if argc < 2 {
        let r = copy_fd(STDIN);
        if r < 0 { complain("stdin", r); return 1; }
        return 0;
    }
    var status = 0;
    for i in 1..argc {
        let name = argv[i];
        if str_eq(name, "-") {
            let r = copy_fd(STDIN);
            if r < 0 { complain("stdin", r); status = 1; }
            continue;
        }
        let fd = os_open_read(name);
        if fd < 0 {
            complain(name, fd);
            status = 1;
            continue;
        }
        let r = copy_fd(fd);
        os_close(fd);
        if r < 0 { complain(name, r); status = 1; }
    }
    return status;
}
