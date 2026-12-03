# Magnesium documentation

Magnesium is a low-level programming language whose compiler turns source code directly into x86-64 or ARM64 (AArch64) machine code and writes a static macOS or Linux executable itself: no LLVM, no assembler, no linker, no C library. These pages describe version 0.4.0 (see the [changelog](../CHANGELOG.md) for what changed since 0.3.0).

## Start here

| Page | For |
| --- | --- |
| [Tutorial](tutorial.md) | Installing, then writing real programs step by step: variables, functions, control flow, arrays and slices, bounds checks and `assert`, structs and methods, pointers and memory, strings, input, command-line arguments, files, modules, system calls, debugging, reading the assembly, cross-compiling. |
| [FAQ](faq.md) | Why there is no LLVM, how fast the code is compared with C, what is missing, which systems are supported, how to debug and inspect executables. |

## Reference

| Page | Contents |
| --- | --- |
| [Language reference](language.md) | Every rule of the language: lexical structure, types (including slices and type aliases), operators and their exact semantics, conversions, statements (`for` over ranges and collections, `defer`, `match`), tuples, closures and local functions, bounds checks, constants, built-ins, program entry and exit, what traps and what is undefined, generics, imports, modules (`import "x" as m;`, `priv`) and the shared namespace, and the grammar in EBNF. |
| [The heap](heap.md) | Ribbon, the allocator behind `alloc` and `free`: tiers, the 272 size classes, the twelve kinds of bin (versus glibc's five) and what each is for, out-of-line metadata, the hardening and exactly what it catches and misses, fast and strict modes, `heap_stats`/`heap_check`/`heap_dump`, and measured costs. |
| [AArch64](aarch64.md) | Compiling for 64-bit ARM: Linux (tested under emulation) and Apple silicon (untested on hardware), the conventions, how the code differs from x86-64, what the executables contain and why, and how the back end is tested. |
| [Standard library](#standard-library) | One page per module, below. |

### Standard library

`std/core` is part of every program. Every other module is included with `import "std/<name>";`. Imported this way, all modules share the program's [global namespace](language.md#one-global-namespace), so each one prefixes its names; `import "std/map" as maps;` keeps a module's names to itself ([modules](language.md#modules-import-name-as-m)).

| Module | Contents |
| --- | --- |
| [std/core](std/core.md) | Buffered output (`print_*`, `flush`, `eprint`; with `std/fmt`, the run time of `printf` and `format`), input (`read_byte`, `read_line`), the heap (`alloc`, `realloc`, `free`), `strlen`, `str_eq`, `parse_int`, `exit`, `panic`, system-call wrappers, and the handlers for failed bounds checks and assertions |
| [std/str](std/str.md) | C-string helpers and `StrBuf`, a growable string builder |
| [std/option](std/option.md) | `Option[T]` and `Result[T, E]`: optional values and results, with `try` |
| [std's traits](std/traits.md) | `Eq`, `Ord`, `Hash`, `Display`, `Add` & co., `Scalar`: the traits in std/core behind operators, printing and map keys |
| [std/vec](std/vec.md) | Growable arrays |
| [std/map](std/map.md) | Hash maps with open addressing |
| [std/sort](std/sort.md) | `sort_i64`, `sort_slice` and `sort_by` for any element type, `sort_ord` by `Ord` |
| [std/hash](std/hash.md) | Checksums and hash functions |
| [std/encode](std/encode.md) | Hex and Base64 encoding and decoding |
| [std/bits](std/bits.md) | Bit manipulation on unsigned integers |
| [std/math](std/math.md) | Elementary functions (`sin`, `exp`, `ln`, `pow`, ...) written in Magnesium (no libm) |
| [std/complex](std/complex.md) | Complex numbers |
| [std/rand](std/rand.md) | `Rng`: a reproducible xorshift64\* generator |
| [std/fs](std/fs.md) | `read_file`, `write_file`, `read_fd`: whole files at once |
| [std/os](std/os.md) | Processes, files, directories and error codes |
| [std/path](std/path.md) | Lexical operations on `/`-separated paths |
| [std/time](std/time.md) | Clocks, calendar dates, ISO 8601 and HTTP date formatting |
| [std/net](std/net.md) | IPv4 TCP and UDP sockets |
| [std/dns](std/dns.md) | Host-name lookup (`/etc/hosts`, then DNS over UDP and TCP to the servers of `/etc/resolv.conf`), and std/url: URL parsing, relative references, HTTP/1.1 headers and chunked bodies |

## Inside the compiler

| Page | Contents |
| --- | --- |
| [Internals](internals.md) | The pipeline, how slices and bounds checks are compiled, the IR, every optimization pass, graph-colouring register allocation, the calling convention, instruction encoding, the Mach-O and ELF files it writes, symbols, DWARF and unwind tables, the `_start` stub, and the tests. |
| [Contributing](../CONTRIBUTING.md) | Building, testing, the check scripts, code conventions. |
| [Changelog](../CHANGELOG.md) | What each version added. |

## Tools

| | |
| --- | --- |
| [mgdis](mgdis.md) | An x86-64 disassembler and binary inspector for ELF and Mach-O files, written in Magnesium (`apps/mgdis/`). |
| [mgfmt](mgfmt.md) | The Magnesium source formatter, written in Magnesium (`apps/mgfmt/`). |
| [mglsp](mglsp.md) | A language server (diagnostics, definition, hover, completion, references, rename, formatting) for VS Code, Neovim, Vim and other editors, written in Magnesium (`apps/mglsp/`). |
| [mgfuzz](../tools/fuzz/README.md) | A differential fuzzer that compares random Magnesium programs with equivalent C compiled by clang (`make fuzz`). |
| [Editor support](../editors/README.md) | Syntax highlighting for VS Code and Vim, and the VS Code client for mglsp. |
| `tests/check_docs.sh` | Compiles and runs every complete program in these pages and compares the output with the text; checks the links. |

## Conventions in these pages

Code blocks tagged `rust` are Magnesium (GitHub has no Magnesium highlighter, and Rust's is the closest). A block that contains `fn main` is a complete program, and when it is followed by a `text` block, that block is exactly what the program prints. `tests/check_docs.sh` verifies both. A block without `main` is a fragment. Shell commands are in `sh` blocks and are meant to be run from the root of the repository. The rules for marking up new examples (for arguments, input, expected exit codes and expected compile errors) are at the top of `tests/check_docs.py`.
