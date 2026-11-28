# std/os

```rust
import "std/os";
```

Processes, files, directories, sleeping and error codes, built directly on system calls for x86-64 macOS and x86-64 Linux. System call numbers, flag values and kernel structure layouts differ between the two systems; this module hides the differences.

**Return values.** Unless stated otherwise, a function returns the kernel's result: a value `>= 0` on success, or a **negative errno** on failure (`-OS_ENOENT`, ...). `os_errno_name(r)` and `os_errno_text(r)` turn one into text.

```rust
let fd = os_open_read("notes.txt");
if fd < 0 {
    println("cannot open: ", os_errno_text(fd));   // "no such file or directory"
    return 1;
}
defer os_close(fd);
```

## Constants

Every `OS_*` constant holds the value for the system being compiled for (they are computed at compile time from `OS_MACOS` / `OS_LINUX`), so they can be passed straight to the kernel and combined with `|`.

| Group | Constants |
| --- | --- |
| open flags | `OS_O_RDONLY` `OS_O_WRONLY` `OS_O_RDWR` `OS_O_CREAT` `OS_O_TRUNC` `OS_O_APPEND` `OS_O_EXCL` `OS_O_NONBLOCK` `OS_O_DIRECTORY` `OS_O_CLOEXEC` |
| seek | `OS_SEEK_SET` `OS_SEEK_CUR` `OS_SEEK_END` |
| file type bits of `mode` | `OS_S_IFMT` `OS_S_IFREG` `OS_S_IFDIR` `OS_S_IFLNK` `OS_S_IFIFO` `OS_S_IFCHR` `OS_S_IFBLK` `OS_S_IFSOCK` |
| directory entry kinds | `OS_DT_UNKNOWN` `OS_DT_REG` `OS_DT_DIR` `OS_DT_LNK` `OS_DT_FIFO` `OS_DT_CHR` `OS_DT_BLK` `OS_DT_SOCK` |
| exit codes, signals | `OS_EXIT_SUCCESS` `OS_EXIT_FAILURE`; `OS_SIGINT` `OS_SIGKILL` `OS_SIGPIPE` `OS_SIGTERM` |
| errno (positive) | `OS_EPERM` `OS_ENOENT` `OS_ESRCH` `OS_EINTR` `OS_EIO` `OS_E2BIG` `OS_ENOEXEC` `OS_EBADF` `OS_ECHILD` `OS_ENOMEM` `OS_EACCES` `OS_EFAULT` `OS_EBUSY` `OS_EEXIST` `OS_EXDEV` `OS_ENOTDIR` `OS_EISDIR` `OS_EINVAL` `OS_EMFILE` `OS_ENOSPC` `OS_ESPIPE` `OS_EROFS` `OS_EPIPE` `OS_EAGAIN` `OS_EINPROGRESS` `OS_ENOTSOCK` `OS_EADDRINUSE` `OS_EADDRNOTAVAIL` `OS_ENETUNREACH` `OS_ECONNABORTED` `OS_ECONNRESET` `OS_ENOTCONN` `OS_ETIMEDOUT` `OS_ECONNREFUSED` `OS_ELOOP` `OS_ENAMETOOLONG` `OS_EHOSTUNREACH` `OS_ENOTEMPTY` `OS_ENOSYS` |
| limits | `OS_PATH_MAX` (1024 on macOS, 4096 on Linux) |

Compare results against the negated constant: `if r == -OS_EEXIST { ... }`.

## Errors

| Function | Meaning |
| --- | --- |
| `os_errno_name(code: i64) *u8` | `"ENOENT"`, `"ECONNREFUSED"`, ... for a positive errno or a negative result; `"OK"` for 0; `"E?"` for codes it does not know |
| `os_errno_text(code: i64) *u8` | a short description (`"permission denied"`); falls back to the name |

```rust
println(os_errno_name(os_mkdir("/tmp", 0o755)));   // EEXIST
```

## Arguments and environment

The kernel puts the environment right after `argv`'s terminating null; `main` only receives `argc` and `argv`, so call `os_init` first.

| Function | Meaning |
| --- | --- |
| `os_init(argc: i64, argv: **u8)` | remember the arguments and locate the environment |
| `os_argc() i64` | the argument count (0 before `os_init`) |
| `os_arg(i: i64) *u8` | argument `i`, or null when out of range |
| `os_environ() **u8` | the null-terminated `"NAME=value"` array (null before `os_init`) |
| `os_getenv(name: *u8) *u8` | the value of `name`, or null if it is not set; points into the environment block |

```rust
import "std/os";

fn main(argc: i64, argv: **u8) i64 {
    os_init(argc, argv);
    let home = os_getenv("HOME");
    if home != null { println("home is ", home); }
    return 0;
}
```

## Processes

| Function | Meaning |
| --- | --- |
| `os_getpid() i64`, `os_getppid() i64` | this process's id, its parent's id |
| `os_kill(pid: i64, sig: i64) i64` | send a signal (`sig` 0 only checks that the process exists) |
| `os_ignore_signal(sig: i64, ignore: bool) i64` | ignore `sig` (true) or restore its default action (false). Ignoring `OS_SIGPIPE` makes writes to a closed pipe fail with `-OS_EPIPE` instead of ending the program |
| `os_fork() i64` | 0 in the child, the child's pid in the parent; flushes `print` output first |
| `os_execve(path: *u8, argv: **u8, envp: **u8) i64` | replace the program; returns only on failure |
| `os_waitpid(pid: i64, status: *i32) i64` | wait for a child (`-1`: any); stores the raw status if `status` is not null; retries on `EINTR` |
| `os_exited(status: i32) bool` | the child called exit |
| `os_exit_code(status: i32) i64` | its exit code |
| `os_term_signal(status: i32) i64` | the signal that killed it (0 if it exited) |
| `os_run(path: *u8, argv: **u8) i64` | fork, exec with the current environment, wait: the exit code, `128 + signal` if killed, 127 if the program could not be executed, or a negative errno if no process could be created |

To end the program use `exit(code)` from std/core.

```rust
var args: [4]*u8 = ["sh", "-c", "exit 3", null];
println(os_run("/bin/sh", &args[0]));   // 3
```

## Files

| Function | Meaning |
| --- | --- |
| `os_open(path: *u8, flags: i64, mode: i64) i64` | open; returns a descriptor. `mode` is used with `OS_O_CREAT` (e.g. `0o644`) |
| `os_open_read(path: *u8) i64` | open an existing file read-only |
| `os_create(path: *u8) i64` | create or empty a file for writing, mode 0644 |
| `os_open_append(path: *u8) i64` | open for appending, creating it if needed |
| `os_close(fd: i64) i64` | close |
| `os_read(fd, buf: *u8, n) i64` | one read: the count, 0 at end of file |
| `os_write(fd, buf: *u8, n) i64` | one write: the count |
| `os_read_full(fd, buf, n) i64` | read until `n` bytes or end of file |
| `os_write_all(fd, buf, n) i64` | write all `n` bytes; returns `n` |
| `os_write_str(fd, s: *u8) i64` | write a string completely |
| `os_seek(fd, offset, whence) i64` | move the offset; returns the new offset |
| `os_fsync(fd) i64` | flush the file to the device |
| `os_ftruncate(fd, size) i64` | set the file's size |
| `os_dup(fd) i64`, `os_dup2(oldfd, newfd) i64` | duplicate descriptors |
| `os_pipe(fds: *i32) i64` | `fds[0]` reads what is written to `fds[1]` |

`os_open`, `os_read` and `os_write` retry automatically when a signal interrupts them. `print` output is buffered: call `flush()` before writing to `STDOUT` directly.

**macOS:** the raw `pipe` call returns its second descriptor in a register that `syscall` cannot read, so `os_pipe` creates a Unix-domain socket pair there. Reading, writing and end of file behave like a pipe; `os_fstat` reports a socket instead of a FIFO.

```rust
let fd = os_create("/tmp/out.txt");
os_write_str(fd, "hello\n");
os_close(fd);
```

## File status

```rust
struct OsStat {
    dev: i64, ino: u64,
    mode: i64,                 // OS_S_IF* type bits | permission bits
    nlink: i64, uid: i64, gid: i64,
    size: i64,                 // bytes
    blocks: i64,               // 512-byte blocks
    atime_sec: i64, atime_nsec: i64,
    mtime_sec: i64, mtime_nsec: i64,
    ctime_sec: i64, ctime_nsec: i64,
}
```

| Function | Meaning |
| --- | --- |
| `os_stat(path, st: *OsStat) i64` | status, following symbolic links (macOS `stat64`, Linux `stat`) |
| `os_lstat(path, st: *OsStat) i64` | the same, but a link describes itself |
| `os_fstat(fd, st: *OsStat) i64` | status of an open descriptor |
| `os_mode_is_dir(mode) bool`, `os_mode_is_file(mode) bool`, `os_mode_is_link(mode) bool` | test the type bits |
| `os_exists(path) bool`, `os_is_dir(path) bool`, `os_is_file(path) bool` | shortcuts |
| `os_file_size(path) i64` | size in bytes, or a negative errno |

```rust
var st: OsStat;
if os_stat("Makefile", &st) == 0 { println(st.size, " bytes, mode ", st.mode & 0o777); }
```

## The file system

| Function | Meaning |
| --- | --- |
| `os_unlink(path) i64` | remove a file |
| `os_mkdir(path, mode) i64` | create a directory |
| `os_rmdir(path) i64` | remove an empty directory |
| `os_rename(from, to) i64` | rename or move within one file system, replacing `to` |
| `os_chmod(path, mode) i64` | change permission bits |
| `os_chdir(path) i64` | change the working directory |
| `os_getcwd(buf: *u8, cap: i64) i64` | store the working directory; returns its length, `-OS_ENAMETOOLONG` if `cap` is too small |

**macOS** has no getcwd system call: `os_getcwd` opens `.` and asks for its path with `fcntl(F_GETPATH)`, as the C library does. Paths there can be up to 1024 bytes.

## Directories

```rust
struct OsDir { fd: i64, buf: *u8, len: i64, pos: i64, base: i64 }
struct OsDirEntry {
    name: *u8,   // valid until the next os_dir_next
    kind: i64,   // OS_DT_*; OS_DT_UNKNOWN when the file system does not say
    ino: u64,
}
```

| Function | Meaning |
| --- | --- |
| `os_dir_open(d: *OsDir, path) i64` | open a directory for listing (allocates an 8 KiB buffer) |
| `os_dir_next(d: *OsDir, e: *OsDirEntry) i64` | 1 with the next entry, 0 at the end, or a negative errno. `.` and `..` are included; order is the file system's |
| `os_dir_close(d: *OsDir)` | close and free the buffer |

Linux uses `getdents64`; macOS uses `getdirentries64` with its 64-bit-inode `struct dirent`.

```rust
var d: OsDir;
var e: OsDirEntry;
if os_dir_open(&d, ".") == 0 {
    while os_dir_next(&d, &e) == 1 { println(e.name); }
    os_dir_close(&d);
}
```

## Sleeping

| Function | Meaning |
| --- | --- |
| `os_sleep(sec: i64, nsec: i64) i64` | sleep; 0 or a negative errno |
| `os_sleep_ms(ms: i64) i64` | sleep for milliseconds |

Linux uses `nanosleep` and resumes after signals. macOS has no nanosleep system call: `select` with a timeout is used, so the resolution is one microsecond and a signal ends the sleep early with `-OS_EINTR`.
