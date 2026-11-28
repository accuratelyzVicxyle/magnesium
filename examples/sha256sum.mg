// Print the SHA-256 of each file, in the same format as `shasum -a 256`:
//   magnesium run examples/sha256sum.mg FILE...       (no FILE, or -, reads stdin)
// Files are read in 64 KiB pieces, so they can be any size.
import "std/hash";
import "std/encode";

const CHUNK = 65536;

// Hash everything readable from `fd` into `digest`. False on a read error.
fn sha256_fd(fd: i64, buf: *u8, digest: *u8) bool {
    var h = Sha256.new();
    loop {
        let n = sys_read(fd, buf, CHUNK);
        if n < 0 { return false; }
        if n == 0 { break; }
        h.update(buf, n);
    }
    h.final(digest);
    return true;
}

fn main(argc: i64, argv: **u8) i64 {
    let buf: *u8 = alloc(CHUNK);
    defer free(buf);
    var digest: [32]u8;
    var hex: [65]u8;
    let hexp: *u8 = &hex;
    var status = 0;
    var count = argc - 1;
    if count == 0 { count = 1; }
    for i in 0..count {
        var name: *u8 = "-";
        if argc > 1 { name = argv[i + 1]; }
        var fd = STDIN;
        if !str_eq(name, "-") {
            fd = sys_open(name, 0, 0);
            if fd < 0 {
                flush();
                eprint("sha256sum: ");
                eprint(name);
                eprint(": cannot open\n");
                status = 1;
                continue;
            }
        }
        let ok = sha256_fd(fd, buf, &digest);
        if fd != STDIN { sys_close(fd); }
        if !ok {
            eprint("sha256sum: ");
            eprint(name);
            eprint(": read error\n");
            status = 1;
            continue;
        }
        hex_encode(&digest, 32, hexp);
        println(hexp, "  ", name);
    }
    return status;
}
