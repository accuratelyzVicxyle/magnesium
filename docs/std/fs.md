# std/fs

```rust
import "std/fs";
```

Reading and writing whole files, on top of the system calls in [std/core](core.md#system-calls). The module is three functions (`lib/std/fs.mg`).

| Function | |
| --- | --- |
| `read_file(path: *u8, len: *i64) *u8` | Reads the whole file at `path`. Returns a buffer from `alloc` holding the contents followed by a zero byte (so a text file can be used as a string), and stores the number of bytes, not counting that zero, in `*len`. Returns null if the file cannot be opened or read; `*len` is then unchanged. The caller frees the buffer. |
| `read_fd(fd: i64, len: *i64) *u8` | The same for an open file descriptor, read until end of file: `read_fd(STDIN, &n)` reads all of standard input. Does not close `fd`. |
| `write_file(path: *u8, data: *u8, len: i64) bool` | Creates the file, or empties it if it exists, and writes `len` bytes of `data` to it. New files get permissions `0644` (minus the process's umask). Returns false if the file cannot be opened or a write fails; a failed write can leave a partly written file. |

Details:

- The buffer starts at 4 KB and doubles in size whenever it fills up, so the buffer you get back can be up to about twice the size of the file.
- Errors are not distinguished: a missing file, a directory, or a permission problem all give null or false. Call `sys_open` yourself if you need the `-errno` value.
- `write_file` repeats the write until everything is written, so it also works for pipes and large files.
- There is no append mode, no streaming reader and no directory listing here; use `sys_open`/`sys_read`/`sys_write`, or see the other modules in the [index](../README.md#standard-library).

## Example

Write a file, read it back, and count its lines. The program takes the path of the file to create as its argument.

<!-- check: args="{tmp}/notes.txt" -->
```rust
import "std/fs";

fn main(argc: i64, argv: **u8) i64 {
    if argc != 2 {
        eprint("usage: notes PATH\n");
        return 2;
    }
    let text = "first\nsecond\nthird\n";
    if !write_file(argv[1], text, strlen(text)) {
        eprint("cannot write the file\n");
        return 1;
    }

    var len = 0;
    let data = read_file(argv[1], &len);
    if data == null {
        eprint("cannot read the file\n");
        return 1;
    }
    defer free(data);

    var lines = 0;
    for i in 0..len {
        if data[i] == '\n' { lines += 1; }
    }
    println(len, " bytes, ", lines, " lines, starts with: ", data[0] as i64);
    print(data);                 // the buffer is NUL-terminated, so it prints as a string

    var missing = -1;
    println("missing file: ", read_file("/no/such/file", &missing) == null, ", len still ", missing);
    return 0;
}
```

```text
19 bytes, 3 lines, starts with: 102
first
second
third
missing file: true, len still -1
```

Reading standard input, as `examples/hexdump.mg` does when it is given no file:

<!-- check: stdin="abc\ndef\n" -->
```rust
import "std/fs";

fn main() {
    var n = 0;
    let all = read_fd(STDIN, &n);
    defer free(all);
    println("read ", n, " bytes");
}
```

```text
read 8 bytes
```
