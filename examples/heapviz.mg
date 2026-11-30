// heapviz: watch the heap's bins fill and drain.
//
// The program runs a few phases of allocation and freeing and, after each,
// draws every kind of bin of std/core's allocator (Ribbon) as a bar whose
// length grows with the bytes in it (one # per doubling, from 4 KiB). At the
// end, heap_dump() prints the full picture, including a map of every chunk,
// and heap_trim() hands everything it can back to the kernel.
// docs/heap.md explains what each bin is for.
//
//   magnesium run examples/heapviz.mg
//   MG_HEAP=strict magnesium run examples/heapviz.mg    (a much bigger quarantine)

fn bar(bytes: i64) {
    var n = 0;
    var b = bytes;
    while b >= 4096 {
        b >>= 1;
        n += 1;
    }
    for i in 0..n { print_char('#'); }
    for i in n..16 { print_char(' '); }
}

fn row(name: *u8, b: HeapBin) {
    print("  ", name);
    for i in strlen(name)..14 { print_char(' '); }
    bar(b.bytes);
    var c = b.count;
    var w = 1;
    while c >= 10 {
        c /= 10;
        w += 1;
    }
    for i in w..6 { print_char(' '); }
    print(b.count, "  ");
    if b.bytes >= 1048576 { println(b.bytes >> 20, " MiB"); }
    else if b.bytes >= 1024 { println(b.bytes >> 10, " KiB"); }
    else { println(b.bytes, " B"); }
}

fn show(title: *u8) {
    let s = heap_stats();
    println("== ", title);
    println("   ", s.live, " live blocks, ", s.in_use >> 10, " KiB in use, ", s.mapped >> 10, " KiB mapped, ",
        s.chunks, " chunks, ", s.huge, " huge");
    row("front cache", s.front);
    row("partial slabs", s.partial);
    row("full slabs", s.full);
    row("empty slabs", s.empty);
    row("tiny bitmap", s.tiny);
    row("unsorted", s.unsorted);
    row("run bins", s.runs);
    row("decommitted", s.decommitted);
    row("retained huge", s.retained);
    row("zeroed", s.zeroed);
    row("quarantine", s.quarantine);
    row("condemned", s.condemned);
    println("");
}

var small: [6000]*u8;
var medium: [200]*u8;
var huge: [6]*u8;

fn main() {
    var r: u64 = 12345;
    show("start: nothing allocated yet");

    for i in 0..6000 {
        r = r * 6364136223846793005 + 1442695040888963407;
        small[i] = alloc(8 + ((r >> 33) % 600) as i64);   // 16-byte tiny slots up to 608-byte slots
    }
    show("6000 small blocks in 38 classes: filled slabs go to the full list (each class also has a current slab)");

    var i = 0;
    while i < 6000 {
        free(small[i]);
        small[i] = null;
        i += 3;
    }
    show("a third of them freed: the quarantine holds the newest, the front caches the next");

    for k in 0..6000 { if small[k] != null { free(small[k]); } }
    show("all freed: drained slabs go to the empty-slab bin or back to the run bins; slots held by the front caches keep some partial");

    for k in 0..200 {
        medium[k] = alloc(20000 + k * 1500);              // page runs of 5 to 79 pages
    }
    for k in 0..200 { free(medium[k]); }
    show("200 page-run blocks allocated and freed: unsorted, then the run bins, then decommitted");

    for k in 0..6 { huge[k] = alloc_zeroed(2000000 + k * 500000); }
    for k in 0..6 { free(huge[k]); }
    huge[0] = alloc(2100000);
    show("6 huge blocks freed: the retained bin keeps 4, and one is reused at once");
    free(huge[0]);

    println("== heap_dump() at this point:");
    heap_dump();
    println("");

    heap_trim();
    show("heap_trim: everything that can go back to the kernel has");
}
