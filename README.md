<p align="center">
  <img src="assets/logo.svg" width="148" alt="Magnesium logo: a folded metal ribbon forming the letter M, burning white at one end, inside a hexagon">
</p>

<h1 align="center">Magnesium</h1>

<p align="center">
  <b>A low-level language that compiles straight to machine code.</b><br>
  No LLVM. No assembler. No linker. No C library.
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="docs/tutorial.md">Tutorial</a> ·
  <a href="docs/language.md">Language reference</a> ·
  <a href="docs/README.md#standard-library">Standard library</a> ·
  <a href="#tools-written-in-magnesium">Tools</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="docs/internals.md">Internals</a>
</p>

---

```rust
struct Vec2 { x: f64, y: f64 }

fn Vec2.length(self: *Vec2) f64 {
    return sqrt(self.x * self.x + self.y * self.y);
}

fn total(lengths: []f64) f64 {
    var sum = 0.0;
    for x in lengths { sum += x; }
    return sum;
}

fn main() {
    var points: [3]Vec2 = [Vec2 { x: 3.0, y: 4.0 }, Vec2 { x: 6.0, y: 8.0 }, Vec2 { x: 5.0, y: 12.0 }];
    var lengths: [3]f64;
    for i in 0..3 { lengths[i] = points[i].length(); }
    println("total length = ", total(&lengths));
}
```

The Magnesium compiler turns source code directly into x86-64 machine code and writes the executable file itself. Nothing else is in the pipeline: a Magnesium program is a static executable that talks to the operating system kernel through raw system calls. The runtime, the standard library, a disassembler and a code formatter are all written in Magnesium.

## At a glance

| | |
| --- | --- |
| **Own backend** | Its own optimizer, register allocator, instruction encoder, and Mach-O and ELF writers. The compiler is about 11,500 lines of C with no dependencies. |
| **Fast code** | Faster than `clang -O1` on 7 of 14 benchmarks and level with it on 4 more; 1.3 to 7 times faster than unoptimized C on all of them. |
| **Safe by default, raw when you ask** | Arrays and slices are bounds-checked with clear panic messages; raw pointers and `--unchecked` are there when you want none of it. |
| **A hardened heap** | Its own allocator, Ribbon: 272 size classes, twelve kinds of bin (glibc has five), no header in front of any block, canaries, a poisoned quarantine, encoded free lists and guard pages, so double frees, invalid frees, overflows and writes after free are reported instead of corrupting memory. |
| **Small executables** | Hello world is under 9 KB with its symbol table; the smallest program is 248 bytes. |
| **Cross-compiles** | macOS builds Linux executables and Linux builds macOS ones, with one flag. |
| **Tool-friendly** | Executables carry named symbols, standard sections and unwind tables, and `-g` adds source lines, so objdump, radare2, gdb and lldb read them like any other program. |
| **A real library** | 16 modules written in Magnesium: strings, collections, hashing, files, processes, TCP networking, time, and a full math library with no libm underneath. |
| **You can see everything** | `magnesium asm` prints exactly the instructions that will run. |

## Quick start

### Download

Prebuilt compilers are attached to every [release](https://github.com/accuratelyzVicxyle/magnesium/releases). Each archive holds the compiler, the standard library, the examples and the docs:

```sh
# Linux, x86-64: one static binary with no dependencies
curl -L https://github.com/accuratelyzVicxyle/magnesium/releases/latest/download/magnesium-linux-x86_64.tar.gz | tar xz
./magnesium-linux-x86_64/bin/magnesium run magnesium-linux-x86_64/examples/hello.mg

# macOS, Intel or Apple Silicon
curl -L https://github.com/accuratelyzVicxyle/magnesium/releases/latest/download/magnesium-macos-universal.tar.gz | tar xz
./magnesium-macos-universal/bin/magnesium run magnesium-macos-universal/examples/hello.mg
```

The compiler itself runs natively on both kinds of Mac, but the programs it writes are x86-64. On Apple Silicon they would need Rosetta 2, which has not been tested.

### Build from source

Building the compiler needs a C compiler and `make`. Using it needs nothing.

```sh
git clone https://github.com/accuratelyzVicxyle/magnesium.git
cd magnesium
make                                   # builds ./magnesium

./magnesium run examples/hello.mg      # compile and run
./magnesium build examples/arena.mg    # writes the executable ./arena
./magnesium asm examples/hello.mg      # show the machine code as assembly
```

Magnesium targets x86-64 macOS and x86-64 Linux, and either host can build for the other:

```sh
./magnesium build --target linux examples/hello.mg -o hello-linux
```

With Docker, nothing needs to be installed locally:

```sh
docker build -t magnesium .
docker run --rm -v "$PWD":/work magnesium run examples/hello.mg
```

| Command | Effect |
| --- | --- |
| `magnesium build file.mg [-o out]` | Compile to a native executable |
| `magnesium run file.mg [args...]` | Compile, run, and return the program's exit code |
| `magnesium asm file.mg` | Print the generated code as assembly |

| Option | Effect |
| --- | --- |
| `--target macos\|linux` | Operating system to build for (default: the one you are on) |
| `-g` | Add debug information: source files and line numbers for gdb, lldb and objdump |
| `--unchecked` | Remove run-time bounds checks on arrays and slices (`assert` still runs) |
| `--strip` | Leave out the symbol table, unwind tables and debug information |
| `--no-std` | Leave out the runtime entirely; see `examples/tiny.mg`, which with `--strip` builds into a 248-byte Linux executable |

## Documentation

| | |
| --- | --- |
| [Tutorial](docs/tutorial.md) | From installing to real programs: structs and methods, pointers and memory, files, command-line arguments, system calls, debugging with `-g`, reading the assembly, cross-compiling. Every example is a complete program. |
| [Language reference](docs/language.md) | Every rule: types, operators and their exact semantics, conversions, `defer` and `match`, compile-time constants, built-ins, what traps and what is undefined, imports, and the grammar. |
| [Standard library](docs/README.md#standard-library) | One page per module. |
| [The heap](docs/heap.md) | Ribbon, the allocator: size classes, the twelve kinds of bin, metadata, hardening and what it does not catch, modes, introspection, costs. |
| [Internals](docs/internals.md) | How the compiler works: the IR, the optimization passes, register allocation, the calling convention, instruction encoding, the Mach-O and ELF files it writes, DWARF, and the `_start` stub. |
| [FAQ](docs/faq.md) | Why no LLVM, speed compared with C, what is missing, platform support, debugging and inspecting executables. |
| [Editor support](editors/README.md) | Syntax highlighting for VS Code and Vim. |
| [Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [Roadmap](ROADMAP.md) | Building, the test scripts, code conventions; what changed in each version; where the project is going. |

Every complete program in the documentation is compiled and run by `tests/check_docs.sh`, which also checks that the output shown is what the program prints.

## What the compiler produces

`magnesium asm` shows exactly what will run. This function:

```rust
fn sum_squares(n: i64) i64 {
    var total = 0;
    for i in 0..n { total += i * i; }
    return total;
}
```

compiles to this (shown with `asm -g`, which keeps each function separate instead of inlining it into its caller):

```asm
sum_squares:
    xor eax, eax
    xor edx, edx
    test rdi, rdi
    jle .L1
    nop dword [byte rax+rax+0]
.L3:
    mov rsi, rdx
    imul rsi, rdx
    add rax, rsi
    add rdx, 1
    cmp rdx, rdi
    jl .L3
.L1:
    ret
```

Variables live in registers, the loop is entered only if it will run and then takes one branch per iteration, its head is aligned with a padding `nop`, and no stack frame is needed.

## Language tour

The [tutorial](docs/tutorial.md) and the [language reference](docs/language.md) cover everything; this is the short version.

### Variables and types

```rust
let a = 7;            // immutable, type inferred (i64)
var b: u8 = 250;      // mutable
var c: f32;           // zero-initialized
var buf: [4096]u8 = undefined;   // explicitly left uninitialized
const LIMIT = 1024;   // compile-time constant
type Bytes = []u8;    // type alias
```

| Types | |
| --- | --- |
| `i8 i16 i32 i64`, `u8 u16 u32 u64`, `isize usize` | integers; arithmetic wraps on overflow |
| `f32 f64` | floats |
| `bool` | `true` / `false` |
| `*T` | raw pointer; `*void` converts to and from any pointer |
| `[N]T` | fixed-size array, a value type |
| `[]T` | slice: a pointer and a length |
| `struct` | value type with C-compatible layout |
| `fn(A, B) R` | function pointer |

Literals take the type their context asks for (`let x: u8 = 200;`, `let y: f32 = 1;`); otherwise integers are `i64` and floats `f64`. Character literals such as `'a'` are `u8`; string literals are NUL-terminated `*u8`, or `[]u8` where a slice is wanted. Everything else converts explicitly with `as`.

### Functions and control flow

```rust
fn add(a: i64, b: i64) i64 {
    return a + b;
}

if x > 0 { ... } else if x < 0 { ... } else { ... }
while n != 1 { n = n / 2; }
for i in 0..n { ... }      // 0 to n-1
for i in 1..=n { ... }     // 1 to n
for x in items { ... }     // every element of an array or slice
loop {                     // forever, until break/return
    if done() { break; }
}

match c {
    '+', '-' => { kind = Kind.Sign; }
    ' ', '\n', '\t' => { kind = Kind.Space; }
    else => { kind = Kind.Other; }
}
```

Parameters are immutable. Conditions must be `bool`; `&&` and `||` short-circuit. Operators bind as you would expect: `x & mask == 0` means `(x & mask) == 0`. `match` arms take compile-time constants and never fall through. The entry point is `fn main()` or `fn main(argc: i64, argv: **u8)`, returning nothing, `i64` or `i32`.

### Structs, methods and enums

```rust
struct Point { x: i64, y: i64 }

fn Point.new(x: i64, y: i64) Point { return Point { x: x, y: y }; }
fn Point.shift(self: *Point, dx: i64) { self.x += dx; }

var p = Point.new(1, 2);   // omitted fields in a literal are zero
p.shift(10);               // takes &p automatically
let q = p;                 // structs and arrays copy by value

enum Color { Red, Green = 5, Blue }   // i32 constants: Color.Blue == 6
```

### Slices and bounds checking

```rust
type Bytes = []u8;

fn count(text: Bytes, wanted: u8) i64 {
    var n = 0;
    for c in text {
        if c == wanted { n += 1; }
    }
    return n;
}

fn main() i64 {
    var primes: [6]i64 = [2, 3, 5, 7, 11, 13];
    let middle = primes[1..4];          // a slice: pointer + length, no copy
    println(middle.len, " ", middle[0], " ", middle[2]);   // 3 3 7
    println(count("mississippi", 's'));                    // 4
    assert(middle.len == 3);
    let i = 9;
    println(primes[i]);                 // stops the program: index out of range
    return 0;
}
```

```text
panic: index 9 out of range for length 6 at slices.mg:17
```

Indexing an array or a slice is checked at run time; a constant index that is out of range is a compile error. In the common loop shapes (`for i in 0..N`, `for x in xs`) the compiler proves the index is in range and emits no check at all. Where it cannot, a check costs one compare and a never-taken branch, which can be 20–40% in the very tightest loops. Raw pointers (`p[i]`, `s.ptr[i]`) are never checked, and `--unchecked` removes every check.

### Memory

`alloc` and `free` are backed by Ribbon, an allocator written in Magnesium that checks what it is given:

```rust
fn main() {
    let name: *u8 = alloc(6);
    println("allocated ", heap_block_size(name), " bytes");
    mem_copy(name, "Ribbon", 6);
    name[6] = 0;                        // one byte too many: into the canary after the block
    free(name);                         // the canary is checked here
}
```

```text
allocated 6 bytes
panic: heap: heap corruption: the canary after a 6-byte block in the 16-byte class was overwritten (buffer overflow), found by free
```

It has twelve kinds of bin where glibc's malloc has five (tcache, fast, small, large, unsorted): per-class front caches, partial, full and empty slab lists, a bitmap for the tiniest blocks, unsorted runs, best-fit run bins with coalescing, decommitted runs, retained huge mappings, known-zero memory for `alloc_zeroed`, a quarantine and a condemned bin. All of its metadata lives away from user data. Double and invalid frees, overflows past a block and writes into freed blocks are detected and reported with the size class (exit status 1); `MG_HEAP=strict` checks every byte. This is allocator hardening, not memory safety: pointers stay raw. `heap_stats()`, `heap_check()` and `heap_dump()` show what it is doing; [docs/heap.md](docs/heap.md) explains all of it.

### Pointers and memory

```rust
let xs: *i64 = alloc(n * sizeof(i64));
defer free(xs);            // runs when the scope exits, however it exits

xs[0] = 1;                 // raw pointer indexing: unchecked
*(xs + 1) = 2;             // arithmetic, in units of the element
let first = &arr[0];       // address-of
let view: []i64 = &arr;    // an array converts to a slice (or to *i64)
```

`defer` runs a statement or block at scope exit, in reverse order of declaration, including on `return`, `break` and `continue`.

### Talking to the kernel

There is no C library underneath, so the lowest layer is the system call itself:

```rust
fn main() i64 {
    let msg = "hello, kernel\n";
    if OS_MACOS { syscall(0x2000004, 1, msg, 14); } else { syscall(1, 1, msg, 14); }
    return 0;
}
```

`OS_MACOS` and `OS_LINUX` are compile-time constants, so the branch that does not apply is never compiled in.

## Standard library

`std/core` is loaded automatically; the rest is one `import "std/name";` away. Every module is written in Magnesium on top of raw system calls, and has a reference page under [docs/std/](docs/README.md#standard-library).

| Module | What it gives you |
| --- | --- |
| `std/core` | `print`/`println` support, input, `alloc`/`free`, C-string basics, `exit`, `panic`, raw `sys_*` calls |
| `std/str` | String helpers, number parsing and formatting (correctly rounded), a growable `StrBuf` |
| `std/vec` | Growable arrays: `VecI64`, `Bytes`, and `Vec` for any fixed-size element |
| `std/map` | Hash maps: `MapU64` and `MapStr` |
| `std/hash` | FNV-1a, CRC-32, SHA-256, MD5 |
| `std/encode` | Hex and Base64 |
| `std/fs` | Read and write whole files |
| `std/os` | Arguments and environment, processes, file descriptors, `stat`, directories, signals |
| `std/net` | IPv4 TCP and UDP sockets |
| `std/dns`, `std/url` | Host-name lookup (`/etc/hosts`, then DNS to the servers of `/etc/resolv.conf`); URL parsing and HTTP/1.1 helpers |
| `std/time` | Wall clock, monotonic clock, calendar dates, ISO-8601 |
| `std/path` | `basename`, `dirname`, `join`, `clean` |
| `std/math` | `sin`, `cos`, `exp`, `ln`, `pow` and the rest, within about 1 ulp of a correctly rounded result for most functions |
| `std/bits` | Population count, leading/trailing zeros, rotates, byte swaps |
| `std/complex` | Complex numbers |
| `std/sort` | Quicksort for integers, generic sort with a comparison function |
| `std/rand` | A seedable xorshift generator |

`std/math` is a port of the fdlibm/musl algorithms and keeps their copyright notice in the file.

### Examples

<p align="center">
  <img src="assets/raytracer.png" width="640" alt="Five shiny spheres on a checkered floor, with reflections and soft sky lighting, rendered by examples/raytracer.mg">
  <br><sub>Rendered by <code>examples/raytracer.mg</code>: 260 lines of Magnesium on top of <code>std/math</code>, which implements <code>pow</code> and <code>tan</code> in Magnesium too: no libm anywhere.<br><code>magnesium run examples/raytracer.mg scene.ppm 800 500</code></sub>
</p>

`examples/` has 22 programs, among them: a ray tracer that writes a PPM image (`raytracer.mg`), an HTTP file server (`httpd.mg`), a small curl with DNS lookup, chunked bodies and redirects (`mgcurl.mg`), a minimal client (`httpget.mg`), `sha256sum.mg`, a word-frequency counter (`wordfreq.mg`), `ls.mg` and `cat.mg`, a hex dumper (`hexdump.mg`), a `strings` clone, a Brainfuck interpreter, Conway's Life, a pi-digit spigot, a prime sieve, a bump allocator (`arena.mg`) and a 248-byte program with no runtime at all (`tiny.mg`).

## Tools written in Magnesium

Two larger programs in `apps/` show the language carrying real work, and take the first steps toward a toolchain that builds itself.

### mgdis: a disassembler

`apps/mgdis` is an x86-64 disassembler and binary inspector in about 4,100 lines of Magnesium. It reads the ELF and Mach-O executables the compiler writes (and other x86-64 ELF64 and Mach-O files) and prints an objdump-style listing:

```sh
./magnesium build apps/mgdis/mgdis.mg -o mgdis
./mgdis prog              # disassembly with function labels
./mgdis -h prog           # format, entry point, segments, sections
./mgdis -s prog           # symbol table
./mgdis -l -f main prog   # one function, with source lines (-g builds)
```

```
00000000004005ee <Shape.area>:
; examples/shapes.mg:16
  4005ee:  48 63 07                       movsxd  rax, dword ptr [rdi]
  4005f1:  48 85 c0                       test    rax, rax
  4005f4:  0f 85 13 00 00 00              jne     0x40060d <Shape.area+0x1f>
  4005fa:  f2 0f 10 47 08                 movsd   xmm0, qword ptr [rdi+0x8]
  4005ff:  f2 0f 59 05 69 02 00 00        mulsd   xmm0, qword ptr [rip+0x269]     # 0x400870 (3.141593)
```

The compiler is its own test oracle: `tests/check_mgdis.sh` requires mgdis's output to match the compiler's own listing instruction for instruction, across every test, example, benchmark and app on both targets, including mgdis disassembling itself. Details are in [docs/mgdis.md](docs/mgdis.md).

### mgfmt: a code formatter

`apps/mgfmt` is a Magnesium lexer, parser and formatter in about 3,300 lines of Magnesium. Its parser mirrors the compiler's, down to identical error messages.

```sh
./magnesium build apps/mgfmt/mgfmt.mg -o mgfmt
./mgfmt file.mg            # print the formatted source
./mgfmt -w file.mg         # rewrite in place
./mgfmt --check file.mg    # exit 1 if it would change
```

`tests/check_mgfmt.sh` checks, for every source file in the repository, that formatting is stable, loses no token and no comment, and that the formatted program compiles to a byte-identical executable. Details are in [docs/mgfmt.md](docs/mgfmt.md).

## Working with binary tools

Magnesium executables are ordinary, well-formed Mach-O and ELF files, so disassemblers, debuggers and reverse-engineering tools read them like any other program:

- **Symbols.** Every function and every global variable is a named symbol with its address (and, on ELF, its size and type). Methods are named `Type.method`. The entry stub is `_start` (`start` on macOS).
- **Sections.** Code, string literals, constants, initialized data and zeroed data sit in the conventional sections: `.text`, `.rodata`, `.data`, `.bss` on ELF and `__text`, `__cstring`, `__const`, `__data`, `__bss` on Mach-O.
- **Unwind tables.** Every non-stripped executable carries `.debug_frame`, so debuggers can walk the stack.
- **Familiar calling convention.** Arguments travel in `rdi rsi rdx rcx r8 r9` and `xmm0`-`xmm7`, results in `rax` or `xmm0`, as in the System V convention. Structs, arrays and slices are passed by pointer.
- **Source lines with `-g`.** DWARF line tables and function entries; `-g` also turns inlining off so breakpoints and backtraces match the source. Local variables and types are not described yet.

```sh
objdump -d -M intel prog            # disassembly with function labels and resolved calls
nm -n prog                          # symbol list (readelf -s / otool -l for more)
r2 -A prog                          # then: afl, pdf @ sym.Vec3.dot, axt sym.Vec3.dot, iz
gdb prog                            # break main, break 'Vec3.dot', break prog.mg:12, run, bt
lldb prog                           # b main, breakpoint set -F Vec3.dot, run, bt
```

On macOS, symbol names carry the platform's leading underscore (`_main`). Method names contain a dot, so gdb wants them quoted and lldb wants `-F`. Checked with llvm-objdump, GNU objdump, nm, otool, readelf, dwarfdump, radare2, rizin, gdb and lldb; Ghidra and IDA read the same tables but have not been tried.

## Benchmarks

`make bench` (needs clang and python3) builds each program in `bench/` from Magnesium and from equivalent C at three optimization levels, checks that all outputs match, and reports the best CPU time of five runs.

Measured on an x86-64 Mac (Intel i7-5650U, macOS 12, Apple clang 14). CPU seconds, lower is better:

| Benchmark | What it stresses | Magnesium | C `-O0` | C `-O1` | C `-O2` | Magnesium / C `-O1` | Magnesium / C `-O2` |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `allocs` | `alloc`/`free`/`realloc` mix (Ribbon vs the C library's `malloc`) | 0.66 | 0.98 | 0.86 | 0.83 | 0.77× | 0.79× |
| `bintree` | allocation, pointer chasing | 0.89 | 1.54 | 1.09 | 0.99 | 0.82× | 0.90× |
| `calls` | many small functions | 0.85 | 6.25 | 2.92 | 0.71 | 0.29× | 1.20× |
| `fib` | recursion | 2.07 | 3.02 | 2.14 | 1.45 | 0.97× | 1.43× |
| `hashmap` | open-addressing hash table | 0.57 | 1.34 | 0.61 | 0.44 | 0.93× | 1.31× |
| `interp` | bytecode interpreter (`match`) | 0.51 | 1.09 | 0.55 | 0.41 | 0.93× | 1.24× |
| `mandelbrot` | branchy float loop | 0.75 | 1.45 | 0.73 | 0.71 | 1.03× | 1.05× |
| `matmul` | 900×900 matrix product | 0.79 | 3.64 | 0.92 | 0.61 | 0.86× | 1.30× |
| `nbody` | float math on structs | 3.01 | 7.58 | 2.88 | 2.17 | 1.05× | 1.38× |
| `particles` | struct arrays, float updates | 0.97 | 2.70 | 0.92 | 0.90 | 1.05× | 1.08× |
| `queens` | recursion over global arrays | 1.17 | 1.47 | 0.85 | 0.86 | 1.38× | 1.36× |
| `sieve` | 100 MB byte array | 1.28 | 3.43 | 1.33 | 1.44 | 0.96× | 0.89× |
| `sort` | quicksort and heapsort on integers | 0.84 | 1.40 | 0.72 | 0.67 | 1.17× | 1.25× |
| `strops` | byte and string processing | 1.07 | 2.41 | 0.90 | 0.72 | 1.19× | 1.49× |
| `xorshift` | 64-bit shifts and xors | 2.89 | 10.08 | 2.89 | 2.74 | 1.00× | 1.05× |

Against `clang -O1`, Magnesium is faster on seven of the fourteen, within 5% on four, and 17% to 38% slower on three (`sort`, `strops`, `queens`). It is 1.3 to 7 times faster than unoptimized C on every one. `clang -O2` stays ahead on twelve, by 5% to 49%: it vectorizes, and it splits live ranges where Magnesium keeps a value in one place for its whole life. `allocs`, added with the Ribbon heap, was measured separately and later (same machine): it compares Ribbon in its default mode, with all its checks, against macOS's `malloc`; the counts above are for the other fourteen. These are single runs on one laptop; the ratios move by several percent between runs.

## How it works

```
source.mg -> lexer -> parser -> type checker + IR builder -> optimizer -> register allocator
          -> x86-64 encoder -> Mach-O / ELF writer -> executable
```

| File | Job |
| --- | --- |
| `lex.c`, `parse.c` | Source text to syntax tree |
| `gen.c` | Type checking, bounds-check insertion and elimination, lowering to a three-address IR over virtual registers |
| `back.c` | Inlining, optimization, register allocation, instruction selection |
| `x64.c` | Encodes each instruction into bytes (and into the listing for `magnesium asm`) |
| `dwarf.c` | Unwind tables, and the debug information for `-g` |
| `exe.c` | Lays out code and data, resolves addresses, writes the Mach-O or ELF file with its symbol and section tables |

What the optimizer does: inlining; constant folding and dead-code elimination; store-to-load forwarding, dead-store elimination and common-subexpression elimination with alias analysis; loop-invariant code motion, loop rotation and strength reduction; conditional moves for small branches and jump tables for `match`; division by constants via multiplication; x86 addressing modes and memory operands; graph-colouring register allocation with copy coalescing; shrink-wrapped stack frames, tail calls and cold-code layout. The alias analysis assumes an index stays inside its object, which the bounds checks enforce for arrays and slices. [docs/internals.md](docs/internals.md) walks through all of it.

## How it is tested

```sh
make test     # the test suite
make check    # everything below
```

- **`tests/run.sh`**: 52 programs that must print exact expected output and 87 that must be rejected with a specific error message. Each runnable program is built twice, normally and with `-g`, and both must give the same output; `LINUX=1` also cross-compiles them and runs them in Docker.
- **C references.** The tests aimed at the code generator were validated value for value against equivalent C programs.
- **`tests/check_encoder.sh`**: the instruction encoder is checked against NASM. The compiler's own listing for every test, example, benchmark and app, for both targets, must reassemble into exactly the bytes the compiler emitted.
- **`tests/check_tools.sh`**: built executables are inspected with nm, otool, objdump, dwarfdump, lldb and radare2 (and readelf and gdb in Docker).
- **`tests/check_bounds.sh`**: run-time checks under `--unchecked` and `--no-std`.
- **`tests/check_docs.sh`**, **`check_mgdis.sh`**, **`check_mgfmt.sh`**: the documentation's programs, the disassembler and the formatter, as described above.
- **`tools/fuzz/mgfuzz.py`**: a differential fuzzer. It generates random programs as both Magnesium and C, builds the C with clang as the oracle, and compares outputs across build modes and both targets. A campaign of 21,000 programs against version 0.1 found seven compiler bugs, all fixed and covered by regression tests; 2,050 fresh programs against this version found none. `make fuzz` runs a short batch.

## Limits

- x86-64 only; no ARM backend. Programs are static and cannot link C libraries.
- No generics, closures, or tagged unions yet; enums are plain integers.
- One global namespace: there are no modules or file-private names, so libraries prefix theirs.
- Raw pointers are unchecked, and slices do not own or track the memory they point into. Division by zero and `MIN / -1` trap; a division whose result is unused may be removed.
- The optimizer does not vectorize, and floats that stay alive across a call are kept in memory.
- Debug information covers lines, functions and unwinding, but not variables.
- On macOS, programs call the kernel directly. Apple does not promise that interface stays stable across OS releases (tested on macOS 12), and a few `std/os` calls use documented workarounds there.

## License

Magnesium is released under the [MIT License](LICENSE). `lib/std/math.mg` also carries the notices of the fdlibm code it was ported from; see the end of [LICENSE](LICENSE).
