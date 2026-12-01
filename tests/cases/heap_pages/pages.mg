// The body of the heap_pages_*.mg tests: the heap with kernel pages bigger
// than its own 4 KiB pages. heap_set_page makes it work with 16 KiB or 64 KiB
// pages; on a machine whose pages are smaller, that simulates them: new
// mappings are aligned to them, and every request the heap makes about memory
// it already has (munmap, mprotect, madvise, mmap over it) must be whole pages
// of that size. One that is not is refused, counted in heap_stats().misaligned
// and reported as a heap error, so it would show in the output. On top of
// that, the program checks what a kernel with such pages would do with the
// memory: the kernel pages handed back really go (mincore), the pages of a
// free run that share a kernel page with a block in use stay, the blocks keep
// their contents, alloc_zeroed clears exactly the pages that were not handed
// back, and huge blocks and their guards are whole kernel pages.

priv var hp_fd: i64;

// Can the kernel read the byte at p? write(2) to a scratch file returns -EFAULT
// (-14) for an address it cannot read, instead of crashing the program.
priv fn readable(p: *u8) bool { return sys_write(hp_fd, p, 1) == 1; }

priv fn open_probe() {
    let path = "/tmp/magnesium-heap-pages-probe";
    if OS_MACOS {
        hp_fd = syscall(0x2000005, path, 0x602, 0x180);     // O_RDWR | O_CREAT | O_TRUNC
        syscall(0x200000a, path);                           // unlink: the open file stays usable
    } else if ARCH_AARCH64 {
        hp_fd = syscall(56, -100, path, 0x242, 0x180);      // openat
        syscall(35, -100, path, 0);                         // unlinkat
    } else {
        hp_fd = syscall(2, path, 0x242, 0x180);
        syscall(87, path);
    }
}

// Is the kernel page at p (len bytes: one page of the kernel's) in memory?
priv fn resident(p: *u8, len: i64) bool {
    var vec: [8]u8;
    vec[0] = 0;
    var r: i64;
    if OS_MACOS { r = syscall(0x200004e, p, len, &vec[0]); }
    else if ARCH_AARCH64 { r = syscall(232, p, len, &vec[0]); }
    else { r = syscall(27, p, len, &vec[0]); }
    return r == 0 && vec[0] & 1 != 0;
}

priv fn all(p: *u8, n: i64, v: u8) bool {
    for i in 0..n {
        if p[i] != v { return false; }
    }
    return true;
}

priv fn fill_byte(i: i64) u8 { return ((i * 37 + 11) & 255) as u8; }

// ---------------------------------------------------------------- page runs and decommit

// 40 page-run blocks of 7 pages side by side from the start of the first
// chunk. Every fifth stays; the four after it are freed and merge into a free
// run of 28 pages (the last one runs on to the end of the chunk). 7 is odd, so
// the runs start and end at many places inside a 16 KiB or 64 KiB page (at
// every one inside a 16 KiB page), and one holds no whole 64 KiB page at all.
priv const HP_NB = 40;
priv const HP_SIZE = 25592;     // 7 pages with the canary
priv var hp_blocks: [HP_NB]*u8;

// Did heap_trim hand back 4 KiB page pg (counted from the start of the chunk)?
// Only the kernel pages (kp of ours each) that lie wholly inside a free run.
priv fn handed_back(pg: i64, kp: i64) bool {
    let i = pg / 7;
    if i % 5 == 0 { return false; }             // a block in use
    let s = (i - i % 5 + 1) * 7;                // its free run [s, e)
    var e = s + 28;
    if i >= 36 { e = 1024; }
    let a = (s + kp - 1) / kp * kp;
    let b = e / kp * kp;
    return pg >= a && pg < b;
}

// The blocks in use still hold what was written into them (block 5 is
// rewritten by the realloc test, and checked there).
priv fn kept_intact() bool {
    for i in 0..HP_NB {
        if i % 5 == 0 && i != 5 && !all(hp_blocks[i], HP_SIZE, fill_byte(i)) { return false; }
    }
    return true;
}

priv fn page_runs(page: i64) i64 {
    var bad = 0;
    let kp = page / 4096;
    for i in 0..HP_NB {
        hp_blocks[i] = alloc(HP_SIZE);
        mem_fill(hp_blocks[i], fill_byte(i), HP_SIZE);
    }
    let base = hp_blocks[0];
    var layout = (base as u64) & 4194303 == 0;
    for i in 1..HP_NB {
        if hp_blocks[i] != base + i * 7 * 4096 { layout = false; }
    }
    for i in 0..HP_NB {
        if i % 5 != 0 { free(hp_blocks[i]); }
    }
    heap_trim();                                // decommits every free page it can
    let s = heap_stats();
    var gone = 0;
    var kept = 0;
    for pg in 0..HP_NB * 7 {
        if handed_back(pg, kp) { gone += 1; } else if (pg / 7) % 5 != 0 { kept += 1; }
    }
    // in memory or not, one page of the kernel's at a time (the real kernel's,
    // which is smaller than `page` when that is simulated)
    let kk = s.kernel_page / 4096;
    var wrong = 0;
    var pg = 0;
    while pg + kk <= HP_NB * 7 {
        var back = true;
        for j in pg..pg + kk {
            if !handed_back(j, kp) { back = false; }
        }
        if back == resident(base + pg * 4096, s.kernel_page) { wrong += 1; }
        pg += kk;
    }
    println("page runs: ", HP_NB, " blocks of 7 pages side by side: ", layout,
            "; freed 32 of them, heap_trim handed back ", gone, " of their 224 pages and kept ", kept,
            " that share a kernel page with a block in use");
    // the free runs hold 968 pages, of which `kept` still have memory behind them
    let acct = s.decommitted.bytes == 968 * 4096 && s.clean == (968 - kept) * 4096 && s.runs.count == 0;
    let intact = kept_intact() && all(hp_blocks[5], HP_SIZE, fill_byte(5));
    println("           in memory exactly as expected (mincore): ", wrong == 0, "; blocks in use intact: ", intact,
            "; clean bytes counted right: ", acct);
    if !layout || wrong != 0 || !intact || !acct { bad += 1; }

    // alloc_zeroed takes one of the 28-page free runs: it must clear the pages
    // that were not handed back (they hold the old bytes) and may skip the others
    let z0 = heap_stats();
    let z: *u8 = alloc_zeroed(114680);
    let z1 = heap_stats();
    let zs = (z - base) / 4096;
    var zback = 0;
    for j in zs..zs + 28 {
        if handed_back(j, kp) { zback += 1; }
    }
    var expect = zback * 4096;
    if expect > 114680 { expect = 114680; }
    let reused = zs < 252 && (zs - 7) % 35 == 0 && z1.decommitted.hits - z0.decommitted.hits == 1;
    let zero = all(z, 114680, 0);
    let skipped = z1.zero_skipped - z0.zero_skipped == expect;
    println("alloc_zeroed of 28 pages: a decommitted run reused ", reused, ", all zero ", zero,
            ", clearing skipped for exactly its ", zback, " handed-back pages ", skipped);
    if !reused || !zero || !skipped { bad += 1; }
    free(z);
    heap_trim();

    // block 5 grows in place into the free run after it, then shrinks: the
    // free runs next to it change shape, and are handed back again
    let g = hp_blocks[5];
    let g2: *u8 = realloc(g, 81912);            // 20 pages
    var ok = g2 == g && all(g2, HP_SIZE, fill_byte(5));
    mem_fill(g2, 0x3c, 81912);
    let g3: *u8 = realloc(g2, 5000);            // 2 pages; 18 go back
    ok = ok && g3 == g && all(g3, 5000, 0x3c);
    let t0 = heap_stats();
    heap_trim();
    let t1 = heap_stats();
    ok = ok && all(g3, 5000, 0x3c) && kept_intact() && t1.decommits > t0.decommits;
    println("a page run grown in place and shrunk again: same address, contents kept, neighbours handed back: ", ok);
    if !ok { bad += 1; }
    for i in 0..HP_NB {
        if i % 5 == 0 { free(hp_blocks[i]); }
    }
    heap_trim();
    return bad;
}

// ---------------------------------------------------------------- huge blocks

priv fn huge_ok(p: *u8, n: i64, seed: i64) bool {
    var i = 0;
    while i < n {
        if p[i] != ((i / 4096 + seed) & 255) as u8 { return false; }
        i += 4093;
    }
    return true;
}

priv fn huge_fill(p: *u8, n: i64, seed: i64) {
    var i = 0;
    while i < n {
        p[i] = ((i / 4096 + seed) & 255) as u8;
        i += 4093;
    }
}

priv fn huge(page: i64, strict: bool) i64 {
    var bad = 0;
    let sizes = [1048569, 1048577, 1500000, 3000000, 10000000];
    var ps: [5]*u8;
    var guards = true;
    for k in 0..5 {
        let n = sizes[k];
        let p: *u8 = alloc(n);
        ps[k] = p;
        huge_fill(p, n, k);
        // the block ends at most 23 bytes before a guard page; its data pages
        // (whole kernel pages) start right after another
        let total = (n + 8 + 15) & ~15;
        let end = p + total;
        let data_len = (total + page - 1) & ~(page - 1);
        let start = end - data_len;
        if (start as u64) % (page as u64) != 0 || (end as u64) % (page as u64) != 0 { guards = false; }
        if !readable(p) || !readable(end - 1) || readable(end) || readable(end + page - 1) { guards = false; }
        if !readable(start) || readable(start - 1) || readable(start - page) { guards = false; }
    }
    let s = heap_stats();
    println("huge blocks: ", s.huge, " live, ", s.guarded, " guarded; their data and guards are whole kernel pages: ",
            guards);
    if !guards { bad += 1; }
    // shrinking keeps the block where it is; growing past its mapping moves it
    let p3: *u8 = realloc(ps[3], 2000000);
    let p2: *u8 = realloc(ps[2], 5000000);
    let kept = p3 == ps[3] && p2 != ps[2] && huge_ok(p3, 2000000, 3) && huge_ok(p2, 1500000, 2);
    ps[3] = p3;
    ps[2] = p2;
    // a freed huge block waits in the retained bin (strict mode: inaccessible)
    // and is reused without a new mapping
    free(ps[1]);
    let r0 = heap_stats();
    let hidden = !readable(ps[1]);
    let q: *u8 = alloc(1048570);                // a huge block of the same rounded size: ps[1]'s place
    let r1 = heap_stats();
    let reused = q == ps[1] && r1.retained.hits - r0.retained.hits == 1 && r1.mmaps == r0.mmaps &&
                 readable(q + 1048569);
    println("realloc in place and moving: ", kept, "; retained and reused without mmap: ", reused,
            ", inaccessible while retained: ", hidden, " (strict mode only: ", strict, ")");
    if !kept || !reused || hidden != strict { bad += 1; }
    free(q);
    for k in 0..5 {
        if k != 1 { free(ps[k]); }
    }
    heap_trim();
    return bad;
}

// Every guarded huge block costs three kernel mappings, so only the first
// 1024 at a time get guards; the others are a mapping of their own, cut to
// whole kernel pages.
priv var hp_many: [1030]*u8;

priv fn unguarded(page: i64) i64 {
    var bad = 0;
    for i in 0..1030 {
        let p: *u8 = alloc(1048577);
        hp_many[i] = p;
        p[0] = 1;
        p[1048576] = 2;
    }
    let s = heap_stats();
    var ends = true;
    for i in 0..1030 {
        let end = hp_many[i] + 1048592;
        if (end as u64) % (page as u64) != 0 || hp_many[i][0] != 1 || hp_many[i][1048576] != 2 { ends = false; }
    }
    println("1030 huge blocks: ", s.huge, " live, ", s.guarded, " of them guarded; all end at a kernel page: ", ends);
    if !ends { bad += 1; }
    for i in 0..1030 { free(hp_many[i]); }
    heap_trim();
    let t = heap_stats();
    println("after freeing them and heap_trim: guarded ", t.guarded, ", huge memory mapped ", t.mapped - t.metadata,
            " bytes, reserved address space ", t.reserved);
    return bad;
}

// ---------------------------------------------------------------- realloc across the tiers

priv fn pat(i: i64) u8 { return ((i * 7 + i / 251) & 255) as u8; }

priv fn tiers() i64 {
    var bad = 0;
    var p: *u8 = alloc(1);
    p[0] = pat(0);
    var n = 1;
    var steps = 0;
    while n < 3000000 {
        let m = n * 3 + 5;
        let q: *u8 = realloc(p, m);
        for i in 0..n {
            if q[i] != pat(i) { bad += 1; break; }
        }
        for i in n..m { q[i] = pat(i); }
        p = q;
        n = m;
        steps += 1;
    }
    while n > 1 {
        let m = n / 3;
        let q: *u8 = realloc(p, m);
        if q != p { bad += 1; }
        for i in 0..m {
            if q[i] != pat(i) { bad += 1; break; }
        }
        p = q;
        n = m;
    }
    free(p);
    println("realloc from 1 byte through slabs, page runs and huge blocks to 5580128 bytes and back: ", steps,
            " steps, contents kept and never moved when shrinking: ", bad == 0);
    return bad;
}

// ---------------------------------------------------------------- the tests

// heap_set_page refuses what no kernel has, or what the kernel's pages do not divide.
fn hp_refused() bool {
    return !heap_set_page(12288) && !heap_set_page(2048) && !heap_set_page(8388608) && !heap_set_page(0);
}

// `refused`: hp_refused() before anything else; `set`: heap_set_page(page) and
// heap_set_mode succeeded.
fn hp_run(page: i64, refused: bool, set: bool) i64 {
    open_probe();
    let s = heap_stats();                       // starts the heap
    println("heap_set_page refuses 12288, 2048, 8 MiB and 0: ", refused, "; took ", page, " and the mode: ", set,
            "; page ", s.page, ", mode ", s.mode, "; too late to change them now: ",
            !heap_set_page(4096) && !heap_set_mode(0));
    var bad = 0;
    if !refused || !set || s.page != page { bad += 1; }
    bad += page_runs(page);
    bad += huge(page, s.mode & HEAP_STRICT != 0);
    bad += unguarded(page);
    bad += tiers();
    let t = heap_stats();
    println("requests to the kernel that were not whole pages: ", t.misaligned, "; problems ", bad, ", heap_check ",
            heap_check());
    return bad;
}
