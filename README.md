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
import "std/vec";

struct Vec2 { x: f64, y: f64 }

fn Vec2.length(self: *Vec2) f64 {
    return sqrt(self.x * self.x + self.y * self.y);
}

fn largest[T](items: []T) T {
    var best = items[0];
    for x in items {
        if x > best { best = x; }
    }
    return best;
}

fn main() {
    var points: [3]Vec2 = [Vec2 { x: 3.0, y: 4.0 }, Vec2 { x: 6.0, y: 8.0 }, Vec2 { x: 5.0, y: 12.0 }];
    var lengths: Vec[f64];
    for i in 0..3 { lengths.push(points[i].length()); }
    printfln("longest of {}: {:.1}", lengths.len(), largest(lengths.items()));
    var counts = [3, 9, 4];
    printfln("largest count: {}", largest(&counts));
}
```

```text
longest of 3: 13.0
largest count: 9
```

The Magnesium compiler turns source code directly into x86-64 or ARM64 machine code and writes the executable file itself. Nothing else is in the pipeline: a Magnesium program talks to the operating system kernel through raw system calls, with no C library underneath. The runtime, the standard library, a disassembler, a code formatter and a language server are all written in Magnesium.

## At a glance

| | |
| --- | --- |
| **Own backend** | Its own optimizer, loop vectorizer, register allocator, x86-64 and ARM64 instruction encoders and inline assemblers, and Mach-O and ELF writers. The compiler is about 28,000 lines of C with no dependencies. |
| **Fast code** | Faster than `clang -O1` on 10 of 20 benchmarks and level with it on 7 more; 1.3 to 13 times faster than unoptimized C on all of them; loops over arrays are vectorized (SSE2, NEON). |
| **Two architectures** | x86-64 and ARM64 (AArch64), on Linux and macOS. The ARM64 back end passes the whole test suite as Linux programs under QEMU; its executables for Apple silicon are signed and pass Apple's tools, but have not yet run on Apple hardware. |
| **Modern conveniences** | Enums with payloads and exhaustive `match` with nested patterns, tuples and closures, traits with operator overloading and trait objects, generics with bounds, modules with private names, `printf`-style formatting checked at compile time, `try` with `Option` and `Result`, and up to 20 errors per compile with "did you mean" suggestions. |
| **Down to the metal** | Inline assembly for x86-64 and ARM64, assembled by the compiler's own encoders and cross-checked against NASM and clang; unions, packed structs, `align(N)` and volatile loads and stores, laid out exactly like C. |
| **Safe by default, raw when you ask** | Arrays and slices are bounds-checked with clear panic messages; raw pointers and `--unchecked` are there when you want none of it. |
| **A hardened heap** | Its own allocator, Ribbon: 272 size classes, twelve kinds of bin (glibc has five), no header in front of any block, canaries, a poisoned quarantine, encoded free lists and guard pages, so double frees, invalid frees, overflows and writes after free are reported instead of corrupting memory. |
| **Small executables** | Hello world is under 9 KB on x86-64 with its symbol table; the smallest program is 248 bytes. |
| **Cross-compiles** | Any host builds for all four targets (x86-64 or ARM64, Linux or macOS) with `--arch` and `--target`. |
| **Tool-friendly** | Executables carry named symbols, standard sections and unwind tables, and `-g` adds source lines, so objdump, radare2, gdb and lldb read them like any other program. |
| **A real library** | 20 modules written in Magnesium: strings, formatting, typed collections (`Vec[T]`, `Map[K, V]`), `Option` and `Result`, sorting, hashing, files, processes, TCP networking, DNS, URLs, time, and a full math library with no libm underneath. |
| **You can see everything** | `magnesium asm` prints exactly the instructions that will run, and the [browser playground](https://accuratelyzvicxyle.github.io/magnesium/) shows them for every line as you type. |
| **Editor support** | A language server written in Magnesium (errors as you type, completion, go to definition, hover, rename, formatting) for VS Code, Neovim, Vim, Helix and Emacs. |

## Quick start

### Try it in your browser

**[The Magnesium playground](https://accuratelyzvicxyle.github.io/magnesium/)**: type a program and watch the x86-64 instructions for every line and every byte of the Linux or macOS executable change as you type. The compiler runs in the page, compiled to WebAssembly; programs can be downloaded and shared as links. See [docs/playground.md](docs/playground.md).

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
| `--arch x86_64\|aarch64` | Processor to build for (default: `x86_64`). `aarch64`: Linux on 64-bit ARM (tested under emulation), and Apple silicon with `--target macos` (untested on hardware); see [docs/aarch64.md](docs/aarch64.md) |
| `-g` | Add debug information: source files and line numbers for gdb, lldb and objdump |
| `--unchecked` | Remove run-time bounds checks on arrays and slices (`assert` still runs) |
| `--strip` | Leave out the symbol table, unwind tables and debug information |
| `--no-vectorize` | Do not turn loops over arrays into SIMD code (for comparison and debugging; the output of a program never depends on it) |
| `--no-std` | Leave out the runtime entirely; see `examples/tiny.mg`, which with `--strip` builds into a 248-byte Linux executable |

## Documentation

| | |
| --- | --- |
| [Tutorial](docs/tutorial.md) | From installing to real programs: structs and methods, pointers and memory, files, command-line arguments, system calls, debugging with `-g`, reading the assembly, cross-compiling. Every example is a complete program. |
| [Language reference](docs/language.md) | Every rule: types, operators and their exact semantics, conversions, `defer` and `match`, compile-time constants, built-ins, what traps and what is undefined, imports, and the grammar. |
| [Standard library](docs/README.md#standard-library) | One page per module. |
| [The heap](docs/heap.md) | Ribbon, the allocator: size classes, the twelve kinds of bin, metadata, hardening and what it does not catch, modes, page sizes, introspection, costs. |
| [Internals](docs/internals.md) | How the compiler works: the IR, the optimization passes, register allocation, the calling convention, instruction encoding, the Mach-O and ELF files it writes, DWARF, and the `_start` stub. |
| [FAQ](docs/faq.md) | Why no LLVM, speed compared with C, what is missing, platform support, debugging and inspecting executables. |
| [Playground](docs/playground.md) | The compiler in the browser: using the playground, building and testing it, how it works. |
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
| `enum` with payloads | a tagged union: one of several variants, each with its own data |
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

Parameters are immutable. Conditions must be `bool`; `&&` and `||` short-circuit. Operators bind as you would expect: `x & mask == 0` means `(x & mask) == 0`. `match` arms never fall through; on integers they take compile-time constants (and `if` guards). The entry point is `fn main()` or `fn main(argc: i64, argv: **u8)`, returning nothing, `i64` or `i32`.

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

### Enums with payloads

```rust
import "std/option";                              // Option[T] and Result[T, E]

enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }

fn Shape.area(self: Shape) f64 {
    match self {                                  // must handle every variant
        Shape.Circle(r) if r < 0.0 => { return 0.0; }
        Shape.Circle(r) => { return 3.14159 * r * r; }
        Shape.Rect { w, h } => { return w * h; }
        Shape.Empty => { return 0.0; }
    }
}

fn first_word(s: []u8) Option[[]u8] { ... }
fn shout(s: []u8) Option[[]u8] {
    let w = try first_word(s);                    // returns None if first_word did
    return Option.Some(w);
}
if shape is Shape.Circle(r) && r > 1.0 { ... }    // a test with bindings
```

Sum types have C's tagged-union layout (a one-byte tag, then the payload), work with generics (`Option[T]`), methods and modules, and `match` on them is checked for exhaustiveness down into nested patterns (`Some(Shape.Empty)`), with an error that lists what is missing. Matching through a pointer binds pointers into the payload, to change it in place.

### Slices and bounds checking

<!-- check: name=slices.mg exit=1 -->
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
3 3 7
4
panic: index 9 out of range for length 6 at slices.mg:18
```

Indexing an array or a slice is checked at run time; a constant index that is out of range is a compile error. In the common loop shapes (`for i in 0..N`, `for x in xs`) the compiler proves the index is in range and emits no check at all. Where it cannot, a check costs one compare and a never-taken branch, which can be 20–40% in the very tightest loops. Raw pointers (`p[i]`, `s.ptr[i]`) are never checked, and `--unchecked` removes every check.

### Memory

`alloc` and `free` are backed by Ribbon, an allocator written in Magnesium that checks what it is given:

<!-- check: exit=1 -->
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

It has twelve kinds of bin where glibc's malloc has five (tcache, fast, small, large, unsorted): per-class front caches, partial, full and empty slab lists, a bitmap for the tiniest blocks, unsorted runs, best-fit run bins with coalescing, decommitted runs, retained huge mappings, known-zero memory for `alloc_zeroed`, a quarantine and a condemned bin. All of its metadata lives away from user data. Double and invalid frees, overflows past a block and writes into freed blocks are detected and reported with the size class (exit status 1); `MG_HEAP=strict` checks every byte. This is allocator hardening, not memory safety: pointers stay raw. It works with the kernel's page size (4 KiB, or the 16 KiB and 64 KiB of some ARM systems) and checks that everything it asks of the kernel is whole pages. `heap_stats()`, `heap_check()` and `heap_dump()` show what it is doing; [docs/heap.md](docs/heap.md) explains all of it.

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

### Formatted output and errors

```rust
printfln("{:<8}|{:>6}|{:08.3}|{:#x}", name, count, ratio, flags);   // {} placeholders, checked at compile time
let n = format(&buf, "{}:{}", host, port);                         // into a buffer, a StrBuf, or your own sink

fn open_config(path: *u8) i64 {
    let fd = try os_open_read(path);    // a negative errno is returned to the caller right here
    errdefer os_close(fd);              // runs only when a later `try` fails
    try os_read(fd, &header[0], 16);
    return fd;
}
```

`try` passes a failure on: a negative integer, `false` or `null`, whichever the operand's type uses, or the `None` / `Err` of an [`Option` or `Result`](docs/std/option.md); `try f() else VALUE` returns something else instead. The compiler reports up to 20 errors per run, with "did you mean" suggestions for misspelled names, and `magnesium check` does that without building.

### Generics and modules

```rust
import "std/map" as maps;                 // reach std/map's names as maps.x

fn max[T](a: T, b: T) T { if a > b { return a; } return b; }

struct Pair[A, B] { first: A, second: B }
fn Pair[A, B].swap(self: *Pair[A, B]) Pair[B, A] { return Pair[B, A] { first: self.second, second: self.first }; }

priv fn helper() i64 { return max(3, 9); }  // private to this file; max[i64] is inferred

var counts: maps.StrMap[i64];             // a typed hash map from text to i64
```

Generics use square brackets and are compiled once per set of type arguments (symbols such as `max[i64]` and `Pair[i64,f64].swap`), checked at each use, with notes that show the chain of instantiations when something does not fit. `import "x" as m;` and `priv` give files their own names; a plain `import` still shares a file's names with the whole program, as it always has.

### Tuples and closures

```rust
fn divmod(a: i64, b: i64) (i64, i64) { return (a / b, a % b); }   // several results
let (q, r) = divmod(17, 5);                       // destructuring; `_` skips, patterns nest
(lo, hi) = (hi, lo);                              // swap
match (x, opt) { (0, None) => { ... } (_, Some(v)) => { ... } _ => { ... } }

let k = 10;
let add_k = |x: i64| x + k;                       // a closure: captures a copy of k
v.sort(|a, b| a.age > b.age);                     // parameter types from Vec[T].sort
let doubled = opt.map(|x| x * 2);                 // Option[i64] -> Option[i64]
fn make_adder(n: i64) |i64| i64 { return |x| x + n; }   // returning closures is safe
fn count(n: i64) i64 { fn walk(i: i64) i64 { ... walk(i + 1) ... } return walk(0); }   // local functions recurse
```

Tuples are laid out like C structs of their elements and passed like structs. A closure is a 64-byte value: the code address and up to 56 bytes of captured copies, so it never points into a dead stack frame and never needs freeing; it is called with its own address as a hidden last argument, which a plain function ignores, so every `fn(A) R` converts to the closure type `|A| R` for free. A closure that captures nothing is a plain function.

### Traits

```rust
trait Shape {
    fn area(self: *Self) f64;
    fn name(self: *Self) *u8 { return "shape"; }   // a default
}

struct Circle { r: f64 }
impl Shape for Circle { fn area(self: *Circle) f64 { return 3.0 * self.r * self.r; } }

struct V2 { x: f64, y: f64 }
impl Add for V2 { fn add(self: V2, o: V2) V2 { return V2 { x: self.x + o.x, y: self.y + o.y }; } }
impl Eq for V2 {}                                    // derived: field by field
impl Display for V2 {}                               // derived: `V2 { x: 1, y: 2 }`

fn largest[T: Ord](xs: []T) T {                      // a bound, checked here and at each call
    var best = xs[0];
    for x in xs { if x > best { best = x; } }
    return best;
}

fn main() {
    var c = Circle { r: 2.0 };
    let s: *dyn Shape = &c;                          // a trait object: pointer + vtable
    println(s.name(), " ", s.area(), " ", largest(&[3, 9, 4]));
    let v = V2 { x: 1.0, y: 2.0 } + V2 { x: 0.5, y: 0.5 };
    println(v, " ", v == V2 { x: 1.5, y: 2.5 });
}
```

A trait lists functions; an `impl` gives a type those functions as methods (or derives std's `Eq`, `Ord`, `Hash` and `Display` from the fields). Bounds such as `T: Ord` are checked at each use and once at the generic's definition; operators and `println` on structs and enums with payloads go through std's traits; `*dyn Shape` calls through a vtable (named `Circle.vtable.Shape` in the executable). All of it compiles to ordinary calls and data: no runtime type information, no allocation.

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

### Low-level data and inline assembly

```rust
packed struct Header { kind: u8, length: u16, sequence: u32 }   // 7 bytes, no padding
union Bits { f: f64, u: u64 }                                   // one value, two views
align(64) var ring: [4096]u8;                                   // on a cache-line boundary

fn cycles() u64 {
    var lo: u64;
    var hi: u64;
    asm x86_64 (out(rax) lo, out(rdx) hi) { "rdtsc" }
    asm aarch64 (out(reg) lo) { "mrs {lo}, cntvct_el0" }
    return hi << 32 | lo;
}

fn atomic_add(p: *i64, v: i64) {
    asm x86_64 (in(reg) p, in(reg) v) { "lock add [{p}], {v}" }
    asm aarch64 (in(reg) p, in(reg) v) { "stadd {v}, [{p}]" }
}
```

Unions, packed structs and `align(N)` lay data out exactly as C does. An `asm` block names its processor, binds values to registers (`in`, `out`, `inout`, fixed registers or ones the compiler picks), declares what it destroys, and is assembled by the compiler itself into the same instruction stream, listing and debug information as everything else; the optimizer never deletes or moves it. `volatile_load` and `volatile_store` are single accesses the optimizer leaves alone.

## Standard library

`std/core` is loaded automatically; the rest is one `import "std/name";` away. Every module is written in Magnesium on top of raw system calls, and has a reference page under [docs/std/](docs/README.md#standard-library).

| Module | What it gives you |
| --- | --- |
| `std/core` | `print`/`println` support, input, `alloc`/`free`, C-string basics, `exit`, `panic`, raw `sys_*` calls; the runtime of `printf` and `format` (`std/fmt`) |
| `std/str` | String helpers, number parsing and formatting (correctly rounded), a growable `StrBuf` |
| `std/option` | `Option[T]` and `Result[T, E]`, with `unwrap`, `map`, `ok_or`, ... (and `try` on them); `==`, `<` and printing when their payloads have them |
| `std/vec` | Growable arrays: the typed `Vec[T]`, and `VecI64`, `Bytes` and the `*void`-based `Vec` |
| `std/map` | Hash maps: the typed `Map[K, V]` (keys: scalars, or any type with `Eq` and `Hash`) and `StrMap[V]`, and `MapU64` and `MapStr` |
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
| `std/sort` | Quicksort for integers, `sort_slice[T]` (a stable merge sort of any slice), `sort_ord` for types with `Ord`, sort with a comparison function |
| `std/rand` | A seedable xorshift generator |

`std/math` is a port of the fdlibm/musl algorithms and keeps their copyright notice in the file.

### Examples

<p align="center">
  <img src="assets/raytracer.png" width="640" alt="Five shiny spheres on a checkered floor, with reflections and soft sky lighting, rendered by examples/raytracer.mg">
  <br><sub>Rendered by <code>examples/raytracer.mg</code>: 260 lines of Magnesium on top of <code>std/math</code>, which implements <code>pow</code> and <code>tan</code> in Magnesium too: no libm anywhere.<br><code>magnesium run examples/raytracer.mg scene.ppm 800 500</code></sub>
</p>

`examples/` has 22 programs, among them: a ray tracer that writes a PPM image (`raytracer.mg`), an HTTP file server (`httpd.mg`), a small curl with DNS lookup, chunked bodies and redirects (`mgcurl.mg`), a minimal client (`httpget.mg`), `sha256sum.mg`, a word-frequency counter (`wordfreq.mg`), `ls.mg` and `cat.mg`, a hex dumper (`hexdump.mg`), a `strings` clone, a Brainfuck interpreter, Conway's Life, a pi-digit spigot, a prime sieve, a bump allocator (`arena.mg`) and a 248-byte program with no runtime at all (`tiny.mg`).

## Tools written in Magnesium

Three larger programs in `apps/` show the language carrying real work, and take the first steps toward a toolchain that builds itself.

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

### mglsp: a language server

`apps/mglsp` is a Language Server Protocol server in about 5,500 lines of Magnesium, built on mgfmt's syntax tree. Editors get the compiler's errors as you type (for unsaved text too), go to definition, hover with signatures and doc comments, completion (fields and methods after `.`, enum members, names in scope), signature help, an outline, workspace symbols, references, rename and formatting. A parser that never gives up keeps all of it working on half-typed code.

```sh
./magnesium build apps/mglsp/mglsp.mg -o mglsp   # then point the editor at ./mglsp
```

Setup for VS Code (`editors/vscode`), Neovim, Vim and others is in [docs/mglsp.md](docs/mglsp.md). `tests/check_lsp.sh` drives the server with scripted editor sessions: exact answers for every feature on real repository files, UTF-16 positions, broken code, and a fuzz run of random edits, also with the strict heap.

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

Measured on an x86-64 Mac (Intel i7-5650U, macOS 12, Apple clang 14) with `MGCOMPARE=--no-vectorize python3 bench/run.py`: "without vectorizer" is the same compiler with `--no-vectorize`, timed in alternation with the default build. CPU seconds, best of five, lower is better:

| Benchmark | What it stresses | Magnesium | without vectorizer | C `-O0` | C `-O1` | C `-O2` | Magnesium / C `-O1` | Magnesium / C `-O2` |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `allocs` | `alloc`/`free`/`realloc` mix (Ribbon vs the C library's `malloc`) | 0.63 | 0.64 | 0.93 | 0.80 | 0.79 | 0.79× | 0.80× |
| `arraysum` | summing an `i64` array (a vectorized reduction) | 0.69 | 1.73 | 9.21 | 1.74 | 0.73 | 0.40× | 0.95× |
| `axpy` | `y = a*x + y` over `f64` arrays | 0.73 | 1.20 | 5.16 | 1.11 | 0.67 | 0.66× | 1.09× |
| `bintree` | allocation, pointer chasing | 0.68 | 0.71 | 1.21 | 0.84 | 0.78 | 0.81× | 0.87× |
| `calls` | many small functions | 0.65 | 0.65 | 4.67 | 2.09 | 0.49 | 0.31× | 1.31× |
| `dot` | `i32` dot product (wrapping sum) | 0.82 | 1.71 | 4.94 | 0.96 | 0.33 | 0.85× | 2.48× |
| `fib` | recursion | 1.44 | 1.45 | 2.00 | 1.50 | 0.99 | 0.96× | 1.46× |
| `hashmap` | open-addressing hash table | 0.40 | 0.40 | 0.95 | 0.46 | 0.31 | 0.87× | 1.32× |
| `image` | 8-bit image blends, inversion, clamping, checksum | 0.74 | 2.08 | 8.55 | 1.83 | 0.29 | 0.40× | 2.57× |
| `interp` | bytecode interpreter (`match`) | 0.40 | 0.40 | 0.79 | 0.42 | 0.30 | 0.95× | 1.33× |
| `mandelbrot` | branchy float loop | 0.51 | 0.51 | 1.05 | 0.53 | 0.50 | 0.96× | 1.01× |
| `mapf32` | an element-wise `f32` formula | 0.88 | 2.47 | 7.40 | 1.93 | 0.54 | 0.46× | 1.64× |
| `matmul` | 900×900 matrix product | 0.43 | 0.61 | 2.26 | 0.59 | 0.42 | 0.73× | 1.03× |
| `nbody` | float math on structs | 1.94 | 1.94 | 5.19 | 1.94 | 1.46 | 1.00× | 1.33× |
| `particles` | struct arrays, float updates | 0.65 | 0.65 | 1.65 | 0.57 | 0.56 | 1.14× | 1.16× |
| `queens` | recursion over global arrays | 0.71 | 0.71 | 0.94 | 0.55 | 0.54 | 1.29× | 1.30× |
| `sieve` | 100 MB byte array | 1.17 | 1.16 | 2.17 | 1.16 | 1.15 | 1.01× | 1.02× |
| `sort` | quicksort and heapsort on integers | 0.46 | 0.45 | 0.87 | 0.46 | 0.45 | 1.00× | 1.02× |
| `strops` | byte and string processing | 0.68 | 0.68 | 1.66 | 0.62 | 0.51 | 1.10× | 1.33× |
| `xorshift` | 64-bit shifts and xors | 2.03 | 2.03 | 7.10 | 2.12 | 1.93 | 0.96× | 1.05× |

The vectorizer makes the loops over arrays 1.4 to 2.8 times faster: `arraysum` 2.5×, `image` 2.8×, `mapf32` 2.8×, `dot` 2.1×, `axpy` 1.6×, `matmul` 1.4×; `arraysum` now runs as fast as `clang -O2`, and `matmul` is level with it. Where it changes nothing in the hot code the two Magnesium columns agree within the noise (it also vectorizes the heap's page-table fills, which every program that allocates uses, without a measurable effect). `clang -O2` stays well ahead on `dot` (a faster 32-bit multiply and more accumulators), `image` (it vectorizes the clamp, which Magnesium's if-conversion leaves as a branch when both bounds are constants) and `mapf32`, and on the programs it unrolls or where it splits live ranges where Magnesium keeps a value in one place for its whole life. Against `clang -O1`, Magnesium is faster on ten of the twenty, within 5% on seven and slower on three. `allocs` compares Ribbon in its default mode, with all its checks, against macOS's `malloc`. These are single runs on a laptop that was also running a desktop session; the ratios move by several percent between runs, and the absolute times by more.

## How it works

```
source.mg -> lexer -> parser -> type checker + IR builder -> optimizer -> register allocator
          -> x86-64 encoder -> Mach-O / ELF writer -> executable
```

| File | Job |
| --- | --- |
| `lex.c`, `parse.c` | Source text to syntax tree |
| `gen.c` | Type checking, bounds-check insertion and elimination, lowering to a three-address IR over virtual registers |
| `back.c`, `opt.c`, `vectorize.c`, `regalloc.c` | The machine-independent back end: inlining, optimization, vectorization, register allocation, frames |
| `x86_64.c` | The x86-64 target: calling convention and instruction selection (`target.h` is the interface a target implements) |
| `x64.c` | Encodes each instruction into bytes (and into the listing for `magnesium asm`) |
| `dwarf.c` | Unwind tables, and the debug information for `-g` |
| `exe.c` | Lays out code and data, resolves addresses, writes the Mach-O or ELF file with its symbol and section tables |

What the optimizer does: inlining; constant folding and dead-code elimination; store-to-load forwarding, dead-store elimination and common-subexpression elimination with alias analysis; loop-invariant code motion, loop rotation and strength reduction; conditional moves for small branches and jump tables for `match`; automatic vectorization of loops over arrays (SSE2 on x86-64, NEON on AArch64), with run-time checks that fall back to the unchanged loop; division by constants via multiplication; x86 addressing modes and memory operands; graph-colouring register allocation with copy coalescing; shrink-wrapped stack frames, tail calls and cold-code layout. The alias analysis assumes an index stays inside its object, which the bounds checks enforce for arrays and slices. [docs/internals.md](docs/internals.md) walks through all of it.

## How it is tested

```sh
make test     # the test suite
make check    # everything below
```

- **`tests/run.sh`**: 124 programs that must print exact expected output and 388 that must be rejected with a specific error message (20 of them compared with the complete multi-error report). Each runnable program is built twice, normally and with `-g`, and both must give the same output; `LINUX=1` also cross-compiles them and runs them in Docker, and `ARCH=aarch64` builds them all for ARM64 Linux and runs them under QEMU.
- **C references.** The tests aimed at the code generator were validated value for value against equivalent C programs; the vectorizer's tests are compared with C versions in `tests/ref/`.
- **`tests/check_encoder.sh`**: the instruction encoder is checked against NASM. The compiler's own listing for every test, example, benchmark and app, for both targets, must reassemble into exactly the bytes the compiler emitted.
- **`tests/check_a64_encoder.sh`** and **`check_a64_listing.sh`**: the ARM64 encoder is checked against clang's assembler (348,522 instructions), and the ARM64 listing of every test, example and benchmark must reassemble into the bytes the compiler emitted.
- **`tests/check_asm_forms.sh`**: the inline assemblers are checked the same way: about 11,800 x86-64 and 3,000 ARM64 instructions of every form they accept must come out of NASM and clang byte for byte the same, assembled both from the compiler's listing and from the text as the programmer wrote it. **`check_layout.sh`** compares unions, packed structs and aligned types with C compiled by clang, and **`check_volatile.sh`** checks in the optimized code that volatile accesses and asm blocks are never removed, merged or moved. `tools/fuzz/asmfuzz.py` throws random asm blocks with fixed and compiler-chosen registers, clobbers and many live values at the register allocator.
- **`tests/check_layout.sh`**, **`check_volatile.sh`** and **`check_heap_pages.sh`**: struct, union, packed and aligned layouts compared with clang's; volatile accesses checked in the final IR of both targets (with controls that show the optimizations fire on ordinary accesses); every heap test run again with simulated 16 KiB and 64 KiB kernel pages.
- **`tests/check_tools.sh`**: built executables are inspected with nm, otool, objdump, dwarfdump, lldb and radare2 (and readelf and gdb in Docker).
- **`tests/check_bounds.sh`**: run-time checks under `--unchecked` and `--no-std`.
- **`tests/check_docs.sh`**, **`check_mgdis.sh`**, **`check_mgfmt.sh`**, **`check_lsp.sh`**: the documentation's programs, the disassembler, the formatter and the language server, as described above.
- **`tools/fuzz/mgfuzz.py`**: a differential fuzzer. It generates random programs as both Magnesium and C, builds the C with clang as the oracle, and compares outputs across build modes and both targets. A campaign of 21,000 programs against version 0.1 found seven compiler bugs, all fixed and covered by regression tests; 2,050 fresh programs against 0.2 found none. `make fuzz` runs a short batch.
- **`tools/fuzz/vecfuzz.py`**: random loops built with and without the vectorizer must agree (300 programs on x86-64 and 60 on ARM64, with thousands of vectorized loops).
- **`tools/fuzz/asmfuzz.py`**: random inline-assembly blocks with many operands under register pressure, on both architectures; removing a single register-allocator constraint makes it fail.
- **`playground/test/run.mjs`**: the compiler built to WebAssembly must produce byte-identical executables and identical error messages for every test and example, for both operating systems, normally and with `-g`.

## Limits

- ARM64 is new. Its Linux executables pass the whole test suite under QEMU, but nothing has run on ARM hardware yet, and the executables for Apple silicon have only been checked with Apple's tools on an Intel Mac. The heap's handling of 16 KiB and 64 KiB pages has been tested only by simulating them on 4 KiB kernels. A single ARM64 function larger than 1 MiB of code cannot be compiled.
- Programs cannot link C libraries. (On Apple silicon the executable names libSystem, because macOS requires that, but calls nothing in it.)
- Closures capture by value, at most 56 bytes, and cannot hold other closures (capture pointers instead); tuples cannot be printed or ordered. Inline assembly covers a checked subset of each instruction set (no AVX, SVE or x87), cannot call functions or leave its block, and its stack pointer changes are not described in the unwind tables. Generics with bounds (`T: Ord`) are checked at their definition and at each use, others only per instantiation; traits are not generic and have no associated types.
- The standard library is imported into one shared namespace (so its modules prefix their names); programs can use `import "x" as m;` and `priv` for their own modules.
- Raw pointers are unchecked, and slices do not own or track the memory they point into. Division by zero and `MIN / -1` trap; a division whose result is unused may be removed.
- The vectorizer handles loops with one element size and integer or element-wise float work; it leaves floating-point sums alone (reordering them would change the result), and floats that stay alive across a call are kept in memory.
- Debug information covers lines, functions and unwinding, but not variables.
- On macOS, programs call the kernel directly. Apple does not promise that interface stays stable across OS releases (tested on macOS 12), and a few `std/os` calls use documented workarounds there.

## License

Magnesium is released under the [MIT License](LICENSE). `lib/std/math.mg` also carries the notices of the fdlibm code it was ported from; see the end of [LICENSE](LICENSE).
