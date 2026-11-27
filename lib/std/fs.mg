// std/fs - reading and writing whole files.

// Read everything from an open file descriptor into a freshly allocated,
// NUL-terminated buffer and store the byte count in `len`. Null on a read
// error. The caller frees the buffer.
fn read_fd(fd: i64, len: *i64) *u8 {
    var cap = 4096;
    var n = 0;
    var buf: *u8 = alloc(cap + 1);
    loop {
        if n == cap {
            cap *= 2;
            buf = realloc(buf, cap + 1);
        }
        let got = sys_read(fd, buf + n, cap - n);
        if got < 0 {
            free(buf);
            return null;
        }
        if got == 0 { break; }
        n += got;
    }
    buf[n] = 0;
    *len = n;
    return buf;
}

// Read a whole file. Null if it cannot be opened or read.
fn read_file(path: *u8, len: *i64) *u8 {
    let fd = sys_open(path, 0, 0);
    if fd < 0 { return null; }
    defer sys_close(fd);
    return read_fd(fd, len);
}

// Create or replace a file with `len` bytes of `data`. False on failure.
fn write_file(path: *u8, data: *u8, len: i64) bool {
    var flags = 0x241; // write only | create | truncate
    if OS_MACOS { flags = 0x601; }
    let fd = sys_open(path, flags, 0o644);
    if fd < 0 { return false; }
    defer sys_close(fd);
    var done = 0;
    while done < len {
        let n = sys_write(fd, data + done, len - done);
        if n <= 0 { return false; }
        done += n;
    }
    return true;
}
