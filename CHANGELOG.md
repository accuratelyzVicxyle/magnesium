# Changelog

All notable changes to Magnesium are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/) (before 1.0, minor versions may change the language).

## Unreleased

### Standard library

- A new heap allocator, Ribbon ([docs/heap.md](docs/heap.md)), behind the same `alloc`, `alloc_zeroed`, `realloc` and `free`. 272 size classes (16-byte steps to 2 KiB, then 16 per power of two to 1 MiB) instead of power-of-two blocks; slabs with no header in front of any block (the metadata, including a 2-bit state per 16-byte granule, lives in separate mappings); page runs in 4 MiB chunks with best-fit bins and coalescing; huge blocks in mappings of their own with guard pages. Twelve kinds of bin, each measured or tested: front caches, partial, full and empty slabs, a tiny-block bitmap, unsorted runs, run bins, decommitted runs, retained huge mappings, known-zero memory, a quarantine and a condemned bin. Free memory goes back to the kernel (decommitted after a decay epoch, chunks unmapped); the old allocator kept every block under 1 MB mapped for good.
- Heap errors are detected and reported with the block's size class, exiting with status 1: double free, freeing an invalid or interior pointer, overflows past a block (an 8-byte canary with a keyed hash of the size), writes into freed blocks (poison checked before reuse), and overwritten free-list pointers (encoded with a per-process secret from `getrandom`/`getentropy`). Slot order is randomized. This is allocator hardening, not memory safety.
- Modes: `MG_HEAP=fast|strict|paranoid|continue` or `heap_set_mode`. Strict checks every canary and poison byte, keeps a 4096-block quarantine and runs a full heap check every so often; paranoid checks the whole heap before every operation; continue reports and goes on, condemning damaged blocks.
- Introspection: `heap_stats`, `heap_class_stats`, `heap_check`, `heap_dump`, `heap_trim`, `heap_block_size`, `heap_size_class`; `examples/heapviz.mg` draws the bins filling and draining.
- `realloc` that shrinks a block now always returns the same address (as documented), and a page-run block grows in place into free pages after it.
- `std/dns`: host-name lookup without libc: dotted quads, `/etc/hosts`, then DNS to the `/etc/resolv.conf` servers over UDP, with a TCP retry for truncated replies, `search`/`ndots`/`timeout`/`attempts`, CNAME chains, and a hardened reply parser. It never falls back to a public resolver.
- `std/url`: URL parsing, RFC 3986 relative references, HTTP/1.1 header helpers and a streaming chunked decoder.

### Compiler

- The entry stub stores its initial stack pointer in the runtime's `rt_entry_sp` when reachable code uses that global (one instruction), so the heap can read `MG_HEAP`; programs that do not allocate are unchanged.

### Examples

- `examples/mgcurl.mg`: a small curl for `http://` URLs (`-i`, `-I`, `-L` up to 10 redirects, `-o`, `-v`, `--dns`), with Content-Length, chunked and read-until-close bodies, and a clear refusal of HTTPS.

### Tests and benchmarks

- 19 new heap tests in `tests/cases/heap_*.mg`: a model-checked random workload, every size-class boundary, huge blocks and guard pages, memory returned to the kernel (checked with `mincore` on both systems), realloc across tiers, one test per kind of bin, a long stress run, the modes, and failing programs for every detected error (eight of them).
- `bench/allocs.mg` and `bench/allocs.c`: an allocation benchmark against the C library's `malloc`.

### Project

- The project is now released under the MIT License.
- Release packaging (`scripts/package.sh`) and a release workflow that publishes prebuilt Linux and macOS compilers for every version tag.
- `ROADMAP.md`, and the ray tracer's image in the README.

## 0.2.0

### Language

- Slices `[]T` (a pointer and a length): `a[lo..hi]`, `.len`, `.ptr`, conversion from arrays and from string literals.
- Run-time bounds checks on arrays and slices, with a message naming the index, the length and the source line. A constant index out of range is a compile error. `--unchecked` removes the checks; raw pointers are never checked.
- `for x in collection` over arrays and slices, and inclusive ranges `for i in a..=b`.
- `assert(condition)`.
- Type aliases: `type Name = T;`.
- `match` on integers, characters, enum members and booleans.
- `const F = some_function;` can now be called, and `println(&buf)` prints a byte array as text.

### Compiler

- New back end: graph-colouring register allocation with copy coalescing, store-to-load forwarding and dead-store elimination with alias analysis, global common-subexpression elimination, strength reduction, conditional moves, jump tables for `match`, tail calls, shrink-wrapped stack frames and cold-code layout. Function inlining.
- `-g`: DWARF line tables and function entries. Every non-stripped executable also carries unwind tables.
- Clearer errors for a struct literal in a condition, and a clean error instead of a crash for code nested more than 1500 levels deep.

### Fixed

- Constant expressions in global initializers were evaluated as untyped signed 64-bit integers (wrong results for unsigned division, shifts, comparisons and narrow types). They now use the same typed evaluation as code.
- An integer constant converted to `f32` at compile time was rounded twice.
- A global float initialized from an integer literal of 2^63 or more became negative.
- A shift by a variable count could be computed in the wrong register when its value, count and result had all been spilled to the stack.
- Objects of 2 GiB or more were accepted and miscompiled; they are now rejected.
- `struct S { a: [sizeof(S)]u8 }` crashed the compiler.
- An out-of-range float-to-integer conversion gave a different result when folded at compile time than at run time.
- `print_fixed` wrote past its buffer when asked for more than 18 digits.
- `magnesium build file.mg` without `-o` named its output `file.mg.out` instead of `file`.

### Standard library

- New modules: `std/str`, `std/vec`, `std/map`, `std/hash`, `std/encode`, `std/os`, `std/net`, `std/time`, `std/path`, `std/bits`, `std/complex`, `std/fs`, `std/sort`, `std/rand`.
- `std/math` now has the full set of elementary functions (`sin`, `cos`, `tan`, `exp`, `ln`, `pow`, and their relatives), written in Magnesium.

### Tools

- `mgdis`, an x86-64 disassembler and binary inspector written in Magnesium (`apps/mgdis/`).
- `mgfmt`, a Magnesium lexer, parser and source formatter written in Magnesium (`apps/mgfmt/`).
- `tools/fuzz/mgfuzz.py`, a differential fuzzer that compares random programs against clang.
- Editor support: a VS Code extension and Vim syntax files (`editors/`).

### Documentation and project

- `docs/`: a tutorial, the language reference with the grammar, a guide to the compiler's internals, standard-library reference pages and a FAQ.
- New check scripts: `tests/check_docs.sh`, `check_bounds.sh`, `check_mgdis.sh`, `check_mgfmt.sh`, alongside the encoder and binary-tool checks.
- 14 benchmarks (was 6), 21 example programs.
- `CONTRIBUTING.md`, this changelog, `.editorconfig`, and a GitHub Actions workflow that builds and runs the tests on Linux.

## 0.1.0

The first version.

### Language

- Integer types `i8` to `i64` and `u8` to `u64` (with `isize`/`usize` as aliases), `f32`, `f64`, `bool`, pointers `*T` with `*void`, fixed-size arrays `[N]T`, structs with C layout, enums of `i32` constants, function types `fn(A, B) R`.
- `let` and `var` with type inference, zero initialization and `= undefined`; `const` with compile-time evaluation; global variables with constant initializers.
- Literals that take the type their context asks for; no other implicit numeric conversions; explicit conversions with `as`.
- Functions, methods (`fn Type.name(self: *Type)`, called as `v.name()`), function pointers.
- `if`/`else`, `while`, `for i in a..b`, `loop`, `break`, `continue`, `return`, `match` on integer, enum and `bool` constants, `defer`.
- Integer arithmetic that wraps; division by zero traps; operators with bitwise operators binding tighter than comparisons, and comparisons that cannot chain.
- `import` of other files, with a single global namespace.
- Built-ins: `print`/`println` for any mix of strings, numbers, booleans and pointers; `syscall` with up to six arguments; `sqrt`; `mem_copy`/`mem_fill`; `sizeof`; `OS_MACOS`/`OS_LINUX`.
- Entry point `fn main()` or `fn main(argc: i64, argv: **u8)`, returning nothing or an exit code.

### Compiler

- Written in about 6,900 lines of C with no dependencies.
- Its own backend: a three-address IR over virtual registers; inlining of small functions and single-call-site functions; constant folding and dead-code elimination, including whole branches on compile-time conditions; loop-invariant code motion; common-subexpression elimination; division by constants through multiplication; folding of index arithmetic into addressing modes and of loads into instructions; compare-and-branch fusion and bottom-tested loops; linear-scan register allocation; removal of unreachable functions.
- Its own x86-64 instruction encoder, checked against NASM.
- Writes static Mach-O (macOS) and ELF (Linux) executables directly, with no assembler, linker or C library; either system can build for the other with `--target`.
- Executables carry a symbol table (functions and globals by name; methods as `Type.method`) and the conventional sections, so objdump, nm, radare2, gdb and lldb read them; `--strip` removes it.
- `-g` adds DWARF line information and function entries (and turns inlining off).
- `--no-std` builds without the runtime; `examples/tiny.mg` becomes a 248-byte Linux executable.
- Commands `build`, `run` and `asm` (the exact generated code as assembly).

### Runtime and standard library

- `std/core`, written in Magnesium on raw system calls and loaded automatically: buffered output and input, a size-class heap allocator on `mmap`, string helpers, `exit`, `panic`, system-call wrappers.
- `std/math`, `std/fs`, `std/sort`, `std/rand`.

### Testing

- 11 programs with exact expected output, each run with and without `-g`, and 34 programs that must be rejected with a specific error; Linux runs in Docker.
- `tests/check_encoder.sh`: the encoder against NASM; `tests/check_tools.sh`: executables against nm, otool, objdump, dwarfdump, lldb, radare2, readelf and gdb.
- `make bench`: six benchmarks against C at `-O0`, `-O1` and `-O2`.
