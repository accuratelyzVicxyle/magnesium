# The heap: Ribbon

`alloc`, `alloc_zeroed`, `realloc` and `free` in [std/core](std/core.md) are implemented by **Ribbon**, an allocator written in Magnesium on top of `mmap`. This page describes its design: the tiers, the size classes, the twelve kinds of bin and what each one is for, where the metadata lives, the hardening and exactly what it does and does not catch, the modes, how it works with kernel pages bigger than its own 4 KiB pages, the introspection functions, how it compares with glibc's malloc, mimalloc and hardened_malloc, and what it costs. The code is the `heap` part of `lib/std/core.mg`; every function there has a comment saying what it does and why.

One thing first, plainly: **Ribbon hardens the allocator; it does not make Magnesium memory-safe.** Pointers stay raw: nothing tracks lifetimes, nothing stops a program from reading a block after freeing it, writing past the end of a stack array, or keeping a pointer into memory that has been reused. What Ribbon does is make its own data structures hard to corrupt, and detect the most common heap errors (double free, invalid free, overflows past a block, writes after free) deterministically or with high probability, with a clear message instead of silent corruption. The details are in [Hardening](#hardening).

**Contents:** [Overview](#overview) · [Size classes](#size-classes) · [The bins](#the-bins) · [The life of a block](#the-life-of-a-block) · [Metadata](#metadata) · [Hardening](#hardening) · [Modes](#modes) · [Page sizes](#page-sizes) · [Introspection](#introspection) · [Comparison](#comparison-with-other-allocators) · [Costs](#costs) · [Tuning and limits](#tuning-and-limits)

## Overview

A request for `n` bytes needs `n + 8`: every block is followed by at least 8 bytes of [canary](#canaries). The size decides the tier:

| Tier | Blocks (`n + 8`) | Where they live |
| --- | --- | --- |
| Slabs | up to 16 KiB | 176 size classes. A slab is a run of pages cut into equal slots; the slot size is known from the page, so nothing is stored in front of a block ("big bag of pages", BiBOP). |
| Page runs | 16 KiB to 1 MiB | Memory comes from the kernel in 4 MiB chunks, aligned to 4 MiB, divided into 4 KiB pages (the heap's own pages, whatever the kernel's are: see [Page sizes](#page-sizes)). A block is a run of pages of its own, rounded by 96 further size classes. |
| Huge | above 1 MiB | One mapping per block, with an inaccessible guard page on each side. |

In front of the tiers sit caches and bins (twelve kinds in all, [below](#the-bins)) that make reuse fast, keep memory compact, hand memory back to the kernel with hysteresis, and catch errors.

Ribbon is single-threaded, like Magnesium. Its state is created by the first allocation, in a mapping of its own; a program that never allocates contains none of the heap's code and none of its state.

## Size classes

There are 272 size classes. `rb_class_of` computes the class of a block of `need = n + 8` bytes in constant time, with a shift for small sizes and one table lookup (the power of two) for the rest:

| Classes | Block sizes | Step | Worst rounding | Served by |
| --- | --- | --- | --- | --- |
| 0 to 127 | 16, 32, 48, ... 2048 | 16 bytes | 15 bytes (under 6.3% from 256 bytes up) | slabs |
| 128 to 175 | 2176 ... 16384: 16 classes per power of two | 1/16 of the power of two | 5.9% (1/17) | slabs |
| 176 to 271 | 17408 ... 1048576: 16 classes per power of two | 1 KiB to 32 KiB | under 20% up to 64 KiB (the block is whole pages), 5.9% above | page runs |
| (huge) | above 1 MiB | one kernel page | under 4 KiB, 0.4% at most (with 16 KiB or 64 KiB kernel pages: under 16 or 64 KiB, 1.6% or 6.3% at most) | huge mappings |

Why these numbers:

- **16-byte steps** at the bottom, because every block must be 16-byte aligned (a guarantee of `alloc`). Steps of 8 bytes would break it.
- **16 classes per power of two** above 2 KiB: the classic geometric spacing (jemalloc uses 4 per power of two, mimalloc 8), here finer, so that no request wastes more than 1/17 of its block to rounding. The table `tests/cases/heap_classes.mg` prints shows the measured worst case for each range.
- **Not more classes than that**: every slab class in use costs at least one slab that may be partly empty, so more classes means less waste inside blocks but more waste in partly used slabs. With 16 per power of two, the 2 KiB to 16 KiB range has 48 classes instead of the 320 that 16-byte steps would need.
- **Slabs only up to 16 KiB.** A slab of large slots holds few of them, and a class with one live block keeps a whole slab: above 16 KiB, a block that is a page run of its own wastes less (under 4 KiB) than a partly used slab of four 20 KiB slots (up to 60 KiB).
- **Page runs up to 1 MiB**, so that four page-run blocks of the largest size still fit in one 4 MiB chunk; anything larger gets its own mapping.

Slab sizes: at least 4 pages and at least 8 slots (4 slots above 4 KiB); among that many pages and up to half as many again, the one that leaves the smallest fraction unused at its end. So the 1792-byte class has 4 pages of 9 slots (256 bytes left over) and the 14848-byte class 22 pages of 6 slots.

`heap_size_class(n)`, `heap_class_size(c)` and `heap_class_stats(c)` expose the table.

## The bins

glibc's malloc has five kinds of bin: the per-thread cache (tcache), fast bins, small bins, large bins and the unsorted bin. Ribbon has **twelve**, each with one job: to make the allocator faster, to make it use less memory, or to make it safer. Each one that exists for speed or memory can be switched off with a constant at the top of the heap code (`RB_USE_FRONT` and so on), and [Costs](#costs) shows what each one buys, measured.

| Bin | Holds | Data structure | Why it exists | Saves or catches | glibc counterpart |
| --- | --- | --- | --- | --- | --- |
| **front cache** | recently freed slots, per class (at most 16 and 32 KiB per class, 1 MiB in all), but only from slabs that are less than half free | a LIFO array per class, outside the slots | the fast path: reuse without touching any list or slab | time: most small allocations in a steady state come from here | tcache (7 per bin, 64 bins up to 1 KiB) |
| **partial slabs** | slabs with some free slots, per class | doubly linked list; the fullest of the first 16 is chosen | fill nearly full slabs first, so the emptier ones drain and can be released (for the same reason, freed slots of a slab that is more than half free go back to it, not to the front cache) | memory: 3.6 times less after a heap shrinks ([Costs](#costs)) | none (mimalloc: page queues) |
| **full slabs** | slabs without free slots, per class | doubly linked list | keep them out of the partial scan; a slab comes back to the partial list when a slot is freed | time | none (mimalloc: the full queue) |
| **empty slabs** | completely free slabs (at most 4 per class, 4 MiB in all) | list per class | hysteresis: a class that drains and refills reuses its slab instead of giving the pages back and carving a new one | time (and page-layer churn) | none |
| **tiny bitmap** | the 16- and 32-byte classes | the state bitmap itself: no free list | no pointer inside a free slot that a small overflow could corrupt; every allocation picks a random place | safety, and memory (no 8-byte next pointer in 16-byte slots) | fast bins (in spirit: the small sizes; glibc links them in-band) |
| **unsorted runs** | page-run blocks freed recently (at most 16) | FIFO list | a block of the same size is often requested again soon: exact fit without splitting or coalescing; the others are sorted into the run bins on the way, as in glibc | time | unsorted bin |
| **run bins** | free page runs that have memory behind them | 1024 lists, one per page count, plus a bitmap of the non-empty ones; neighbours coalesce on free | best fit in a few word scans; coalescing keeps big runs available | memory (fragmentation) | small and large bins |
| **decommitted runs** | free page runs handed back to the kernel | the same structure, separate lists | the address range is kept, the physical memory is not; best fit prefers runs with memory, so pages are faulted in again only when needed | memory (resident set) | none (`malloc_trim` does something similar on request) |
| **retained huge** | freed huge mappings (at most 4, 32 MiB in all, each at most 16 MiB) | list, oldest unmapped first | a program that allocates and frees large buffers in a loop does not `mmap` and `munmap` each time | time (system calls and page faults) | none (glibc raises its mmap threshold instead) |
| **zeroed** | memory known to hold zeros: the never-used slots of slabs carved from untouched or decommitted pages, clean pages of runs, new huge mappings | a flag per slab and the chunk's page bitmap | `alloc_zeroed` takes known-zero memory first and skips the `memset` | time | calloc skips the memset for fresh `mmap` memory |
| **quarantine** | freed blocks waiting before reuse (64 blocks and 1 MiB in fast mode, 4096 and 16 MiB in strict) | FIFO ring buffer | a freed block is not handed out again at once, and it is poisoned while it waits, so a write after free is found when it leaves or is reused | safety: use-after-free writes, and makes double frees detectable for longer | none (ASan, Scudo and hardened_malloc have one) |
| **condemned** | blocks found damaged | addresses of the first 64, counts of all | in continue mode, a damaged block is taken out of use for good instead of being handed to another part of the program | safety | none |

How each one is proven to do its job: `tests/cases/heap_bins.mg` (one section per bin, through the `hits` counters), `heap_condemned.mg`, `heap_decommit.mg` (with `mincore`) and `heap_huge.mg`.

## The life of a block

A small block, from `alloc` to reuse:

```text
                     alloc(n)
                        |
     +------------------+-------------------+
     | front cache has one of this class?   |
     |   yes: take it (check its poison)    |
     |   no:  current slab, then the        |
     |        fullest partial slab, then an |
     |        empty slab, then a new slab   |
     |        (tiny classes: bitmap)        |
     +------------------+-------------------+
                        |
                    [ LIVE ]  canary after the data, state LIVE in the bitmap
                        |
                     free(p)  checks: address, state, canary
                        |
                 poison the block
                        |
                 [ QUARANTINE ]  FIFO; strict mode re-checks the poison on the way out
                        |
          +-------------+--------------+
          |                            |
   [ FRONT CACHE ]               back to its slab: encoded free-list
   (if it has room and the       link, state FREE
    slab is not half free)
          |                            |
          +---> next alloc        slab full? -> [ PARTIAL ]
                of the class      slab empty? -> [ EMPTY SLABS ] or pages to the [ RUN BINS ]

   at any point, in continue mode, a block found damaged -> [ CONDEMNED ] (never reused)
```

A page run: `alloc` takes an exact fit from the **unsorted** bin, else the best fit from the **run bins**, else from the **decommitted** runs, else a new chunk. `free` checks and poisons it, it waits in the **quarantine**, goes to the **unsorted** bin, and from there into the **run bins**, coalesced with its free neighbours. Free pages that stay unused through a whole decay epoch are decommitted and move to the **decommitted** runs; a chunk that becomes completely free is unmapped (one is kept).

A huge block: `alloc` reuses a **retained** mapping that fits (wasting at most half of it) or maps a new one; `free` puts it in the **retained** bin or unmaps it.

## Metadata

Nothing the allocator relies on is stored next to user data, except what is checked before it is believed:

| Structure | Where | Size |
| --- | --- | --- |
| allocator state (`Ribbon`: size classes, front caches, bins, quarantine, statistics) | its own mapping, made by the first allocation | 172 KiB (mostly untouched) |
| chunk descriptor (`RbChunk`): the run of each page, a dirty bit per page, **2 bits of state per 16-byte granule** | its own mapping, one per chunk | 76 KiB per 4 MiB chunk (1.8%) |
| run records (`RbRun`: a slab's class, counts, free-list head, permutation key) | pools of 64 KiB mappings | 144 bytes per run |
| huge records (`RbHuge`) | pools of 64 KiB mappings | 104 bytes per huge block |
| address map: one entry per 4 MiB of address space (null, a chunk, or a huge block) | two levels, second-level tables mapped on demand | 128 KiB per 64 GiB of address space used |

(The sizes are for 4 KiB kernel pages; with bigger ones, each mapping is rounded up to whole kernel pages: see [Page sizes](#page-sizes).)

The state bitmap gives every block start one of four states: NONE (not a block start), FREE (on a free list or free in a tiny slab), LIVE, HELD (in the quarantine, a front cache, or condemned). Only block starts ever have a state other than NONE, so "LIVE" proves both that a pointer is allocated and that it points at the start of its block. `free` finds everything from the address alone: address map, then the chunk's page table, then the run, then the state, without reading the memory the pointer points at (so `free(&local)` is reported, not a crash).

Inside blocks there are only three things: the **canary** after the data, the **encoded next pointer** in the first 8 bytes of a free slot on a free list, and **poison** in freed blocks.

## Hardening

Every error the heap detects is reported on standard error, with the size class or size of the block and offsets but never an address (so the message is the same on every run), and the program exits with status 1. Messages start with `panic: heap:`. A complete list, with the test that triggers each:

| Error | Message (example) | Test |
| --- | --- | --- |
| double free | `double free: a block in the 48-byte class that was already freed` | `heap_fail_double.mg` |
| free of a pointer the heap did not hand out | `free of a pointer the heap did not allocate` | `heap_fail_invalid.mg` |
| free of an interior pointer | `free of a pointer 32 bytes inside a block in the 112-byte class` | `heap_fail_interior.mg` |
| overflow past a block | `heap corruption: the canary after a 100-byte block in the 112-byte class was overwritten (buffer overflow), found by free` | `heap_fail_canary.mg` |
| write after free | `heap corruption: freed a block in the 112-byte class was written at byte 20 (use after free), found by alloc` | `heap_fail_uaf.mg`, `heap_fail_uaf_run.mg` (a page run), `heap_fail_strict.mg` (found in the quarantine) |
| overwritten free-list pointer | `heap corruption: the free list of the 112-byte class points at something that is not a free slot (overwritten free-list pointer), found by alloc` | `heap_fail_freelist.mg` |

`realloc` and `heap_block_size` check their pointer the same way as `free`. To stop in a debugger at the moment of an error, set a breakpoint on `rb_err_end`.

### Double and invalid free

**Catches, deterministically:** freeing a block twice while it is in the quarantine, a front cache or on its slab's free list, or while it is a free page run or retained huge mapping; freeing any address that is not the start of a live block (a stack or global address, a pointer into the middle of a block, a pointer into free heap memory, a pointer past the slots of a slab).

**Misses:** a double free after the block has been handed out again to another `alloc`: then the pointer is the start of a live block, and freeing it frees the other owner's block. The quarantine makes this window later (64 frees in fast mode, 4096 in strict), not impossible.

### Canaries

Every block is followed by at least 8 bytes of canary, ending at the end of its slot. The last 8 bytes of the slot are the **trailer**: the requested size in the low 32 bits and a keyed hash of the block's address and size in the high 32 (for huge blocks the whole word is the hash). Between the data and the trailer are fill bytes (a per-process random value). Fast mode writes and checks the first 8 fill bytes; strict mode all of them. `free`, `realloc` and `heap_check` verify the canary.

**Catches:** any linear overflow past the end of a block (one byte is enough), when the block is freed, reallocated or checked; a trailer overwritten by anything, since the hash does not match (and the size in it is then never used).

**Misses:** an overflow that skips the canary and writes further on (into the next slot), until that block is checked; a write before the start of a block; an overflow of a block that is never freed or checked. Reads are never detected.

### Encoded free-list pointers

A free slot on a slab's free list holds the address of the next free slot, encoded as `next ^ secret ^ (own address * constant)`, like glibc's safe-linking but keyed with a per-process secret. The head of the list is kept out of line, in the run record. Before a link is followed it is decoded and checked: it must point into the same slab, at a slot start, whose state is FREE. The 16- and 32-byte classes have no in-band list at all (the tiny bitmap).

**Catches:** a free-list pointer overwritten by an overflow or a write after free, before it is followed, so a forged pointer cannot make `alloc` return an arbitrary address.

**Misses:** nothing about the list itself, except that in continue mode the slots after the damage are given up (counted as lost).

### Randomization and the secret

At start-up Ribbon asks the kernel for 32 random bytes: `getrandom` (Linux system call 318, non-blocking) or `getentropy` (macOS `SYS_getentropy`, 500 in `<sys/syscall.h>`). They key the canaries, the free-list encoding and the slot permutations, and choose the poison and fill bytes. `heap_stats().kernel_secret` says whether it worked (tests check that it does on both systems). The fallback, if the kernel gives nothing (for example a Linux process started before the kernel's entropy pool is seeded), mixes the addresses that address-space randomization gives (the stack, the heap's state mapping, the program's data) and the process id. That is much weaker; `heap_dump` then says `WEAK SECRET`.

The never-used slots of a slab are handed out in the order of a keyed permutation (cycle-walking a small invertible mixing function), so consecutive allocations are not adjacent and their order cannot be predicted without the secret; tiny slots are picked from a random place in the bitmap. Freed slots are reused LIFO, after the quarantine.

### Quarantine and poison

A freed block is filled with poison (its first 64 bytes in fast mode, all of it in strict mode) and waits in a FIFO quarantine before it can be reused. When it is handed out again, and when strict mode lets it leave the quarantine, the poison is checked.

**Catches:** writes after free into the poisoned part, while the block is in the quarantine, a front cache or on a free list (fast mode: in the first 64 bytes; strict: anywhere).

**Misses:** writes beyond the poisoned part in fast mode; writes after the block has been reused; reads after free (they see poison, which often makes the bug visible, but nothing reports it).

### Guard pages

A huge block ends right before an inaccessible page (at most 23 bytes of rounding between them) and its pages start after another. Both guards and the pages between them are whole kernel pages, so with 16 KiB kernel pages a guard is 16 KiB, and the block's first byte may be up to 16 KiB after the end of the leading guard ([Page sizes](#page-sizes)). `tests/cases/heap_huge.mg` checks both guards with `write(2)`, which returns `-EFAULT` for an inaccessible address instead of crashing.

**Catches:** a linear overflow past a huge block, at the moment it happens (the program is killed by the kernel: `SIGSEGV` or `SIGBUS`, not a heap message); in strict mode, any access to a huge block in the retained bin (it is made inaccessible).

**Bounded:** each guarded block costs three kernel mappings, and Linux allows 65530 per process by default (`vm.max_map_count`), so only 1024 huge mappings at a time have guards (at most 3072 mappings); further huge blocks are mapped without them. `heap_stats().guarded` counts the guarded ones. Slabs and page runs have no guard pages (the canaries cover them).

## Modes

| Mode | What it adds | Cost (`bench/allocs.mg`) |
| --- | --- | --- |
| **fast** (default) | everything above: state checks, canary (trailer and 8 fill bytes), encoded and checked free lists, randomized slots, 64-block quarantine with 64 bytes of poison | 0.62 s (old allocator: 0.22 s) |
| **strict** | every fill byte of the canary and every byte of poison written and checked, a 4096-block (16 MiB) quarantine whose poison is checked when blocks leave it, new blocks filled with `0xa5` instead of old contents (all of a slab block, the first 64 KiB of larger ones), retained huge mappings made inaccessible, and a full `heap_check()` whenever the operations since the last one outnumber the live blocks plus the quarantine's bytes / 64 (plus 1024), about what one check costs, so its cost stays constant per operation on average | 3.0 s |
| **paranoid** | strict, and `heap_check()` before every operation | proportional to the size of the heap, per operation: for small cases |
| **continue** (combines with the others) | errors are reported (`heap error: ...`) and the program goes on; damaged blocks are condemned | |

Strict mode checks the block an operation touches completely (every canary byte on `free` and `realloc`, every poison byte on reuse and when it leaves the quarantine) and the whole heap every so often; paranoid mode checks the whole heap before every operation. Strict costs most where blocks are big, since every freed byte is poisoned and checked (see [Costs](#costs)).

The mode is chosen when the heap starts, at the first allocation:

1. by `heap_set_mode(HEAP_STRICT)` (or `HEAP_FAST`, `HEAP_PARANOID`, optionally `| HEAP_CONTINUE`), called before the first allocation; it returns false if the heap has already started. A call wins over the environment.
2. otherwise by the environment variable `MG_HEAP`: a comma-separated list of `fast`, `strict`, `paranoid`, `continue`, for example `MG_HEAP=strict,continue ./prog`. An unknown word gives a warning.

The environment is read through `rt_entry_sp`: when the program uses that variable, the compiler's entry stub stores its initial stack pointer there (argc, argv, a null, then the environment, and on Linux the auxiliary vector after it, where the heap finds the kernel's page size). A program that does not allocate does not use it, and its entry stub is unchanged.

## Page sizes

The heap's own page is 4 KiB on every system: slabs, page runs and the size classes are made of 4 KiB pages, so a program gets the same blocks everywhere. The kernel's page is not always 4 KiB. It is on x86-64; on 64-bit ARM, macOS runs arm64 programs with 16 KiB pages, Linux uses 16 KiB pages on the Raspberry Pi 5 and on Apple silicon (Asahi Linux), and some ARM servers run Linux with 64 KiB pages.

Whatever the heap asks of the kernel about memory it already has must cover whole kernel pages. Linux and macOS refuse an `munmap`, `mprotect`, `madvise` or fixed `mmap` whose start is not at a page boundary, and round its length up to whole pages, so a request for part of a page acts on all of it: `madvise(MADV_DONTNEED)` on the first 4 KiB of a 16 KiB page would also zero the 12 KiB after them, which may belong to a block in use. So:

- **The page size** is found when the heap starts: on Linux in the auxiliary vector the kernel puts after the environment (`AT_PAGESZ`); macOS has none, and its page size is fixed per architecture (16 KiB for arm64 programs, 4 KiB for x86-64 ones). `heap_stats().page` says what the heap uses.
- **Every request is checked** before it is made: each `munmap`, `mprotect`, `madvise` and `mmap` the heap makes must be whole kernel pages, in address and length. One that is not would be a bug in the heap: it is not made, `heap_stats().misaligned` counts it, and strict and paranoid modes report it as a heap error.
- **Handing pages back.** A free run of pages is handed back only where it covers whole kernel pages. Its first and last 4 KiB pages may share a kernel page with a block in use next to it (free neighbours are always merged into one run): those stay as they are until that block is freed too. Only the pages handed back become known to be zero for `alloc_zeroed`. A free run is in the run bins when memory can be handed back from it (a whole kernel page of it holds some), otherwise in the decommitted bin; `heap_stats().clean` counts only the pages that really hold none.
- **Huge blocks** are whole kernel pages, with a whole kernel page as the guard on each side; with 16 KiB pages a huge block is rounded up to 16 KiB instead of 4 KiB.
- **Metadata** mappings are whole kernel pages: a chunk descriptor takes 80 KiB with 16 KiB pages and 128 KiB with 64 KiB pages, instead of 76 KiB.

With 4 KiB kernel pages, every request and every statistic is what it was before the heap knew about page sizes.

**Trying bigger pages on a machine with 4 KiB pages.** `heap_set_page(16384)` before the first allocation, or the environment variable `MG_HEAP_PAGE` (`16384` or `16k`, `65536` or `64k`), makes the heap work with bigger pages than the kernel's. It then aligns every request to them, gets new mappings aligned to them, as such a kernel would give them, and reports a request that is not whole pages as a heap error in every mode, so that a test shows it:

```text
panic: heap: decommit of a range that is not whole pages of the kernel's (16384 bytes) was refused (a bug in the heap)
```

The size must be a power of two, at least the kernel's page size and at most 4 MiB; otherwise `heap_set_page` returns false and `MG_HEAP_PAGE` is ignored with a warning. A call wins over the environment, as for the mode. `heap_stats().kernel_page` is the kernel's real page size.

```rust
fn main() {
    heap_set_page(16384);               // as if the kernel's pages were 16 KiB
    let p: *u8 = alloc(3000000);
    let s = heap_stats();
    println("page ", s.page, ", the huge block takes ", s.allocated, " bytes, refused requests ", s.misaligned);
    free(p);
    heap_trim();
    println("after heap_trim: refused requests ", heap_stats().misaligned);
}
```

```text
page 16384, the huge block takes 3014656 bytes, refused requests 0
after heap_trim: refused requests 0
```

`tests/cases/heap_pages_16k.mg` and `heap_pages_64k.mg` (and their strict-mode twins) check what such a kernel would do with the memory, with `mincore` and the blocks' contents: page runs freed between blocks in use at every alignment, `heap_trim`, `alloc_zeroed` reusing a run of which only part was handed back, a page run grown in place and shrunk, guarded and unguarded huge blocks, the retained bin, `realloc` across the tiers. `sh tests/check_heap_pages.sh` runs every heap test with `MG_HEAP_PAGE` set to 16 KiB and to 64 KiB (`LINUX=1`: also on Linux in Docker; `ARCH=aarch64`: on AArch64 Linux under QEMU): each prints exactly what it prints with 4 KiB pages.

**What this does not show.** The simulation checks everything the heap asks of the kernel, but the kernel answering is still one with 4 KiB pages. Nothing has been run on a kernel with 16 KiB or 64 KiB pages: not on Apple silicon (the AArch64 macOS executables are [untested on hardware](aarch64.md)), not on a Raspberry Pi 5 or an ARM server.

## Introspection

| Function | |
| --- | --- |
| `heap_stats() HeapStats` | Totals (`in_use`, `allocated`, `live`, `mapped`, `metadata`, `reserved`, `peak_mapped`, `clean`, `fragmentation` in percent), counts of operations and system calls (`allocs`, `frees`, `reallocs`, `mmaps`, `munmaps`, `decommits`), the tiers (`chunks`, `slabs`, `slabs_created`, `large`, `huge`, `guarded`), `errors`, `zero_skipped`, `mode`, `kernel_secret`, the kernel's page size (`page`, `kernel_page`) and the requests to the kernel refused because they were not whole pages (`misaligned`, always 0: [Page sizes](#page-sizes)), and one `HeapBin { count, bytes, hits }` for each of the twelve bins. |
| `heap_class_stats(c) HeapClassStats` | One size class: slot size, pages and slots per slab, slabs, live blocks, available slots, front-cache entries, partial, full and empty slabs, known-zero slots. |
| `heap_size_class(n)`, `heap_class_size(c)`, `heap_class_count()` | The size-class table. |
| `heap_block_size(p) i64` | The requested size of a live block (checked like `free`). |
| `heap_check() i64` | Walks the whole heap and verifies every invariant: each chunk's page map, every slab (states, free list, counts, the canary of every live slot, the poison of every free slot), every slab list, the quarantine and front caches (poison, states), every huge block's canary, the bins' and the counters' totals. Returns the number of problems; by default the first one ends the program, so it returns 0 or not at all. |
| `heap_dump()` | Prints everything: totals, every bin, the size classes in use, and a map of every chunk (one character per 16 pages). No addresses. |
| `heap_trim() i64` | Hands back everything it can: empties the quarantine and front caches, releases empty slabs and free chunks, decommits all free pages, unmaps retained huge blocks. Returns the bytes no longer backed by memory. |

`hits` counts, for each bin: allocations served (front cache), slabs chosen (partial), slabs that filled (full), slabs reused (empty), blocks allocated (tiny), exact fits (unsorted), best fits (run bins), runs reused (decommitted), mappings reused (retained), `alloc_zeroed` calls that skipped clearing (zeroed), blocks that left (quarantine), blocks condemned (condemned).

[`examples/heapviz.mg`](../examples/heapviz.mg) runs a few phases of allocation and draws the bins filling and draining.

```rust
fn main() {
    let a: *u8 = alloc(100);
    let b: *u8 = alloc_zeroed(5000);
    let big: *u8 = alloc(3000000);
    let s = heap_stats();
    println("live ", s.live, ", in use ", s.in_use, ", huge ", s.huge, ", class of 100 bytes: ",
        heap_size_class(100), " (", heap_class_size(heap_size_class(100)), "-byte slots)");
    free(a);
    free(b);
    free(big);
    let t = heap_stats();
    println("after free: live ", t.live, ", quarantine ", t.quarantine.count, ", retained huge ", t.retained.count,
        ", heap_check ", heap_check());
}
```

```text
live 3, in use 3005100, huge 1, class of 100 bytes: 6 (112-byte slots)
after free: live 0, quarantine 2, retained huge 1, heap_check 0
```

A detected error:

<!-- check: exit=1 -->
```rust
fn main() {
    let p: *u8 = alloc(24);
    free(p);
    free(p);
}
```

```text
panic: heap: double free: a block in the 32-byte class that was already freed
```

## Comparison with other allocators

| | glibc malloc | mimalloc | hardened_malloc | Ribbon |
| --- | --- | --- | --- | --- |
| Threads | per-thread arenas and tcache | per-thread heaps | per-thread arenas | single-threaded |
| Metadata | 16-byte header in front of every chunk; free-list links in-band | page metadata out of line, free lists in-band | all out of line | all out of line (BiBOP); only a canary, an encoded link and poison in-band |
| Size classes | 16-byte small bins to 1 KiB, then large bins (no per-class pages) | 8 per power of two (about 73 bins) | 4 per power of two up to 128 KiB | 272: 16-byte steps to 2 KiB, then 16 per power of two to 1 MiB |
| Kinds of bin | 5 | page queues (full, partial), free lists per page | slab states, quarantine | 12 |
| Free-list protection | safe-linking (address shifted and xored, no secret) | optional encoding with a key (secure mode) | no in-band lists | xor with a secret and the slot address, and validated before use |
| Double free | some (tcache key, top of fastbin) | in secure mode, some | always (bitmap) | always, while the block is not reused |
| Overflow | heap metadata checks catch some | guard pages between pages (secure mode) | canaries, guard slabs | canary after every block, guard pages for huge |
| Use after free | none | none | quarantine, zeroing | quarantine with poison check |
| Randomization | none | randomized free-list start (secure) | randomized slots | keyed slot permutation, random tiny slots |
| Returning memory | trim of the top and `madvise` on request | delayed purge | immediate | decay epochs, decommit with the address range kept, one chunk kept |

Ribbon's design is closest to hardened_malloc's (out-of-line metadata, quarantine, canaries, no trust in in-band data) with mimalloc's idea of slab queues and glibc's idea of an unsorted bin for page runs. It is much simpler than all three in one respect: there are no threads.

## Costs

Measured on the development machine (macOS 12, x86-64), CPU time (user + system), best of five runs; for the ablations, the variants of one workload were run in turn, five rounds, so that drift in the machine's speed affects all of them alike. Differences of a few percent are within the noise. "Old" is the allocator of version 0.2.0: power-of-two blocks with a 16-byte header, LIFO free lists, no checks, memory under 1 MB never returned.

**Speed.** On the allocation benchmark `bench/allocs.mg` (6 million random allocations, frees and growing reallocs of 8 bytes to 64 KiB, about 4400 blocks live), Ribbon in fast mode takes 0.61 to 0.67 s against 0.22 to 0.24 s for the old allocator: it is about 2.8 times slower. Where the time goes (a profile of a ten-times-longer run): 41% in the benchmark's own loop, mostly cache misses on the blocks (randomized slot order spreads consecutive blocks over the slab) and the copies of `realloc`, which the old allocator mostly avoided by rounding every block up to a power of two; about 13% each in allocation and in the quarantine's hand-over to the front caches; the rest in `free`'s checks (address map, page table, state bitmap, the canary's hash). macOS's C `malloc` takes 0.75 s on the same workload (`bench/allocs.c`). Programs that allocate little are not affected: every other benchmark in `bench/` is within the noise (`python3 bench/run.py`).

| Workload | Old | Ribbon fast | Ribbon strict | Old max RSS | Ribbon max RSS | Ribbon peak mapped |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `allocs`: random mix, 8 B to 64 KiB | 0.22 s | 0.62 s | 2.99 s | 14.8 MiB | 15.5 MiB | 16.7 MiB |
| tiny: a million live blocks of 1 to 24 bytes | 0.07 s | 0.32 s | 0.51 s | 48.4 MiB | **34.0 MiB** | 29.1 MiB |
| bursts: 3000 blocks of one size allocated and freed together, 3000 times | 0.82 s | 1.29 s | 6.55 s | 20.9 MiB | **8.9 MiB** | 12.6 MiB |
| page runs: 20 KiB to 500 KiB, 64 live, 400 000 replacements | 0.02 s | 0.17 s | 14.8 s | 13.0 MiB | 16.5 MiB | 20.7 MiB |
| huge: 20 000 buffers of 2 to 8 MB, allocated, touched, freed | 0.20 s | **0.01 s** | 0.82 s | 0.1 MiB | 9.8 MiB | 31.2 MiB |
| `alloc_zeroed` of 200 B to 60 KiB, 4096 live, 40 rounds | 0.59 s | 1.39 s | 4.87 s | 164.5 MiB | **37.9 MiB** | 135.2 MiB |
| `bintree`, `hashmap`, `strops` (bench/) | 0.86, 0.57, 0.81 s | 0.83, 0.58, 0.78 s | 0.82, 0.60, 0.71 s | 48.0, 4.0, 3.8 MiB | 48.1, 4.1, 3.9 MiB | |

Memory: the old allocator rounded every block up to a power of two and added a 16-byte header, so it used up to twice what was asked; Ribbon's size classes waste at most 1/17 above 2 KiB, tiny blocks carry no header, and freed memory goes back to the kernel. Its fixed cost is higher: the first allocation maps the allocator's state (172 KiB, mostly untouched) and a 4 MiB chunk with its 76 KiB descriptor. Huge blocks are faster because a freed mapping is retained and reused (the old allocator mapped and unmapped each one), at the price of keeping up to 32 MiB mapped.

Strict mode costs 1.6 to 5 times fast mode for small blocks and much more for big ones (page runs: 85 times), because every byte of every freed block is poisoned and checked again.

**What each bin buys.** Each `RB_USE_*` switch turned off in turn (bins that are not optional, the quarantine and the condemned bin, are not in the table). Time is relative to all bins on; memory is the peak mapped bytes, or as stated.

| Bin turned off | Where it matters | Effect of turning it off |
| --- | --- | --- |
| front cache | small-block churn | 4% slower on `allocs`, 9% on tiny blocks, 17% on the fragmentation workload |
| fullest-first (partial slabs, and the front cache returning slots of mostly empty slabs) | a heap that shrinks after a peak: 200 000 blocks, 80% freed, then 2 million replacements | slabs still in use at the end: **1370 instead of 278**, memory behind the heap 22.4 MiB instead of 6.1 MiB, and 18% slower; 4% faster on `allocs` |
| full slabs | refilling a class | 12% slower on tiny blocks, 18% on bursts, 4% on `bintree` |
| empty slabs | a class that drains and refills | in `heap_bins.mg`, 26 new slabs instead of 0 over 20 rounds; time within 2%; it costs memory: peak 12.6 MiB with it, 8.5 MiB without on the burst workload |
| tiny bitmap | 16- and 32-byte blocks | 3 to 7% **faster** without it: the bitmap scan costs more than a free list. It is there for safety: 16- and 32-byte slots hold no pointer an overflow could corrupt, and every allocation picks a random place |
| unsorted runs | page runs freed and reallocated at the same size | no measurable speed difference on the page-run workload; it is also where recently freed runs are poison-checked before reuse (`heap_fail_uaf_run.mg`), which extends use-after-free detection for page runs past the quarantine |
| retained huge | huge-buffer churn | **22 times slower** (0.24 s instead of 0.011 s: an `mmap`, `mprotect` and `munmap` and fresh page faults per buffer); without it the peak mapped is 8 MiB instead of 31 MiB |
| zeroed | `alloc_zeroed` | **2.6 times slower** (3.3 s instead of 1.3 s), and 127 MiB resident instead of 38 MiB: clearing memory that is already zero makes the kernel back every page |
| decommit | memory after a peak | 46.4 MiB resident instead of 37.9 MiB on the `alloc_zeroed` workload; 10% faster without it (no page faults on reuse) |

**Code size.** The heap's code is included only in programs that allocate. Hello world is the same as before (8755 bytes on macOS, 5712 on Linux, against 8756 and 5712; its machine code is identical; its zero-filled data is 16 744 bytes instead of 17 120, because the allocator's state is no longer a global). A program that allocates carries about 27 KiB more machine code: `bench/allocs.mg` has 31 610 bytes of code instead of 3 591 (51 633 bytes on disk instead of 17 130; Linux 45 368 instead of 6 336), since the checks, `heap_check` (which strict mode may call) and the error messages are always there. (Of those, 1949 bytes are for kernel pages bigger than 4 KiB: finding the page size, checking every request to the kernel, and simulating bigger pages for tests.)

## Tuning and limits

The constants at the top of the heap code (`RB_*`) set every bound named on this page: quarantine sizes, front-cache sizes, how many empty slabs and retained mappings are kept, the decay epoch (262144 calls of `free`), how many dirty free pages are always kept (1 MiB) and the cap above which they are decommitted at once (16 MiB plus a quarter of the heap), and the number of guarded huge mappings (1024). The `RB_USE_*` switches turn off the bins that exist for speed or memory.

Limits: blocks up to 2^46 bytes; a request above that, or one the kernel cannot map, panics with `out of memory`, as `alloc` always has. Kernel pages from 4 KiB to 4 MiB (any power of two; an `AT_PAGESZ` outside that range is ignored, and 4 KiB used). Requested sizes of slab and page-run blocks are stored in 32 bits (they are under 1 MiB). Memory that the program stops using is handed back only while the program keeps calling `free` (there is no background thread); `heap_trim()` hands it back at once.
