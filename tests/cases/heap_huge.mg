// Huge blocks (above 1 MiB): each is a mapping of its own, placed so that it
// ends right before an inaccessible guard page (and starts after one). The
// guards are probed with write(2) to a scratch file: the kernel reads the
// byte and returns -EFAULT (-14) when it cannot, instead of crashing the
// program. Then the bound on guarded mappings, and the release of everything
// at the end.

var probe_fd: i64;

// can the kernel read the byte at p?
fn readable(p: *u8) bool { return sys_write(probe_fd, p, 1) == 1; }

fn open_probe() {
    let path = "/tmp/magnesium-heap-huge-probe";
    if OS_MACOS {
        probe_fd = syscall(0x2000005, path, 0x602, 0x180);   // O_RDWR | O_CREAT | O_TRUNC
        syscall(0x200000a, path);                           // unlink: the open file stays usable
    } else {
        if ARCH_AARCH64 {
            probe_fd = syscall(56, -100, path, 0x242, 0x180); // openat
            syscall(35, -100, path, 0);                       // unlinkat
        } else {
            probe_fd = syscall(2, path, 0x242, 0x180);
            syscall(87, path);
        }
    }
}

// the bytes fill wrote, among the first n
fn pattern_ok(p: *u8, n: i64, seed: i64) bool {
    var i = 0;
    while i < n {
        if p[i] != ((i / 4096 + seed) & 255) as u8 { return false; }
        i += 4093;
    }
    return true;
}

fn fill(p: *u8, n: i64, seed: i64) {
    var i = 0;
    while i < n {
        p[i] = ((i / 4096 + seed) & 255) as u8;
        i += 4093;
    }
    p[n - 1] = (((n - 1) / 4096 + seed) & 255) as u8;
}

var many: [1030]*u8;

fn main() i64 {
    open_probe();
    var bad = 0;
    let sizes = [1048569, 1048577, 1500000, 3000000, 10000000, 33554432, 100000000];
    var ps: [7]*u8;
    for k in 0..7 {
        let n = sizes[k];
        let p: *u8 = alloc(n);
        ps[k] = p;
        if (p as u64) % 16 != 0 || heap_block_size(p) != n { bad += 1; }
        fill(p, n, k);
        // the block ends at most 23 bytes before the guard page; its data pages start after another
        let end = p + ((n + 8 + 15) & ~15);
        let pg = heap_stats().page;     // the kernel's page size (4096, or bigger with MG_HEAP_PAGE)
        let data_len = (((n + 8 + 15) & ~15) + pg - 1) & ~(pg - 1);
        let start = end - data_len;
        if !readable(p) || !readable(end - 1) || readable(end) || !readable(start) || readable(start - 1) { bad += 1; }
    }
    let s = heap_stats();
    println("7 huge blocks: ", s.huge, " live, ", s.guarded, " guarded, problems ", bad);
    for k in 0..7 {
        let n = sizes[k];
        if !pattern_ok(ps[k], n, k) || ps[k][n - 1] != (((n - 1) / 4096 + k) & 255) as u8 { bad += 1; }
    }

    // shrinking keeps the block where it is; growing past its mapping moves it, keeping the contents
    let p3: *u8 = realloc(ps[3], 2000000);
    let p4: *u8 = realloc(ps[4], 20000000);
    println("shrunk in place: ", p3 == ps[3], "; grown and moved: ", p4 != ps[4], "; contents kept: ",
        pattern_ok(p3, 2000000, 3) && pattern_ok(p4, 10000000, 4));
    ps[3] = p3;
    ps[4] = p4;
    for k in 0..7 { free(ps[k]); }

    // every guarded block costs three kernel mappings, so only the first 1024 get guards
    let g0 = heap_stats();
    for i in 0..1030 {
        many[i] = alloc(1048577);
        many[i][0] = 1;
    }
    let g1 = heap_stats();
    println("1030 more: ", g1.huge, " live, guarded ", g1.guarded, " (at most 1024)");
    for i in 0..1030 { free(many[i]); }
    let g2 = heap_stats();
    println("after freeing them: ", g2.huge, " live, ", g2.retained.count, " kept in the retained bin");
    heap_trim();
    let g3 = heap_stats();
    println("after heap_trim: guarded ", g3.guarded, ", huge memory mapped ", g3.mapped - g3.metadata, " bytes, reserved address space ", g3.reserved);
    println("problems: ", bad, ", heap_check ", heap_check());
    return bad;
}
