// std/os: environment, processes, files, directories, errors.
import "std/os";

// "<prefix><pid><suffix>" into `out`
fn make_path(out: *u8, prefix: *u8, n: i64, suffix: *u8) *u8 {
    var len = strlen(prefix);
    mem_copy(out, prefix, len);
    var digits: [24]u8;
    var k = 0;
    var v = n;
    loop {
        digits[k] = (v % 10) as u8 + '0';
        k += 1;
        v /= 10;
        if v == 0 { break; }
    }
    while k > 0 {
        k -= 1;
        out[len] = digits[k];
        len += 1;
    }
    let sl = strlen(suffix);
    mem_copy(out + len, suffix, sl + 1);
    return out;
}

fn check(what: *u8, ok: bool) {
    println(what, ": ", ok);
}

fn ends_with(s: *u8, tail: *u8) bool {
    let a = strlen(s);
    let b = strlen(tail);
    return a >= b && mem_eq(s + a - b, tail, b);
}

fn main(argc: i64, argv: **u8) i64 {
    // ---- arguments and environment
    os_init(argc, argv);
    check("argc", os_argc() == 1 && os_arg(0) != null && os_arg(1) == null);
    check("unset variable", os_getenv("MAGNESIUM_SURELY_NOT_SET_42") == null);
    let env = os_environ();
    var consistent = true;
    var count = 0;
    while env[count] != null {
        let e = env[count];
        var name: [256]u8;
        var j = 0;
        while e[j] != '=' && e[j] != 0 && j < 255 { name[j] = e[j]; j += 1; }
        name[j] = 0;
        if e[j] == '=' {
            let v = os_getenv(&name[0]);
            if v == null { consistent = false; }
        }
        count += 1;
    }
    check("every variable found", consistent);

    // ---- process
    let pid = os_getpid();
    check("pid positive", pid > 0 && os_getppid() > 0 && os_getppid() != pid);
    check("signal 0 to self", os_kill(pid, 0) == 0);

    // ---- errors
    println(os_errno_name(-2), " ", os_errno_name(OS_EEXIST), " ", os_errno_name(-OS_ECONNREFUSED), " ",
            os_errno_name(-OS_ENOTEMPTY), " ", os_errno_name(0), " ", os_errno_name(-9999));
    println(os_errno_text(-OS_ENOENT), "; ", os_errno_text(OS_EACCES));

    // ---- directories and files
    var dir_buf: [256]u8;
    let dir = make_path(&dir_buf[0], "/tmp/mg-std-os-", pid, "");
    var file_buf: [256]u8;
    let file = make_path(&file_buf[0], "/tmp/mg-std-os-", pid, "/a.txt");
    var moved_buf: [256]u8;
    let moved = make_path(&moved_buf[0], "/tmp/mg-std-os-", pid, "/b.txt");
    var sub_buf: [256]u8;
    let sub = make_path(&sub_buf[0], "/tmp/mg-std-os-", pid, "/sub");

    check("mkdir", os_mkdir(dir, 0o755) == 0);
    println("mkdir again: ", os_errno_name(os_mkdir(dir, 0o755)));
    check("is dir", os_is_dir(dir) && !os_is_file(dir));

    let fd = os_create(file);
    check("create", fd >= 0);
    check("write", os_write_str(fd, "hello, world\n") == 13);
    check("seek end", os_seek(fd, 0, OS_SEEK_END) == 13);
    os_close(fd);
    check("is file", os_is_file(file) && os_exists(file) && !os_is_dir(file));
    println("size: ", os_file_size(file));

    let rd = os_open_read(file);
    var buf: [64]u8;
    check("seek set", os_seek(rd, 7, OS_SEEK_SET) == 7);
    let got = os_read(rd, &buf[0], 5);
    buf[got] = 0;
    println("read at 7: ", &buf[0]);
    check("seek cur", os_seek(rd, 0, OS_SEEK_CUR) == 12);
    var st: OsStat;
    check("fstat", os_fstat(rd, &st) == 0 && st.size == 13 && os_mode_is_file(st.mode));
    check("nlink 1", st.nlink == 1);
    check("mtime sane", st.mtime_sec > 1600000000 && st.mtime_nsec >= 0 && st.mtime_nsec < 1000000000);
    println("write to read-only fd: ", os_errno_name(os_write(rd, "x", 1)));
    os_close(rd);
    println("closed fd: ", os_errno_name(os_read(rd, &buf[0], 1)));

    let ap = os_open_append(file);
    os_write_str(ap, "more\n");
    os_close(ap);
    var len = 0;
    let rw = os_open(file, OS_O_RDWR, 0);
    len = os_read_full(rw, &buf[0], 63);
    buf[len] = 0;
    print("appended: ", &buf[0]);
    check("ftruncate", os_ftruncate(rw, 5) == 0 && os_fsync(rw) == 0);
    os_close(rw);
    println("after truncate: ", os_file_size(file));

    check("chmod", os_chmod(file, 0o600) == 0);
    os_stat(file, &st);
    println("permissions now: ", st.mode & 0o777);

    check("rename", os_rename(file, moved) == 0);
    println("old name: ", os_errno_name(os_stat(file, &st)), ", new size: ", os_file_size(moved));
    check("mkdir sub", os_mkdir(sub, 0o700) == 0);

    // list the directory (order differs between file systems: sort the names)
    var d: OsDir;
    check("dir open", os_dir_open(&d, dir) == 0);
    var names: [8][32]u8;
    var kinds: [8]i64;
    var n = 0;
    var ent: OsDirEntry;
    while os_dir_next(&d, &ent) == 1 {
        if n < 8 {
            let l = strlen(ent.name);
            mem_copy(&names[n][0], ent.name, l + 1);
            kinds[n] = ent.kind;
            n += 1;
        }
    }
    os_dir_close(&d);
    for i in 0..n {
        for j in 1..n - i {
            var a: *u8 = &names[j - 1][0];
            var b: *u8 = &names[j][0];
            var k = 0;
            while a[k] == b[k] && a[k] != 0 { k += 1; }
            if a[k] > b[k] {
                var t: [32]u8 = names[j - 1];
                names[j - 1] = names[j];
                names[j] = t;
                let tk = kinds[j - 1];
                kinds[j - 1] = kinds[j];
                kinds[j] = tk;
            }
        }
    }
    for i in 0..n {
        print(&names[i][0], "(");
        if kinds[i] == OS_DT_DIR { print("dir"); } else if kinds[i] == OS_DT_REG { print("file"); } else { print(kinds[i]); }
        print(") ");
    }
    println("");
    println("list a file: ", os_errno_name(os_dir_open(&d, moved)));

    // working directory
    var cwd0: [4096]u8;
    check("getcwd", os_getcwd(&cwd0[0], 4096) > 0);
    check("chdir", os_chdir(sub) == 0);
    var cwd: [4096]u8;
    let cl = os_getcwd(&cwd[0], 4096);
    check("cwd is sub", cl == strlen(&cwd[0]) && ends_with(&cwd[0], "/sub"));
    println("tiny buffer: ", os_errno_name(os_getcwd(&cwd[0], 3)));
    check("relative open", os_open_read("../b.txt") >= 0);
    check("chdir back", os_chdir(&cwd0[0]) == 0);

    println("rmdir non-empty: ", os_errno_name(os_rmdir(dir)));
    println("open missing: ", os_errno_name(os_open_read("/tmp/mg-std-os-no/such")));
    println("write a dir: ", os_errno_name(os_open(dir, OS_O_WRONLY, 0)));
    println("exclusive create: ", os_errno_name(os_open(moved, OS_O_WRONLY | OS_O_CREAT | OS_O_EXCL, 0o644)));
    check("cleanup", os_unlink(moved) == 0 && os_rmdir(sub) == 0 && os_rmdir(dir) == 0);
    check("gone", !os_exists(dir));

    // ---- pipes and descriptors
    var fds: [2]i32;
    check("pipe", os_pipe(&fds[0]) == 0);
    os_write_str(fds[1] as i64, "ping");
    os_close(fds[1] as i64);
    let pn = os_read_full(fds[0] as i64, &buf[0], 63);
    buf[pn] = 0;
    println("through the pipe: ", &buf[0], " (", pn, " bytes, then end of file)");
    os_close(fds[0] as i64);
    // writing into a pipe nobody reads: SIGPIPE would end the program, so ignore it
    check("ignore SIGPIPE", os_ignore_signal(OS_SIGPIPE, true) == 0);
    check("pipe again", os_pipe(&fds[0]) == 0);
    os_close(fds[0] as i64);
    println("write with no reader: ", os_errno_name(os_write(fds[1] as i64, "x", 1)));
    os_close(fds[1] as i64);
    check("restore SIGPIPE", os_ignore_signal(OS_SIGPIPE, false) == 0);
    let saved = os_dup(STDOUT);
    check("dup", saved > 2);
    flush();
    os_dup2(saved, 9);
    os_write_str(9, "written via fd 9\n");
    os_close(9);
    os_close(saved);

    // ---- child processes and exit codes
    let child = os_fork();
    if child == 0 {
        println("child: hello from pid ", os_getpid() != pid);
        exit(7);
    }
    var status: i32 = 0;
    check("waitpid", os_waitpid(child, &status) == child);
    println("child exited: ", os_exited(status), ", code ", os_exit_code(status));
    var sh_args: [4]*u8 = ["sh", "-c", "exit 3", null];
    println("sh exit 3 -> ", os_run("/bin/sh", &sh_args[0]));
    var kill_args: [4]*u8 = ["sh", "-c", "kill -9 $$", null];
    println("killed -> ", os_run("/bin/sh", &kill_args[0]));
    var bad_args: [2]*u8 = ["nope", null];
    println("missing program -> ", os_run("/nonexistent/program", &bad_args[0]));

    check("sleep", os_sleep_ms(5) == 0 && os_sleep(0, 1000) == 0);
    return OS_EXIT_SUCCESS;
}
