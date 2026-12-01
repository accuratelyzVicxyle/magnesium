// Decommitted pages really go back to the kernel, on macOS and on Linux. The
// heap hands back free pages with madvise(MADV_DONTNEED) on Linux and by
// mapping fresh pages over them (mmap MAP_FIXED) on macOS, where madvise may
// keep the contents; either way the address range stays reserved. mincore(2)
// tells which pages of a range are resident; freed and decommitted pages must
// not be, and when the heap hands them out again they read as zero, so
// alloc_zeroed does not clear them.

// how many of the n 4 KiB pages at p are resident (mincore has one entry per
// page of the kernel's, which may be 16 or 64 KiB: the blocks below are whole ones)
fn resident(p: *u8, npages: i64) i64 {
    var vec: [64]u8;
    let k = heap_stats().kernel_page / 4096;
    var r: i64;
    if OS_MACOS { r = syscall(0x200004e, p, npages * 4096, &vec[0]); }
    else if ARCH_AARCH64 { r = syscall(232, p, npages * 4096, &vec[0]); }
    else { r = syscall(27, p, npages * 4096, &vec[0]); }
    if r != 0 { return -1; }
    var n = 0;
    for i in 0..npages / k { if vec[i] & 1 != 0 { n += k; } }
    return n;
}

var blocks: [120]*u8;

fn main() {
    heap_set_mode(HEAP_FAST);           // the numbers below are for fast mode, whatever MG_HEAP says
    for i in 0..120 {
        blocks[i] = alloc(65528);       // 16 pages each (with the canary)
        mem_fill(blocks[i], 0x5a, 65528);
    }
    var kept = 0;
    var before = 0;
    for i in 0..120 { before += resident(blocks[i], 16); }
    for i in 0..120 {
        if i % 10 != 0 { free(blocks[i]); }
    }
    let s0 = heap_stats();
    heap_trim();                        // decommits every free page (chunks with live blocks stay mapped)
    let s1 = heap_stats();
    var freed_res = 0;
    for i in 0..120 {
        if i % 10 == 0 { kept += resident(blocks[i], 16); } else { freed_res += resident(blocks[i], 16); }
    }
    println("resident pages: ", before, " of 1920 while in use; after freeing 108 blocks and heap_trim: ",
        freed_res, " of the freed, ", kept, " of 192 still in use");
    println("decommits ", s1.decommits > s0.decommits, ", decommitted bin ", s1.decommitted.count > 0,
        ", free pages without memory ", s1.clean >= 108 * 16 * 4096);
    // reuse: the pages come back zero, so alloc_zeroed skips the memset
    let p: *u8 = alloc_zeroed(65528);
    let s2 = heap_stats();
    var zero = true;
    for i in 0..65528 { if p[i] != 0 { zero = false; } }
    println("reused from the decommitted bin ", s2.decommitted.hits > s1.decommitted.hits, ", all zero ", zero,
        ", memset skipped ", s2.zero_skipped - s1.zero_skipped == 65528);
    println("heap_check: ", heap_check());
}
