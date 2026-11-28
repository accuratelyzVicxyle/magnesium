// ls: list directories.
//     magnesium run examples/ls.mg [-l] [-a] [DIR | FILE]...
// Names are sorted; directories get a trailing '/'. -a includes names that
// start with '.', -l adds type, permissions, size and modification time (UTC).
// Directory entries come from getdents64 on Linux and getdirentries64 on macOS
// (see os_dir_open in std/os).
import "std/os";
import "std/path";
import "std/time";
import "std/sort";

struct Entry { name: *u8, kind: i64 }

var long_format = false;
var show_hidden = false;

fn name_less(a: *void, b: *void) bool {
    let x = (a as *Entry).name;
    let y = (b as *Entry).name;
    var i = 0;
    while x[i] == y[i] && x[i] != 0 { i += 1; }
    return x[i] < y[i];
}

fn copy_str(s: *u8) *u8 {
    let n = strlen(s);
    let p: *u8 = alloc(n + 1);
    mem_copy(p, s, n + 1);
    return p;
}

fn pad_left(v: i64, width: i64) {
    var digits = 1;
    var x = v;
    while x >= 10 { x /= 10; digits += 1; }
    for i in digits..width { print_char(' '); }
    print_int(v);
}

// One line of output for `name`, whose full path is `full`.
fn show(full: *u8, name: *u8, kind: i64) {
    if !long_format {
        print(name);
        if kind == OS_DT_DIR { print_char('/'); }
        println("");
        return;
    }
    var st: OsStat;
    let r = os_lstat(full, &st);
    if r < 0 {
        println("?????????? ", name, "  (", os_errno_text(r), ")");
        return;
    }
    let fmt = st.mode & OS_S_IFMT;
    var t = '-';
    if fmt == OS_S_IFDIR { t = 'd'; } else if fmt == OS_S_IFLNK { t = 'l'; }
    else if fmt == OS_S_IFCHR { t = 'c'; } else if fmt == OS_S_IFBLK { t = 'b'; }
    else if fmt == OS_S_IFIFO { t = 'p'; } else if fmt == OS_S_IFSOCK { t = 's'; }
    print_char(t);
    let letters = "rwxrwxrwx";
    for i in 0..9 {
        if st.mode & (1 << (8 - i)) != 0 { print_char(letters[i]); } else { print_char('-'); }
    }
    print_char(' ');
    pad_left(st.size, 10);
    var when: [40]u8;
    time_format_iso(st.mtime_sec, &when[0]);
    print(" ", &when[0], " ", name);
    if fmt == OS_S_IFDIR { print_char('/'); }
    println("");
}

// List one directory. Returns 0 or a negative errno.
fn list_dir(path: *u8) i64 {
    var d: OsDir;
    let r = os_dir_open(&d, path);
    if r < 0 { return r; }
    defer os_dir_close(&d);
    var cap = 64;
    var n = 0;
    var entries: *Entry = alloc(cap * sizeof(Entry));
    var e: OsDirEntry;
    loop {
        let got = os_dir_next(&d, &e);
        if got < 0 { return got; }
        if got == 0 { break; }
        if e.name[0] == '.' && !show_hidden { continue; }
        if n == cap {
            cap *= 2;
            entries = realloc(entries, cap * sizeof(Entry));
        }
        entries[n] = Entry { name: copy_str(e.name), kind: e.kind };
        n += 1;
    }
    sort_by(entries, n, sizeof(Entry), name_less);
    var full: [4096]u8;
    for i in 0..n {
        var kind = entries[i].kind;
        path_join(path, entries[i].name, &full[0], 4096);
        if kind == OS_DT_UNKNOWN && os_is_dir(&full[0]) { kind = OS_DT_DIR; }
        show(&full[0], entries[i].name, kind);
        free(entries[i].name);
    }
    free(entries);
    return 0;
}

fn main(argc: i64, argv: **u8) i64 {
    var paths: [64]*u8;
    var count = 0;
    for i in 1..argc {
        let a = argv[i];
        if a[0] == '-' && a[1] != 0 {
            var j = 1;
            while a[j] != 0 {
                if a[j] == 'l' { long_format = true; }
                else if a[j] == 'a' { show_hidden = true; }
                else {
                    eprint("usage: ls [-l] [-a] [DIR | FILE]...\n");
                    return 2;
                }
                j += 1;
            }
        } else if count < 64 {
            paths[count] = a;
            count += 1;
        }
    }
    if count == 0 {
        paths[0] = ".";
        count = 1;
    }
    var status = 0;
    for i in 0..count {
        let p = paths[i];
        var st: OsStat;
        let r = os_stat(p, &st);
        if r < 0 {
            flush();
            eprint("ls: ");
            eprint(p);
            eprint(": ");
            eprint(os_errno_text(r));
            eprint("\n");
            status = 1;
            continue;
        }
        if !os_mode_is_dir(st.mode) {
            show(p, p, OS_DT_REG);
            continue;
        }
        if count > 1 { println(p, ":"); }
        let lr = list_dir(p);
        if lr < 0 {
            flush();
            eprint("ls: ");
            eprint(p);
            eprint(": ");
            eprint(os_errno_text(lr));
            eprint("\n");
            status = 1;
        }
        if count > 1 && i + 1 < count { println(""); }
    }
    return status;
}
