# std/core

`lib/std/core.mg` is the Magnesium runtime. It is included in every program automatically (leave it out with `--no-std`) and provides output, input, memory allocation, a few string functions, process exit, the system-call wrappers everything else is built on, and the handlers the compiler calls when a bounds check or an `assert` fails. It is about 3000 lines of Magnesium, most of them the heap allocator; reading it is the quickest way to see how a program talks to the kernel.

At its end it imports `std/fmt` (`lib/std/fmt.mg`), the run time of the [formatting built-ins](../language.md#formatted-output) `printf`, `printfln`, `eprintf`, `eprintfln` and `format`: the `FmtOut` destination type and the `rt_fmt_*` functions the compiler calls. Functions that a program does not use are left out of its executable, so this costs nothing otherwise.

The [built-in functions](../language.md#11-built-in-functions-and-constants) `print`, `println`, `assert`, `syscall`, `sqrt`, `mem_copy`, `mem_fill` and `sizeof` are part of the compiler, not of this module, but `print` and `println` call the `print_*` functions below, and failed checks call the [`rt_*` handlers](#failed-run-time-checks).

**Contents:** [Output](#output) · [Input](#input) · [Memory](#memory) · [Strings and bytes](#strings-and-bytes) · [Ending the program](#ending-the-program) · [Failed run-time checks](#failed-run-time-checks) · [System calls](#system-calls) · [Reserved names](#reserved-names)

## Output

Output to standard output is **buffered** in an 8 KB array. The buffer is written out (flushed):

- when it is full;
- when the program ends through `exit`, `panic` or by returning from `main`;
- before `read_byte` (and so `read_line`) waits for input, so prompts appear in time;
- by `eprint`, so that stdout and stderr appear in order;
- when you call `flush()`.

It is **not** flushed when the program is killed by a signal (a crash) or ends through `sys_exit`: whatever is still in the buffer is lost. If you write to file descriptor 1 yourself with `sys_write`, call `flush()` first.

| Function | Prints |
| --- | --- |
| `print_str(s: *u8)` | the NUL-terminated string `s` |
| `print_bytes(s: *u8, n: i64)` | exactly `n` bytes starting at `s` (zero bytes included); `n` of 8 KB or more is written directly |
| `print_char(c: u8)` | one byte |
| `print_int(x: i64)` | `x` in decimal, with a `-` if negative |
| `print_uint(x: u64)` | `x` in decimal |
| `print_hex(x: u64)` | `0x` and `x` in lowercase hexadecimal, no leading zeros (`0x0`, `0xff`) |
| `print_bool(b: bool)` | `true` or `false` |
| `print_float(x: f64)` | up to 6 decimals, trailing zeros removed (`2`, `0.5`, `3.141593`); from 1e15 up, a mantissa and an exponent (`1.5e20`); `nan`, `inf`, `-inf`. Negative zero prints as `0`. |
| `print_fixed(x: f64, digits: i64)` | exactly `digits` decimals, rounded (`print_fixed(2.0 / 3.0, 3)` prints `0.667`); `nan`, `inf`. `digits` is clamped to 0 to 18 (the fraction is built in a 64-bit integer), so asking for more prints 18. Values of 2^64 and above are divided by 10 until they fit and get an `e` exponent. |
| `flush()` | writes the buffered output now |
| `eprint(s: *u8)` | flushes stdout, then writes `s` to standard error, unbuffered |

`print(a, b, ...)` chooses among these by the type of each argument: `*u8` and `*i8` strings, and pointers to byte arrays (`&buf`, a `*[N]u8`), with `print_str` (so the array must contain a zero byte), a `[]u8` slice with `print_bytes` (exactly its `len` bytes), signed integers with `print_int`, unsigned ones with `print_uint` (so a `u8` character prints as a number; use `print_char` for the character), `bool` with `print_bool`, floats with `print_float` (an `f32` is widened first), and other pointers and function values with `print_hex`.

```rust
fn main() {
    print_str("str ");
    print_bytes("bytes!", 5);
    print_char('\n');
    print_int(-42); print_char(' ');
    print_uint(18446744073709551615); print_char(' ');
    print_hex(255); print_char(' ');
    print_bool(1 < 2); print_char('\n');
    print_float(3.0); print_char(' ');
    print_float(0.1 + 0.2); print_char(' ');
    print_float(1.0 / 3.0); print_char(' ');
    print_float(2.5e20); print_char(' ');
    let zero = 0.0;
    print_float(-1.0 / zero); print_char('\n');
    print_fixed(2.0 / 3.0, 3); print_char(' ');
    print_fixed(1.5, 0); print_char(' ');
    print_fixed(-0.125, 2); print_char('\n');
}
```

```text
str bytes
-42 18446744073709551615 0xff true
3 0.3 0.333333 2.5e20 -inf
0.667 2 -0.13
```

(`print_fixed` rounds the halfway case `0.125` away from zero, after the sign is printed.)

## Input

Standard input is buffered too, in an 8 KB array.

| Function | Returns |
| --- | --- |
| `read_byte() i64` | the next byte of standard input (0 to 255), or -1 at the end of input or on a read error. Flushes output before it has to wait. |
| `read_line(buf: *u8, cap: i64) i64` | reads one line into `buf`: at most `cap - 1` bytes, then a terminating zero. The newline is not stored. Returns the number of bytes stored, or -1 at the end of input when nothing was read. A last line without a newline is still returned. A line longer than `cap - 1` is cut short: the rest of it is read and thrown away. A `\r` before the newline is kept. |

<!-- check: stdin="first line\nsecond, longer line\nlast" -->
```rust
fn main() {
    var buf: [12]u8;
    loop {
        let n = read_line(&buf, 12);
        if n < 0 { break; }
        println(n, " [", &buf[0], "]");
    }
}
```

```text
10 [first line]
11 [second, lon]
4 [last]
```

## Memory

| Function | |
| --- | --- |
| `alloc(size: i64) *void` | Allocates `size` bytes, aligned to 16. The contents are not cleared (fresh memory from the kernel is zero, reused memory is not). Never returns null: when the system has no memory left, it panics with `out of memory`. |
| `alloc_zeroed(size: i64) *void` | The same, filled with zeros. |
| `realloc(p: *void, size: i64) *void` | Resizes a block from `alloc`, keeping its contents; returns the (possibly new) address. `realloc(null, n)` is `alloc(n)`. If the block is already big enough it is returned unchanged (the same address): shrinking never moves a block. |
| `free(p: *void)` | Returns a block to the allocator. `free(null)` does nothing. |

The allocator is **Ribbon**, described in full in [The heap](../heap.md). In short: blocks up to 16 KiB come from slabs in 176 size classes (16-byte steps up to 2 KiB, then 16 classes per power of two), blocks up to 1 MiB are runs of 4 KiB pages in 4 MiB chunks (96 more classes), and larger blocks get a mapping of their own with guard pages. There is no header in front of a block: its size is known from the page it is in. Every block is followed by at least 8 bytes of canary. Freed blocks wait in a quarantine, then go to a per-class front cache, a slab, or the page-run bins; twelve kinds of bin in all. Free pages go back to the kernel when they stay unused for a while, and `heap_trim()` hands back everything at once.

Heap errors are checked and reported, and the program exits with status 1: freeing a block twice, freeing an address that is not the start of a live block (a local, a global, a pointer into the middle of a block), an overflow past the end of a block (found when it is freed, reallocated or checked), and writes into a freed block (found before it is reused). The message names the size class, never an address:

```text
panic: heap: double free: a block in the 48-byte class that was already freed
```

This is hardening of the allocator, not memory safety: pointers are still raw, and a use after free whose block has already been handed out again, an overflow that skips the canary, or any read of freed memory is not detected. [The heap](../heap.md#hardening) lists what each check catches and misses.

The environment variable `MG_HEAP` (or `heap_set_mode` before the first allocation) chooses a mode: `fast` (the default), `strict` (every byte of canaries and poison checked, a large quarantine, new blocks filled with `0xa5`, a full heap check every so often), `paranoid` (a full heap check before every operation), and `continue` (report errors and keep going). The heap finds the kernel's page size itself (4 KiB, or 16 KiB for arm64 programs on macOS, or what Linux says); `MG_HEAP_PAGE=16k` or `64k` (or `heap_set_page`) makes it work with bigger pages than the kernel's, to test what such a kernel requires ([Page sizes](../heap.md#page-sizes)).

| Introspection | |
| --- | --- |
| `heap_stats() HeapStats` | Bytes in use and mapped, peak, fragmentation, counts of operations and system calls, and a `HeapBin { count, bytes, hits }` for each of the twelve bins |
| `heap_class_stats(c: i64) HeapClassStats` | One size class: slot size, slab size, slabs, live and available slots |
| `heap_size_class(n: i64) i64`, `heap_class_size(c: i64) i64`, `heap_class_count() i64` | The size-class table |
| `heap_block_size(p: *void) i64` | The requested size of a live block |
| `heap_check() i64` | Verify every invariant of the heap and every canary; returns the number of problems (by default the first one ends the program) |
| `heap_dump()` | Print every bin, the size classes in use and a map of the chunks |
| `heap_trim() i64` | Hand all free memory back to the kernel; returns the bytes released |
| `heap_set_mode(mode: i64) bool` | `HEAP_FAST`, `HEAP_STRICT`, `HEAP_PARANOID`, optionally `\| HEAP_CONTINUE`; only before the first allocation |
| `heap_set_page(size: i64) bool` | Work with kernel pages of `size` bytes (16384, 65536: bigger than the kernel's are simulated, for tests); only before the first allocation |

```rust
fn main() {
    let n = 5;
    let squares: *i64 = alloc(n * sizeof(i64));
    defer free(squares);
    for i in 0..n { squares[i] = i * i; }

    var grown: *i64 = alloc_zeroed(2 * sizeof(i64));
    grown = realloc(grown, 4 * sizeof(i64));     // the two zeros are kept
    grown[2] = 7;
    defer free(grown);

    println(squares[4], " ", grown[0], " ", grown[2], " ", (squares as u64) % 16);
}
```

```text
16 0 7 0
```

## Strings and bytes

Strings are NUL-terminated `*u8`.

| Function | |
| --- | --- |
| `strlen(s: *u8) i64` | the number of bytes before the terminating zero |
| `str_eq(a: *u8, b: *u8) bool` | whether the two strings are equal |
| `mem_eq(a: *u8, b: *u8, n: i64) bool` | whether the first `n` bytes at `a` and `b` are equal |
| `parse_int(s: *u8) i64` | the decimal number at the start of `s`, with an optional `+` or `-`; stops at the first character that is not a digit and returns what it has so far (0 if there are no digits). There is no error indication and no overflow check: too many digits wrap around. |

The built-ins `mem_copy(dst, src, n)` and `mem_fill(dst, byte, n)` copy and fill bytes.

```rust
fn main() {
    println(strlen("hello"), " ", strlen(""));
    println(str_eq("abc", "abc"), " ", str_eq("abc", "abd"), " ", str_eq("ab", "abc"));
    println(mem_eq("abcdef", "abcxyz", 3), " ", mem_eq("abcdef", "abcxyz", 4));
    println(parse_int("123"), " ", parse_int("-45kg"), " ", parse_int("+7"), " ", parse_int("x1"));
}
```

```text
5 0
true false false
true false
123 -45 7 0
```

## Ending the program

| Function | |
| --- | --- |
| `exit(code: i64)` | Flushes output and ends the process with status `code` (the system keeps the low 8 bits). Does not return. Deferred statements do not run. |
| `panic(msg: *u8)` | Flushes output, writes `panic: ` and `msg` and a newline to standard error, and exits with status 1. Does not return. |

Returning from `main` calls `exit` with `main`'s result (0 for a `main` that returns nothing); see [program entry and exit](../language.md#12-program-entry-and-exit).

## Failed run-time checks

When a [bounds check](../language.md#bounds-checks) or an `assert` fails, the code the compiler generated stores the details in four globals and calls one of three handlers with the name of the source file (its base name, `prog.mg`). Programs do not call these themselves.

| | |
| --- | --- |
| `rt_index_fail(file: *u8)` | prints `panic: index A out of range for length B at file:LINE` |
| `rt_slice_fail(file: *u8)` | prints `panic: slice [A..B] out of range for length C at file:LINE`, or `panic: slice [A..B] ends before it starts at file:LINE` for a raw pointer sliced backwards |
| `rt_assert_fail(file: *u8)` | prints `panic: assertion failed at file:LINE` |
| `rt_fail_a`, `rt_fail_b`, `rt_fail_c`, `rt_fail_line` | `i64` globals the compiler fills in before the call: the index or slice start, the length or slice end, the length of the sliced object (-1 for a raw pointer), and the source line |

Each handler flushes buffered output, writes its message to standard error in one `write`, and exits with status 1 (deferred statements do not run). The message is built in a fixed 256-byte buffer, so it needs no memory allocation.

With `--no-std` these functions do not exist; the compiler then writes a fixed message such as `panic: index out of range at prog.mg:8` with a raw system call instead. A `--no-std` program can define the three functions and four globals itself (with exactly these names and types), and the compiler calls those.

## System calls

These wrap the `syscall` built-in with the right call number for the target system. Each returns the kernel's result, which is negative (`-errno`) on failure, on macOS as on Linux.

| Function | System call |
| --- | --- |
| `sys_read(fd: i64, buf: *u8, len: i64) i64` | `read`: bytes read, 0 at end of file |
| `sys_write(fd: i64, buf: *u8, len: i64) i64` | `write`: bytes written (bypasses the output buffer) |
| `sys_open(path: *u8, flags: i64, mode: i64) i64` | `open`: a new file descriptor. Flags 0, 1 and 2 are read-only, write-only and read-write on both systems; the other flag bits differ (create, truncate and append are `0x40`, `0x200`, `0x400` on Linux and `0x200`, `0x400`, `0x8` on macOS), so test `OS_MACOS` when you need them, as `std/fs` does. |
| `sys_close(fd: i64) i64` | `close` |
| `sys_exit(code: i64)` | ends the process at once: `exit_group` on Linux, `exit` on macOS. Does **not** flush the output buffer; use `exit` unless you mean it. |
| `sys_mmap(len: i64) *void` | `mmap` of `len` bytes of private, anonymous, zeroed, readable and writable memory; null on failure |
| `sys_munmap(p: *void, len: i64) i64` | `munmap` |

The constants `STDIN`, `STDOUT` and `STDERR` are 0, 1 and 2 (untyped, so they adapt like literals).

## Reserved names

Because every program includes `std/core` and there is [one global namespace](../language.md#one-global-namespace), none of these names can be declared again anywhere in a program (as a function, global, constant or type):

```text
STDIN STDOUT STDERR
sys_read sys_write sys_open sys_close sys_exit sys_mmap sys_munmap
exit panic
strlen str_eq mem_eq parse_int
flush print_bytes print_char print_str print_uint print_int print_hex
print_bool print_fixed print_float eprint
read_byte read_line
alloc alloc_zeroed free realloc
heap_stats heap_class_stats heap_size_class heap_class_size heap_class_count heap_block_size
heap_check heap_dump heap_trim heap_set_mode heap_set_page HeapStats HeapBin HeapClassStats
HEAP_FAST HEAP_STRICT HEAP_PARANOID HEAP_CONTINUE
rt_index_fail rt_slice_fail rt_assert_fail rt_fail_a rt_fail_b rt_fail_c rt_fail_line
rt_fail_exit rt_msg_str rt_msg_int rt_msg rt_msg_len RT_MSG_CAP
OUT_CAP out_buf out_len IN_CAP in_buf in_pos in_len
rb Ribbon rt_entry_sp, and every name starting with rb_, Rb or RB_
FmtOut, and (std/fmt) every name starting with rt_fmt_ or RT_FMT_
```

std/core also declares [std's traits](traits.md) (`Eq`, `Ord`, `Hash`, `Display`, `Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`, `Scalar`). Traits have a namespace of their own, so these take no name from the list above's namespace: a program may still have a struct called `Hash` or a function called `Display`; only another trait of the same name in the shared namespace would clash.

`FmtOut` is the destination type of `format` (see [Formatted output](../language.md#formatted-output)). The four lines before it are internal (the check handlers, the buffers, and the allocator's state, functions, types and constants); do not use them directly. More generally, names starting with `rt_` are reserved for code the compiler calls. A local variable may still shadow any of these names inside its scope.
