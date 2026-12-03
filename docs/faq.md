# Frequently asked questions

- [What is Magnesium for?](#what-is-magnesium-for)
- [Why not use LLVM?](#why-not-use-llvm)
- [How fast is the generated code compared with C?](#how-fast-is-the-generated-code-compared-with-c)
- [How fast is the compiler?](#how-fast-is-the-compiler)
- [How big are the executables?](#how-big-are-the-executables)
- [Which systems does it run on?](#which-systems-does-it-run-on)
- [Can I call C libraries?](#can-i-call-c-libraries)
- [What is missing?](#what-is-missing)
- [Is it memory-safe?](#is-it-memory-safe)
- [How do I debug a program?](#how-do-i-debug-a-program)
- [How do I inspect an executable?](#how-do-i-inspect-an-executable)
- [Why did my output disappear when the program crashed?](#why-did-my-output-disappear-when-the-program-crashed)
- [Why does `println('a')` print 97?](#why-does-printlna-print-97)
- [Why can't I name my function `free` (or `flush`, or `out_len`)?](#why-cant-i-name-my-function-free-or-flush-or-out_len)
- [Is the macOS system-call interface stable?](#is-the-macos-system-call-interface-stable)
- [Is there editor support?](#is-there-editor-support)
- [What license is it under?](#what-license-is-it-under)
- [How can I help?](#how-can-i-help)

## What is Magnesium for?

Writing small, fast, self-contained programs where you can see and control everything: command-line tools, interpreters, simulations, systems experiments, and learning how programs really run. A Magnesium executable is static, has no dependencies, starts instantly, and can be read instruction by instruction (`magnesium asm`). The compiler is small enough (about 11,500 lines of C) to read in a few evenings and to change without fear: every stage is described in [internals](internals.md).

It is not (yet) a general-purpose replacement for C, Rust or Zig: see [what is missing](#what-is-missing).

## Why not use LLVM?

Because owning the whole path from source to bytes is the point of the project.

- **Nothing in between.** The compiler emits machine code and writes the executable file itself (`x64.c`, `exe.c`). There is no assembler, linker or C library to install, configure or version-match, and building the compiler needs only a C compiler.
- **Small and understandable.** LLVM is millions of lines; Magnesium's whole back end, with inlining, memory forwarding with alias analysis, loop optimizations, conditional moves, jump tables, a graph-colouring register allocator, tail calls and the instruction encoder, is under 6,000. Every optimization is described in [internals](internals.md) and can be followed in the source.
- **Fast compilation.** No IR serialization, no pass pipeline of dozens of stages: see [how fast is the compiler](#how-fast-is-the-compiler).
- **Predictable output.** `magnesium asm` shows exactly the instructions that will run, and the executables are laid out to suit disassemblers and debuggers.

The price is honest too: one architecture (x86-64), two operating systems, and an optimizer that does not vectorize or unroll loops, so tight numeric loops are slower than `clang -O2` (see the next question).

## How fast is the generated code compared with C?

`make bench` builds each of the 20 programs in `bench/` from Magnesium and from equivalent C at `-O0`, `-O1` and `-O2`, checks that all outputs match, and reports the best CPU time of five runs. The current table, with the machine it was measured on, is in the [README](../README.md#benchmarks); it is kept in one place so the numbers do not go out of date here.

In general terms: optimized Magnesium code is several times faster than unoptimized C and close to `clang -O1`, ahead of it on some programs and behind on others; `clang -O2` stays ahead most clearly where it unrolls loops or vectorizes what Magnesium's vectorizer leaves alone (floating-point sums, loops mixing element sizes). Bounds checks cost nothing in the common loop shapes, where the compiler proves them away, and one compare and branch per access elsewhere (`--unchecked` removes them). Run `make bench` to measure on your own machine (it needs clang and python3).

## How fast is the compiler?

Fast enough not to notice for programs of this size. On the Intel Mac used for development (macOS 12), building `examples/hello.mg` takes about 20 milliseconds of wall-clock time, a few hundred lines such as `examples/raytracer.mg` about 0.1 seconds, and `apps/mgdis` (about 4,000 lines of Magnesium plus the libraries it imports) about 0.6 seconds. The optimizer of 0.2.0 made compilation two to three times slower than in 0.1.0, and a very large single function takes longer still (a 4,000-statement function takes over a second). The compiler reads all sources, compiles and writes the executable in one process, with no intermediate files.

## How big are the executables?

| Program | macOS | Linux |
| --- | ---: | ---: |
| `examples/hello.mg` | 8,756 bytes | 5,712 bytes |
| `examples/hello.mg`, `--strip` | 4,096 bytes | |
| `examples/tiny.mg`, `--no-std --strip` | 4,096 bytes | 248 bytes |

Measured with this version of the compiler. A Mach-O executable is at least one page (4 KB), because the kernel maps the `__TEXT` segment, which starts with the headers, page by page. On Linux there is no such minimum: the 248-byte file is a 64-byte ELF header, two program headers and 72 bytes of code. The symbol table and the unwind tables, which make the executables pleasant to disassemble and debug, cost a few hundred bytes to a few kilobytes (on macOS they also push the file over a page boundary); `-g` adds the line tables. `hello` also contains the code that reports a failed bounds check, about 1 KB, because `print` reaches it; `--unchecked` leaves it out.

Programs only carry the runtime functions they actually call: unreachable functions are not compiled.

## Which systems does it run on?

| | Status |
| --- | --- |
| x86-64 macOS | Supported and tested (macOS 12). |
| x86-64 Linux | Supported and tested (static executables; the test suite runs them in an Alpine Linux container). They need nothing from the system but the kernel, so they run on any distribution. |
| Apple Silicon Macs | Not supported natively: there is no ARM64 backend. Whether Rosetta 2 runs the x86-64 executables has not been tested. |
| Windows | No (no PE writer, and the system calls differ). WSL runs Linux executables, but this has not been tested. |
| Other architectures | No. |

Either system builds for the other: `--target linux` on a Mac, `--target macos` on Linux. `magnesium run` only runs programs for the system it is on. The compiler itself is portable C11 plus a little POSIX (`realpath`, `fork`, `execv`, `mkdtemp`) and is built with clang on macOS and gcc on Linux.

## Can I call C libraries?

No. Magnesium executables are static, with no dynamic loader, and the compiler cannot link object files or libraries. Everything a program uses is either Magnesium source or a system call. If you need a C library today, write the C program and call Magnesium's functionality another way (a subprocess, a file, a socket).

## What is missing?

Compared with C, and with what people usually expect from a new systems language:

- **Language:** no `==` on slices or strings (and on structs and [enums with payloads](language.md#enums-with-payloads) only through an `Eq` [impl](language.md#traits)), no `match` as an expression, operator overloading only through std's [traits](language.md#traits) and only between two values of the same type, no varargs (except the built-in `print`), no `const` pointers, no labeled `break`, no `goto`, no conditional expression, no compile-time code execution beyond constant expressions, no generic traits or associated types ([bounds](language.md#bounds-on-type-parameters) name plain traits).
- **Safety:** arrays and slices are bounds-checked, but raw pointers are not; there are no null checks and no lifetime tracking (a slice or pointer can outlive its memory); see [undefined behaviour](language.md#undefined-behaviour-and-traps). Integer overflow wraps silently. A failed check or `assert` ends the program: nothing can catch it.
- **Code generation:** x86-64 only. No vectorization, no loop unrolling, no live-range splitting, no position-independent executables, no threads or atomics.
- **Debugging:** DWARF line tables, function names and unwind tables; debuggers cannot show local variables by name.
- **Interop:** no C ABI linking, no object files, no dynamic libraries.
- **Library:** 16 modules (see the [index](README.md#standard-library)): strings, growable arrays, hash maps, hashing, encoding, math, files, processes, paths, time, sockets. No formatted printing beyond `print`/`println`/`print_fixed`, and most library functions still take pointers rather than slices.
- **Tooling:** no package manager, no language server. There is basic [editor support](../editors/README.md), a formatter ([mgfmt](mgfmt.md)) and a disassembler ([mgdis](mgdis.md)), both written in Magnesium.

## Is it memory-safe?

Not fully. Indexing arrays and slices is checked (unless you build with `--unchecked`), so the commonest memory error of C, running off the end of a buffer, stops the program with a message instead of corrupting memory. But raw pointers are as unsafe as in C: they can dangle, `p[i]` is not checked, `free` can be called twice, and slices do not keep their memory alive. The type system is stricter than C's (no implicit conversions, `bool` conditions, no integer/pointer mixing without `as`), which removes another class of mistakes, and division by zero and null dereferences reliably crash rather than corrupt anything. The [language reference](language.md#undefined-behaviour-and-traps) lists exactly what traps and what is undefined.

## How do I debug a program?

Build with `-g`, which adds DWARF line information and turns off inlining and tail calls, then use lldb (macOS) or gdb (Linux). Backtraces also work without `-g`, through the unwind tables every non-stripped executable carries.

```sh
./magnesium build -g examples/arena.mg -o arena-g
lldb -b -o "breakpoint set -F Arena.take" -o run -o bt arena-g
```

Breakpoints by function (lldb `breakpoint set -F name`, gdb `break name`) and by `file:line`, stepping by line, and backtraces work. For methods, whose names contain a dot, lldb needs `-F` (its `-n` does not find them) and gdb needs quotes (`break 'Arena.take'`). Printing variables by name does not: debug information does not describe variables yet. Read them from registers instead, using `magnesium asm -g` to see which register holds what; arguments arrive in `rdi rsi rdx rcx r8 r9` and `xmm0` to `xmm7`.

Simple print debugging works well too; remember that output is buffered ([see below](#why-did-my-output-disappear-when-the-program-crashed)), so use `eprint` or call `flush()` if the program might crash. A failed bounds check or `assert` already prints the file and line. The [tutorial](tutorial.md#19-debugging-with--g) has a worked example.

## How do I inspect an executable?

Magnesium executables are ordinary Mach-O and ELF files with named symbols and the conventional sections, so the usual tools work:

```sh
./magnesium build examples/shapes.mg -o shapes
nm -n shapes                    # every function and global, by address
objdump -d -M intel shapes      # disassembly with function names and resolved calls
otool -l shapes                 # Mach-O load commands and sections (Linux: readelf -a -W)
r2 -A shapes                    # radare2; then: afl, pdf @ sym._main, iz
```

On macOS the names carry the platform's leading underscore (`_main`, `sym._Shape.area` in radare2); the entry stub is `start` (`_start` on Linux). `magnesium asm file.mg` prints the same code before it is assembled, with the compiler's own labels. `-g` builds also work with `objdump -dl` (source lines interleaved) and `dwarfdump`. There is also [mgdis](mgdis.md), a disassembler and binary inspector written in Magnesium itself (`./magnesium build apps/mgdis/mgdis.mg -o mgdis`, then `./mgdis -s shapes`, `./mgdis -f main shapes`). `tests/check_tools.sh` checks the standard tools automatically; [internals](internals.md#writing-the-executable-exec) describes the file layout.

## Why did my output disappear when the program crashed?

`print` and `println` write into an 8 KB buffer that is flushed when the program exits normally, before it reads input, and when you call `flush()`. A crash (a signal such as `SIGSEGV` or `SIGFPE`) kills the process before the flush, and the buffered text is lost. While debugging, call `flush()` after the prints you care about, or print with `eprint`, which is not buffered. `sys_exit` also skips the flush; `exit`, `panic`, a failed bounds check and a failed `assert` do not.

## Why does `println('a')` print 97?

A character literal is a `u8`, a number, and `print` prints numbers in decimal. Print one byte as a character with `print_char('a')`, and a string with `print("a")`.

## Why can't I name my function `free` (or `flush`, or `out_len`)?

Because every program includes `std/core`, which already defines those names, and the names of std/core (like those of every file imported without `as`) are in the [one global namespace](language.md#one-global-namespace) of the program. (A file imported with `import "x" as m;`, or a `priv` declaration, could use the name for itself.) The full list is in [std/core](std/core.md#reserved-names). A method can reuse the name (`fn List.free(self: *List)` is fine, because its name is `List.free`), and so can a local variable.

## Is the macOS system-call interface stable?

Apple documents only the system library (`libSystem`) as stable, not the kernel's system-call numbers, which Magnesium programs use directly. In practice the numbers used here (`read`, `write`, `open`, `close`, `mmap`, `exit`, ...) have not changed in many years, but a future macOS could break existing executables; rebuilding with an updated compiler would then be needed. Tested on macOS 12.

## Is there editor support?

Syntax highlighting, comment toggling and bracket matching for VS Code, and syntax highlighting for Vim, in [`editors/`](../editors/README.md).

## What license is it under?

The [MIT License](../LICENSE): you can use, copy, modify and redistribute it, including in commercial work, as long as the copyright notice comes along. `lib/std/math.mg` also carries the permissive notices of the fdlibm code it was ported from, listed at the end of the LICENSE file.

## How can I help?

See [CONTRIBUTING.md](../CONTRIBUTING.md): how to build, the test scripts, and the conventions of the code.
