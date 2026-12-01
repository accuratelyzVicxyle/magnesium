// std/os - processes, files, directories and errors, straight on top of system calls.
//
// Works on x86-64 macOS and x86-64 Linux. System call numbers, flag values and
// kernel structure layouts differ between the two; this module hides that.
// Every call returns the kernel's result: a value >= 0 on success, or a
// negative errno on failure (`os_errno_name(r)` names it).
//
// The OS_* constants below hold the value for the system being compiled for,
// so they can be passed to the kernel unchanged and combined with `|`.

// ---------------------------------------------------------------- constants

// open flags
const OS_O_RDONLY = 0;
const OS_O_WRONLY = 1;
const OS_O_RDWR = 2;
const OS_O_CREAT = 0x200 * (OS_MACOS as i64) + 0x40 * (OS_LINUX as i64);
const OS_O_TRUNC = 0x400 * (OS_MACOS as i64) + 0x200 * (OS_LINUX as i64);
const OS_O_APPEND = 0x8 * (OS_MACOS as i64) + 0x400 * (OS_LINUX as i64);
const OS_O_EXCL = 0x800 * (OS_MACOS as i64) + 0x80 * (OS_LINUX as i64);
const OS_O_NONBLOCK = 0x4 * (OS_MACOS as i64) + 0x800 * (OS_LINUX as i64);
// (O_DIRECTORY is 0x4000 on Linux aarch64)
const OS_O_DIRECTORY = 0x100000 * (OS_MACOS as i64) + (0x10000 - 0xc000 * (ARCH_AARCH64 as i64)) * (OS_LINUX as i64);
const OS_O_CLOEXEC = 0x1000000 * (OS_MACOS as i64) + 0x80000 * (OS_LINUX as i64);

// lseek whence
const OS_SEEK_SET = 0;
const OS_SEEK_CUR = 1;
const OS_SEEK_END = 2;

// file type bits of a mode (the same on both systems)
const OS_S_IFMT = 0xf000;
const OS_S_IFIFO = 0x1000;
const OS_S_IFCHR = 0x2000;
const OS_S_IFDIR = 0x4000;
const OS_S_IFBLK = 0x6000;
const OS_S_IFREG = 0x8000;
const OS_S_IFLNK = 0xa000;
const OS_S_IFSOCK = 0xc000;

// directory entry kinds (OsDirEntry.kind; the same on both systems)
const OS_DT_UNKNOWN = 0;
const OS_DT_FIFO = 1;
const OS_DT_CHR = 2;
const OS_DT_DIR = 4;
const OS_DT_BLK = 6;
const OS_DT_REG = 8;
const OS_DT_LNK = 10;
const OS_DT_SOCK = 12;

// exit codes and signals
const OS_EXIT_SUCCESS = 0;
const OS_EXIT_FAILURE = 1;
const OS_SIGINT = 2;
const OS_SIGKILL = 9;
const OS_SIGPIPE = 13;
const OS_SIGTERM = 15;

// errno values (positive; the kernel returns them negated)
const OS_EPERM = 1;
const OS_ENOENT = 2;
const OS_ESRCH = 3;
const OS_EINTR = 4;
const OS_EIO = 5;
const OS_E2BIG = 7;
const OS_ENOEXEC = 8;
const OS_EBADF = 9;
const OS_ECHILD = 10;
const OS_ENOMEM = 12;
const OS_EACCES = 13;
const OS_EFAULT = 14;
const OS_EBUSY = 16;
const OS_EEXIST = 17;
const OS_EXDEV = 18;
const OS_ENOTDIR = 20;
const OS_EISDIR = 21;
const OS_EINVAL = 22;
const OS_EMFILE = 24;
const OS_ENOSPC = 28;
const OS_ESPIPE = 29;
const OS_EROFS = 30;
const OS_EPIPE = 32;
const OS_EAGAIN = 35 * (OS_MACOS as i64) + 11 * (OS_LINUX as i64);
const OS_EINPROGRESS = 36 * (OS_MACOS as i64) + 115 * (OS_LINUX as i64);
const OS_ENOTSOCK = 38 * (OS_MACOS as i64) + 88 * (OS_LINUX as i64);
const OS_EADDRINUSE = 48 * (OS_MACOS as i64) + 98 * (OS_LINUX as i64);
const OS_EADDRNOTAVAIL = 49 * (OS_MACOS as i64) + 99 * (OS_LINUX as i64);
const OS_ENETUNREACH = 51 * (OS_MACOS as i64) + 101 * (OS_LINUX as i64);
const OS_ECONNABORTED = 53 * (OS_MACOS as i64) + 103 * (OS_LINUX as i64);
const OS_ECONNRESET = 54 * (OS_MACOS as i64) + 104 * (OS_LINUX as i64);
const OS_ENOTCONN = 57 * (OS_MACOS as i64) + 107 * (OS_LINUX as i64);
const OS_ETIMEDOUT = 60 * (OS_MACOS as i64) + 110 * (OS_LINUX as i64);
const OS_ECONNREFUSED = 61 * (OS_MACOS as i64) + 111 * (OS_LINUX as i64);
const OS_ELOOP = 62 * (OS_MACOS as i64) + 40 * (OS_LINUX as i64);
const OS_ENAMETOOLONG = 63 * (OS_MACOS as i64) + 36 * (OS_LINUX as i64);
const OS_EHOSTUNREACH = 65 * (OS_MACOS as i64) + 113 * (OS_LINUX as i64);
const OS_ENOTEMPTY = 66 * (OS_MACOS as i64) + 39 * (OS_LINUX as i64);
const OS_ENOSYS = 78 * (OS_MACOS as i64) + 38 * (OS_LINUX as i64);

// Longest path os_getcwd can return.
const OS_PATH_MAX = 1024 * (OS_MACOS as i64) + 4096 * (OS_LINUX as i64);

// ---------------------------------------------------------------- errors

// Name of an errno value ("ENOENT"), given either the positive errno or a
// negative kernel result. Returns "OK" for 0 or a positive result that is not
// an error code, and "E?" for codes this table does not know.
fn os_errno_name(code: i64) *u8 {
    var e = code;
    if e < 0 { e = -e; }
    if e == 0 { return "OK"; }
    match e {
        1 => { return "EPERM"; }
        2 => { return "ENOENT"; }
        3 => { return "ESRCH"; }
        4 => { return "EINTR"; }
        5 => { return "EIO"; }
        7 => { return "E2BIG"; }
        8 => { return "ENOEXEC"; }
        9 => { return "EBADF"; }
        10 => { return "ECHILD"; }
        12 => { return "ENOMEM"; }
        13 => { return "EACCES"; }
        14 => { return "EFAULT"; }
        16 => { return "EBUSY"; }
        17 => { return "EEXIST"; }
        18 => { return "EXDEV"; }
        20 => { return "ENOTDIR"; }
        21 => { return "EISDIR"; }
        22 => { return "EINVAL"; }
        24 => { return "EMFILE"; }
        28 => { return "ENOSPC"; }
        29 => { return "ESPIPE"; }
        30 => { return "EROFS"; }
        32 => { return "EPIPE"; }
        else => { }
    }
    if e == OS_EAGAIN { return "EAGAIN"; }
    if e == OS_EINPROGRESS { return "EINPROGRESS"; }
    if e == OS_ENOTSOCK { return "ENOTSOCK"; }
    if e == OS_EADDRINUSE { return "EADDRINUSE"; }
    if e == OS_EADDRNOTAVAIL { return "EADDRNOTAVAIL"; }
    if e == OS_ENETUNREACH { return "ENETUNREACH"; }
    if e == OS_ECONNABORTED { return "ECONNABORTED"; }
    if e == OS_ECONNRESET { return "ECONNRESET"; }
    if e == OS_ENOTCONN { return "ENOTCONN"; }
    if e == OS_ETIMEDOUT { return "ETIMEDOUT"; }
    if e == OS_ECONNREFUSED { return "ECONNREFUSED"; }
    if e == OS_ELOOP { return "ELOOP"; }
    if e == OS_ENAMETOOLONG { return "ENAMETOOLONG"; }
    if e == OS_EHOSTUNREACH { return "EHOSTUNREACH"; }
    if e == OS_ENOTEMPTY { return "ENOTEMPTY"; }
    if e == OS_ENOSYS { return "ENOSYS"; }
    return "E?";
}

// A short English description of an errno value (positive or negated).
fn os_errno_text(code: i64) *u8 {
    var e = code;
    if e < 0 { e = -e; }
    if e == 0 { return "success"; }
    if e == OS_EPERM { return "operation not permitted"; }
    if e == OS_ENOENT { return "no such file or directory"; }
    if e == OS_EINTR { return "interrupted system call"; }
    if e == OS_EIO { return "input/output error"; }
    if e == OS_EBADF { return "bad file descriptor"; }
    if e == OS_ENOMEM { return "out of memory"; }
    if e == OS_EACCES { return "permission denied"; }
    if e == OS_EEXIST { return "file exists"; }
    if e == OS_ENOTDIR { return "not a directory"; }
    if e == OS_EISDIR { return "is a directory"; }
    if e == OS_EINVAL { return "invalid argument"; }
    if e == OS_ENOSPC { return "no space left on device"; }
    if e == OS_EPIPE { return "broken pipe"; }
    if e == OS_EAGAIN { return "resource temporarily unavailable"; }
    if e == OS_EADDRINUSE { return "address already in use"; }
    if e == OS_ECONNRESET { return "connection reset by peer"; }
    if e == OS_ETIMEDOUT { return "timed out"; }
    if e == OS_ECONNREFUSED { return "connection refused"; }
    if e == OS_ENOTEMPTY { return "directory not empty"; }
    if e == OS_ENAMETOOLONG { return "file name too long"; }
    return os_errno_name(e);
}

// ---------------------------------------------------------------- arguments and environment

var os_argc_saved: i64;
var os_argv_saved: **u8;
var os_envp_saved: **u8;

// Remember the program's arguments and find the environment, which the
// kernel places right after argv's terminating null. Call it first thing in
// `main(argc, argv)`; os_getenv, os_arg and os_environ need it.
fn os_init(argc: i64, argv: **u8) {
    os_argc_saved = argc;
    os_argv_saved = argv;
    os_envp_saved = argv + argc + 1;
}

fn os_argc() i64 { return os_argc_saved; }

// Argument `i` (0 is the program name), or null when out of range.
fn os_arg(i: i64) *u8 {
    if i < 0 || i >= os_argc_saved { return null; }
    return os_argv_saved[i];
}

// The null-terminated "NAME=value" array, or null before os_init.
fn os_environ() **u8 { return os_envp_saved; }

// Value of environment variable `name`, or null when it is not set.
// The result points into the environment block; do not free it.
fn os_getenv(name: *u8) *u8 {
    if os_envp_saved == null { return null; }
    var i = 0;
    while os_envp_saved[i] != null {
        let entry = os_envp_saved[i];
        var j = 0;
        while name[j] != 0 && entry[j] == name[j] { j += 1; }
        if name[j] == 0 && entry[j] == '=' { return entry + j + 1; }
        i += 1;
    }
    return null;
}

// ---------------------------------------------------------------- process

fn os_getpid() i64 {
    if OS_MACOS { return syscall(0x2000014); }
    if ARCH_AARCH64 { return syscall(172); }
    return syscall(39);
}

fn os_getppid() i64 {
    if OS_MACOS { return syscall(0x2000027); }
    if ARCH_AARCH64 { return syscall(173); }
    return syscall(110);
}

// Send signal `sig` to process `pid`.
fn os_kill(pid: i64, sig: i64) i64 {
    if OS_MACOS { return syscall(0x2000025, pid, sig); }
    if ARCH_AARCH64 { return syscall(129, pid, sig); }
    return syscall(62, pid, sig);
}

// Ignore signal `sig` from now on (for example OS_SIGPIPE, so that writing to
// a closed pipe or socket fails with -OS_EPIPE instead of ending the program),
// or with `ignore` false restore its default action. 0 or a negative errno.
fn os_ignore_signal(sig: i64, ignore: bool) i64 {
    var handler = 0; // SIG_DFL
    if ignore { handler = 1; } // SIG_IGN
    var act: [4]i64; // handler, then the rest zeroed: no flags, empty mask
    act[0] = handler;
    // macOS: struct __sigaction { handler, trampoline, u32 mask, i32 flags }
    if OS_MACOS { return syscall(0x200002e, sig, &act, 0); }
    // Linux: struct kernel_sigaction { handler, u64 flags, restorer, u64 mask }
    if ARCH_AARCH64 { return syscall(134, sig, &act, 0, 8); }
    return syscall(13, sig, &act, 0, 8);
}

// Create a child process. Returns 0 in the child, the child's pid in the
// parent, or a negative errno. Pending output is flushed first so that it is
// not printed twice.
fn os_fork() i64 {
    flush();
    if OS_MACOS {
        // The raw macOS fork returns the other process's pid in rax in both
        // processes (the child flag is in rdx, which `syscall` cannot see),
        // so the child recognises itself by its pid changing.
        let before = syscall(0x2000014);
        let r = syscall(0x2000002);
        if r < 0 { return r; }
        if syscall(0x2000014) != before { return 0; }
        return r;
    }
    if ARCH_AARCH64 { return syscall(220, 17, 0, 0, 0, 0); } // clone(SIGCHLD)
    return syscall(57);
}

// Replace the current program. `argv` and `envp` are null-terminated arrays.
// Only returns on failure (a negative errno).
fn os_execve(path: *u8, argv: **u8, envp: **u8) i64 {
    if OS_MACOS { return syscall(0x200003b, path, argv, envp); }
    if ARCH_AARCH64 { return syscall(221, path, argv, envp); }
    return syscall(59, path, argv, envp);
}

// Wait for child `pid` (-1: any child) and store its raw status in `status`
// (which may be null). Returns the pid that finished, or a negative errno.
fn os_waitpid(pid: i64, status: *i32) i64 {
    var st: i32 = 0;
    var r: i64;
    loop {
        if OS_MACOS { r = syscall(0x2000007, pid, &st, 0, 0); }
        else if ARCH_AARCH64 { r = syscall(260, pid, &st, 0, 0); }
        else { r = syscall(61, pid, &st, 0, 0); }
        if r != -OS_EINTR { break; }
    }
    if status != null { *status = st; }
    return r;
}

// Decode a raw wait status: true if the child called exit.
fn os_exited(status: i32) bool { return status & 0x7f == 0; }
// The child's exit code (when os_exited).
fn os_exit_code(status: i32) i64 { return ((status >> 8) & 0xff) as i64; }
// The signal that killed the child (when not os_exited), else 0.
fn os_term_signal(status: i32) i64 {
    if status & 0x7f == 0 || status & 0x7f == 0x7f { return 0; }
    return (status & 0x7f) as i64;
}

// Run program `path` with arguments `argv` (argv[0] included, null-terminated)
// and the current environment, and wait for it. Returns its exit code, 128 +
// signal if it was killed, or a negative errno if it could not be started.
// A child that cannot exec exits with code 127.
fn os_run(path: *u8, argv: **u8) i64 {
    let pid = os_fork();
    if pid < 0 { return pid; }
    if pid == 0 {
        var env = os_envp_saved;
        var empty: [1]*u8;
        if env == null { env = &empty[0]; }
        os_execve(path, argv, env);
        sys_exit(127);
        loop { }
    }
    var st: i32 = 0;
    let r = os_waitpid(pid, &st);
    if r < 0 { return r; }
    if os_exited(st) { return os_exit_code(st); }
    return 128 + os_term_signal(st);
}

// ---------------------------------------------------------------- files

// Open `path`; `flags` is OS_O_RDONLY / OS_O_WRONLY / OS_O_RDWR combined with
// other OS_O_* flags, `mode` the permission bits for a new file (e.g. 0o644).
// Returns a file descriptor or a negative errno.
fn os_open(path: *u8, flags: i64, mode: i64) i64 {
    var r: i64;
    loop {
        if OS_MACOS { r = syscall(0x2000005, path, flags, mode); }
        else if ARCH_AARCH64 { r = syscall(56, -100, path, flags, mode); } // openat(AT_FDCWD, ...)
        else { r = syscall(2, path, flags, mode); }
        if r != -OS_EINTR { return r; }
    }
    return r;
}

// Open an existing file for reading.
fn os_open_read(path: *u8) i64 { return os_open(path, OS_O_RDONLY | OS_O_CLOEXEC, 0); }

// Create a file (or empty an existing one) for writing, mode 0644.
fn os_create(path: *u8) i64 {
    return os_open(path, OS_O_WRONLY | OS_O_CREAT | OS_O_TRUNC | OS_O_CLOEXEC, 0o644);
}

// Open a file for appending, creating it if needed (mode 0644).
fn os_open_append(path: *u8) i64 {
    return os_open(path, OS_O_WRONLY | OS_O_CREAT | OS_O_APPEND | OS_O_CLOEXEC, 0o644);
}

fn os_close(fd: i64) i64 { return sys_close(fd); }

// One read; returns the byte count (0 at end of file) or a negative errno.
// Retries when interrupted by a signal.
fn os_read(fd: i64, buf: *u8, n: i64) i64 {
    loop {
        let r = sys_read(fd, buf, n);
        if r != -OS_EINTR { return r; }
    }
    return 0;
}

// One write; returns the byte count or a negative errno.
fn os_write(fd: i64, buf: *u8, n: i64) i64 {
    loop {
        let r = sys_write(fd, buf, n);
        if r != -OS_EINTR { return r; }
    }
    return 0;
}

// Read until `n` bytes arrived or end of file. Returns the count or a negative errno.
fn os_read_full(fd: i64, buf: *u8, n: i64) i64 {
    var done = 0;
    while done < n {
        let r = os_read(fd, buf + done, n - done);
        if r < 0 { return r; }
        if r == 0 { break; }
        done += r;
    }
    return done;
}

// Write all `n` bytes. Returns n or a negative errno.
fn os_write_all(fd: i64, buf: *u8, n: i64) i64 {
    var done = 0;
    while done < n {
        let r = os_write(fd, buf + done, n - done);
        if r < 0 { return r; }
        if r == 0 { return -OS_EIO; }
        done += r;
    }
    return n;
}

// Write a NUL-terminated string. Call flush() first if print output must come before it.
fn os_write_str(fd: i64, s: *u8) i64 { return os_write_all(fd, s, strlen(s)); }

// Move the file offset; returns the new offset or a negative errno.
fn os_seek(fd: i64, offset: i64, whence: i64) i64 {
    if OS_MACOS { return syscall(0x20000c7, fd, offset, whence); }
    if ARCH_AARCH64 { return syscall(62, fd, offset, whence); }
    return syscall(8, fd, offset, whence);
}

fn os_fsync(fd: i64) i64 {
    if OS_MACOS { return syscall(0x200005f, fd); }
    if ARCH_AARCH64 { return syscall(82, fd); }
    return syscall(74, fd);
}

fn os_ftruncate(fd: i64, size: i64) i64 {
    if OS_MACOS { return syscall(0x20000c9, fd, size); }
    if ARCH_AARCH64 { return syscall(46, fd, size); }
    return syscall(77, fd, size);
}

fn os_dup(fd: i64) i64 {
    if OS_MACOS { return syscall(0x2000029, fd); }
    if ARCH_AARCH64 { return syscall(23, fd); }
    return syscall(32, fd);
}

// Make `newfd` refer to the same file as `oldfd`.
fn os_dup2(oldfd: i64, newfd: i64) i64 {
    if OS_MACOS { return syscall(0x200005a, oldfd, newfd); }
    if ARCH_AARCH64 { // dup3, which unlike dup2 refuses oldfd == newfd
        if oldfd == newfd {
            let r = syscall(25, oldfd, 1, 0); // fcntl(F_GETFD): is oldfd open?
            if r < 0 { return r; }
            return newfd;
        }
        return syscall(24, oldfd, newfd, 0);
    }
    return syscall(33, oldfd, newfd);
}

// Create a one-way channel: fds[0] is the read end, fds[1] the write end.
// On Linux this is a pipe. On macOS the raw pipe call returns the second
// descriptor in a register `syscall` cannot read, so a Unix socket pair is
// used instead: it reads, writes and reaches end of file like a pipe.
fn os_pipe(fds: *i32) i64 {
    if OS_MACOS { return syscall(0x2000087, 1, 1, 0, fds); }
    if ARCH_AARCH64 { return syscall(59, fds, 0); } // pipe2
    return syscall(22, fds);
}

// ---------------------------------------------------------------- file status

struct OsStat {
    dev: i64,
    ino: u64,
    mode: i64,       // type bits (OS_S_IF*) and permission bits
    nlink: i64,
    uid: i64,
    gid: i64,
    size: i64,       // bytes
    blocks: i64,     // 512-byte blocks allocated
    atime_sec: i64, atime_nsec: i64,
    mtime_sec: i64, mtime_nsec: i64,
    ctime_sec: i64, ctime_nsec: i64,
}

// Decode the kernel's struct stat (144 bytes on macOS and x86-64 Linux, 128 on
// aarch64 Linux (the generic layout); different layouts).
fn os_stat_decode(raw: *u8, st: *OsStat) {
    if OS_LINUX && ARCH_AARCH64 {
        st.dev = *(raw as *i64);
        st.ino = *((raw + 8) as *u64);
        st.mode = *((raw + 16) as *u32) as i64;
        st.nlink = *((raw + 20) as *u32) as i64;
        st.uid = *((raw + 24) as *u32) as i64;
        st.gid = *((raw + 28) as *u32) as i64;
        st.size = *((raw + 48) as *i64);
        st.blocks = *((raw + 64) as *i64);
        st.atime_sec = *((raw + 72) as *i64);
        st.atime_nsec = *((raw + 80) as *i64);
        st.mtime_sec = *((raw + 88) as *i64);
        st.mtime_nsec = *((raw + 96) as *i64);
        st.ctime_sec = *((raw + 104) as *i64);
        st.ctime_nsec = *((raw + 112) as *i64);
        return;
    }
    if OS_MACOS {
        st.dev = *(raw as *i32) as i64;
        st.mode = *((raw + 4) as *u16) as i64;
        st.nlink = *((raw + 6) as *u16) as i64;
        st.ino = *((raw + 8) as *u64);
        st.uid = *((raw + 16) as *u32) as i64;
        st.gid = *((raw + 20) as *u32) as i64;
        st.atime_sec = *((raw + 32) as *i64);
        st.atime_nsec = *((raw + 40) as *i64);
        st.mtime_sec = *((raw + 48) as *i64);
        st.mtime_nsec = *((raw + 56) as *i64);
        st.ctime_sec = *((raw + 64) as *i64);
        st.ctime_nsec = *((raw + 72) as *i64);
        st.size = *((raw + 96) as *i64);
        st.blocks = *((raw + 104) as *i64);
    } else {
        st.dev = *(raw as *i64);
        st.ino = *((raw + 8) as *u64);
        st.nlink = *((raw + 16) as *i64);
        st.mode = *((raw + 24) as *u32) as i64;
        st.uid = *((raw + 28) as *u32) as i64;
        st.gid = *((raw + 32) as *u32) as i64;
        st.size = *((raw + 48) as *i64);
        st.blocks = *((raw + 64) as *i64);
        st.atime_sec = *((raw + 72) as *i64);
        st.atime_nsec = *((raw + 80) as *i64);
        st.mtime_sec = *((raw + 88) as *i64);
        st.mtime_nsec = *((raw + 96) as *i64);
        st.ctime_sec = *((raw + 104) as *i64);
        st.ctime_nsec = *((raw + 112) as *i64);
    }
}

// Status of the file at `path` (following symbolic links). 0 or a negative errno.
fn os_stat(path: *u8, st: *OsStat) i64 {
    var raw: [144]u8;
    var r: i64;
    if OS_MACOS { r = syscall(0x2000152, path, &raw); }
    else if ARCH_AARCH64 { r = syscall(79, -100, path, &raw, 0); } // newfstatat
    else { r = syscall(4, path, &raw); }
    if r == 0 { os_stat_decode(&raw[0], st); }
    return r;
}

// Like os_stat, but a symbolic link describes itself.
fn os_lstat(path: *u8, st: *OsStat) i64 {
    var raw: [144]u8;
    var r: i64;
    if OS_MACOS { r = syscall(0x2000154, path, &raw); }
    else if ARCH_AARCH64 { r = syscall(79, -100, path, &raw, 0x100); } // newfstatat(AT_SYMLINK_NOFOLLOW)
    else { r = syscall(6, path, &raw); }
    if r == 0 { os_stat_decode(&raw[0], st); }
    return r;
}

// Status of an open file descriptor.
fn os_fstat(fd: i64, st: *OsStat) i64 {
    var raw: [144]u8;
    var r: i64;
    if OS_MACOS { r = syscall(0x2000153, fd, &raw); }
    else if ARCH_AARCH64 { r = syscall(80, fd, &raw); }
    else { r = syscall(5, fd, &raw); }
    if r == 0 { os_stat_decode(&raw[0], st); }
    return r;
}

fn os_mode_is_dir(mode: i64) bool { return mode & OS_S_IFMT == OS_S_IFDIR; }
fn os_mode_is_file(mode: i64) bool { return mode & OS_S_IFMT == OS_S_IFREG; }
fn os_mode_is_link(mode: i64) bool { return mode & OS_S_IFMT == OS_S_IFLNK; }

// Does anything exist at `path`?
fn os_exists(path: *u8) bool {
    var st: OsStat;
    return os_stat(path, &st) == 0;
}

fn os_is_dir(path: *u8) bool {
    var st: OsStat;
    return os_stat(path, &st) == 0 && os_mode_is_dir(st.mode);
}

fn os_is_file(path: *u8) bool {
    var st: OsStat;
    return os_stat(path, &st) == 0 && os_mode_is_file(st.mode);
}

// Size in bytes of the file at `path`, or a negative errno.
fn os_file_size(path: *u8) i64 {
    var st: OsStat;
    let r = os_stat(path, &st);
    if r < 0 { return r; }
    return st.size;
}

// ---------------------------------------------------------------- the file system

fn os_unlink(path: *u8) i64 {
    if OS_MACOS { return syscall(0x200000a, path); }
    if ARCH_AARCH64 { return syscall(35, -100, path, 0); } // unlinkat
    return syscall(87, path);
}

fn os_mkdir(path: *u8, mode: i64) i64 {
    if OS_MACOS { return syscall(0x2000088, path, mode); }
    if ARCH_AARCH64 { return syscall(34, -100, path, mode); } // mkdirat
    return syscall(83, path, mode);
}

fn os_rmdir(path: *u8) i64 {
    if OS_MACOS { return syscall(0x2000089, path); }
    if ARCH_AARCH64 { return syscall(35, -100, path, 0x200); } // unlinkat(AT_REMOVEDIR)
    return syscall(84, path);
}

// Rename (or move, within one file system) `from` to `to`, replacing `to`.
fn os_rename(from: *u8, to: *u8) i64 {
    if OS_MACOS { return syscall(0x2000080, from, to); }
    if ARCH_AARCH64 { return syscall(38, -100, from, -100, to); } // renameat
    return syscall(82, from, to);
}

fn os_chmod(path: *u8, mode: i64) i64 {
    if OS_MACOS { return syscall(0x200000f, path, mode); }
    if ARCH_AARCH64 { return syscall(53, -100, path, mode); } // fchmodat
    return syscall(90, path, mode);
}

fn os_chdir(path: *u8) i64 {
    if OS_MACOS { return syscall(0x200000c, path); }
    if ARCH_AARCH64 { return syscall(49, path); }
    return syscall(80, path);
}

// Store the current directory in `buf` (NUL-terminated). Returns its length
// or a negative errno (-OS_ENAMETOOLONG if `cap` is too small).
// macOS has no getcwd system call: the directory is opened and asked for its
// path with fcntl(F_GETPATH), which is what the C library does too.
fn os_getcwd(buf: *u8, cap: i64) i64 {
    if OS_MACOS {
        var tmp: [1024]u8;
        let fd = os_open(".", OS_O_RDONLY | OS_O_DIRECTORY | OS_O_CLOEXEC, 0);
        if fd < 0 { return fd; }
        let r = syscall(0x200005c, fd, 50, &tmp);
        sys_close(fd);
        if r < 0 { return r; }
        let n = strlen(&tmp[0]);
        if n + 1 > cap { return -OS_ENAMETOOLONG; }
        mem_copy(buf, &tmp[0], n + 1);
        return n;
    }
    if ARCH_AARCH64 {
        let r = syscall(17, buf, cap);
        if r == -34 { return -OS_ENAMETOOLONG; } // ERANGE
        if r < 0 { return r; }
        return strlen(buf);
    }
    let r = syscall(79, buf, cap);
    if r == -34 { return -OS_ENAMETOOLONG; } // ERANGE
    if r < 0 { return r; }
    return strlen(buf);
}

// ---------------------------------------------------------------- directories

struct OsDir {
    fd: i64,
    buf: *u8,
    len: i64,     // bytes of entries in buf
    pos: i64,     // next entry
    base: i64,    // macOS getdirentries64 position
}

struct OsDirEntry {
    name: *u8,    // NUL-terminated; valid until the next os_dir_next
    kind: i64,    // OS_DT_*; OS_DT_UNKNOWN if the file system does not say
    ino: u64,
}

const OS_DIR_BUF = 8192;

// Open directory `path` for listing. 0 or a negative errno.
fn os_dir_open(d: *OsDir, path: *u8) i64 {
    let fd = os_open(path, OS_O_RDONLY | OS_O_DIRECTORY | OS_O_CLOEXEC, 0);
    if fd < 0 { return fd; }
    d.fd = fd;
    d.buf = alloc(OS_DIR_BUF);
    d.len = 0;
    d.pos = 0;
    d.base = 0;
    return 0;
}

// Fetch the next entry ("." and ".." included). Returns 1 with `e` filled in,
// 0 at the end, or a negative errno.
// Linux: getdents64. macOS: getdirentries64 (64-bit inode struct dirent).
fn os_dir_next(d: *OsDir, e: *OsDirEntry) i64 {
    if d.pos >= d.len {
        var n: i64;
        if OS_MACOS { n = syscall(0x2000158, d.fd, d.buf, OS_DIR_BUF, &d.base); }
        else if ARCH_AARCH64 { n = syscall(61, d.fd, d.buf, OS_DIR_BUF); }
        else { n = syscall(217, d.fd, d.buf, OS_DIR_BUF); }
        if n <= 0 { return n; }
        d.len = n;
        d.pos = 0;
    }
    let p = d.buf + d.pos;
    e.ino = *(p as *u64);
    let reclen = *((p + 16) as *u16) as i64;
    if OS_MACOS {
        e.kind = p[20] as i64;
        e.name = p + 21;
    } else {
        e.kind = p[18] as i64;
        e.name = p + 19;
    }
    d.pos += reclen;
    return 1;
}

fn os_dir_close(d: *OsDir) {
    if d.fd >= 0 { sys_close(d.fd); }
    free(d.buf);
    d.fd = -1;
    d.buf = null;
}

// ---------------------------------------------------------------- sleeping

// Sleep for `sec` seconds plus `nsec` nanoseconds. 0, or a negative errno.
// Linux: nanosleep (resumed after signals). macOS has no nanosleep system
// call; select() with a timeout is used, so the resolution is a microsecond.
fn os_sleep(sec: i64, nsec: i64) i64 {
    if OS_MACOS {
        var tv: [2]i64;
        tv[0] = sec + nsec / 1000000000;
        tv[1] = (nsec % 1000000000 + 999) / 1000;
        if tv[1] >= 1000000 { tv[0] += 1; tv[1] -= 1000000; }
        return syscall(0x200005d, 0, 0, 0, 0, &tv);
    }
    var req: [2]i64;
    var rem: [2]i64;
    req[0] = sec + nsec / 1000000000;
    req[1] = nsec % 1000000000;
    loop {
        var r: i64;
        if ARCH_AARCH64 { r = syscall(101, &req, &rem); } else { r = syscall(35, &req, &rem); }
        if r != -OS_EINTR { return r; }
        req = rem;
    }
    return 0;
}

fn os_sleep_ms(ms: i64) i64 { return os_sleep(ms / 1000, (ms % 1000) * 1000000); }
