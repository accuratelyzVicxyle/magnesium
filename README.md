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
  <a href="#what-the-compiler-produces">Generated code</a> ·
  <a href="#language-tour">Language tour</a> ·
  <a href="#working-with-binary-tools">Binary tools</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#how-it-works">Internals</a>
</p>

---

```rust
struct Vec2 { x: f64, y: f64 }

fn Vec2.length(self: *Vec2) f64 {
    return sqrt(self.x * self.x + self.y * self.y);
}

fn main() {
    let v = Vec2 { x: 3.0, y: 4.0 };
    println("length = ", v.length());
}
```

The Magnesium compiler turns source code directly into x86-64 machine code and writes the executable file itself. Nothing else is in the pipeline: a Magnesium program is a static executable that talks to the operating system kernel through raw system calls. Even the runtime (printing, memory allocation, input) is written in Magnesium.

## At a glance

| | |
| --- | --- |
| **Own backend** | Its own optimizer, instruction encoder, and Mach-O and ELF writers. The compiler is about 6,900 lines of C with no dependencies. |
| **Tiny executables** | Hello world is under 6 KB with its symbol table. The smallest program is 248 bytes. |
| **Fast code** | Within 15% of `clang -O1` on every benchmark, and 1.3 to 3.5 times faster than unoptimized C. |
| **Cross-compiles** | macOS builds Linux executables and Linux builds macOS ones, with one flag. |
| **Tool-friendly** | Executables carry named symbols and standard sections, and `-g` adds source line information, so objdump, radare2, gdb and lldb read them like any other program. |
| **You can see everything** | `magnesium asm` prints exactly the instructions that will run. |

## Quick start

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

### Commands

| Command | Effect |
| --- | --- |
| `magnesium build file.mg [-o out]` | Compile to a native executable |
| `magnesium run file.mg [args...]` | Compile, run, and return the program's exit code |
| `magnesium asm file.mg` | Print the generated code as assembly |

| Option | Effect |
| --- | --- |
| `--target macos\|linux` | Operating system to build for (default: the one you are on) |
| `-g` | Add debug information: source files and line numbers for gdb, lldb and objdump |
| `--strip` | Leave out the symbol table |
| `--no-std` | Leave out the runtime entirely; see `examples/tiny.mg`, which with `--strip` builds into a 248-byte Linux executable |

## What the compiler produces

`magnesium asm` shows exactly what will run. This function:

```rust
fn sum_squares(n: i64) i64 {
    var total = 0;
    for i in 0..n { total += i * i; }
    return total;
}
```

compiles to:

```asm
sum_squares:
    xor eax, eax
    xor esi, esi
    jmp .L2
.L3:
    mov rdx, rsi
    imul rdx, rsi
    add rax, rdx
    add rsi, 1
.L2:
    cmp rsi, rdi
    jl .L3
    ret
```

Variables live in registers, the loop test sits at the bottom so each iteration takes one branch, and no stack frame is needed.

## Language tour

### Variables and types

```rust
let a = 7;            // immutable, type inferred (i64)
var b: u8 = 250;      // mutable
var c: f32;           // zero-initialized
var buf: [4096]u8 = undefined;   // explicitly left uninitialized
const LIMIT = 1024;   // compile-time constant
```

| Types | |
| --- | --- |
| `i8 i16 i32 i64`, `u8 u16 u32 u64`, `isize usize` | integers; arithmetic wraps on overflow |
| `f32 f64` | floats |
| `bool` | `true` / `false` |
| `*T` | pointer; `*void` converts to and from any pointer |
| `[N]T` | fixed-size array, a value type |
| `struct` | value type with C-compatible layout |
| `fn(A, B) R` | function pointer |

Literals take the type their context asks for (`let x: u8 = 200;`, `let y: f32 = 1;`); otherwise integers are `i64` and floats `f64`. Character literals such as `'a'` are `u8`; string literals are NUL-terminated `*u8`. Everything else converts explicitly with `as`:

```rust
let ratio = count as f64 / total as f64;
let low = big as u8;                  // truncates
let addr = ptr as u64;                // pointer <-> integer
```

### Functions and control flow

```rust
fn add(a: i64, b: i64) i64 {
    return a + b;
}

if x > 0 { ... } else if x < 0 { ... } else { ... }
while n != 1 { n = n / 2; }
for i in 0..n { ... }     // i runs from 0 to n-1
loop {                    // forever, until break/return
    if done() { break; }
}
```

`match` picks one arm by value. Arms take one or more compile-time constants (numbers, characters, enum members), there is no fall-through, and `else` catches the rest:

```rust
match c {
    '+', '-' => { kind = Kind.Sign; }
    ' ', '\n', '\t' => { kind = Kind.Space; }
    else => { kind = Kind.Other; }
}
```

Parameters are immutable. Conditions must be `bool`; `&&` and `||` short-circuit. Operators bind as you would expect: `x & mask == 0` means `(x & mask) == 0`. The entry point is `fn main()` or `fn main(argc: i64, argv: **u8)`, returning nothing or an integer exit code.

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

Field access reaches through pointers (`ptr.field`). A struct literal directly inside an `if`/`while`/`for` header needs parentheses.

### Pointers and memory

```rust
let xs: *i64 = alloc(n * sizeof(i64));
defer free(xs);            // runs when the scope exits, however it exits

xs[0] = 1;                 // indexing
*(xs + 1) = 2;             // arithmetic, in units of the element
let first = &arr[0];       // address-of
let view: *i64 = &arr;     // *[N]T converts to *T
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

### Built into the compiler

| | |
| --- | --- |
| `print(a, b, ...)`, `println(...)` | print any mix of strings, integers, floats, booleans and pointers |
| `syscall(number, args...)` | raw system call with up to six arguments; errors return as negative numbers |
| `sqrt(x)` | square root, one instruction |
| `mem_copy(dst, src, n)`, `mem_fill(dst, byte, n)` | block copy and fill (`rep movsb` / `rep stosb`) |
| `sizeof(T)` | size of a type in bytes |
| `OS_MACOS`, `OS_LINUX` | compile-time booleans; an `if` on them costs nothing at run time |

### Standard library

`lib/std/core.mg` is loaded automatically. Other modules are included with `import "std/math";`; import paths resolve relative to the importing file, then to `lib/`.

| Module | Contents |
| --- | --- |
| `std/core` | `print_int`, `print_fixed(x, digits)`, `flush`, `eprint`; `read_byte`, `read_line`; `alloc`, `alloc_zeroed`, `realloc`, `free`; `strlen`, `str_eq`, `mem_eq`, `parse_int`; `exit`, `panic`; `sys_read`, `sys_write`, `sys_open`, `sys_close`, `sys_mmap`, `sys_munmap` |
| `std/math` | `PI`, `abs`, `min`, `max`, `fabs`, `fmin`, `fmax`, `floor`, `ceil`, `trunc`, `powi`, `gcd` |
| `std/fs` | `read_file(path, &len)`, `write_file(path, data, len)`, `read_fd(fd, &len)` |
| `std/sort` | `sort_i64(xs, n)`; `sort_by(base, n, size, less)` for any element type |
| `std/rand` | `Rng.new(seed)`, `rng.next()`, `rng.below(n)`, `rng.float()`: a reproducible xorshift generator |

Output is buffered and flushed at exit, before input is read, and by `flush()`.

### Examples

| File | Shows |
| --- | --- |
| `examples/hello.mg` | The smallest complete program |
| `examples/shapes.mg` | Structs, methods, enums and function pointers |
| `examples/arena.mg` | A bump allocator on memory taken straight from the kernel |
| `examples/wc.mg` | Reading stdin: counts lines, words and bytes |
| `examples/hexdump.mg` | A hex dump tool for files or stdin |
| `examples/strings.mg` | Finds readable text in a binary, like the Unix `strings` |
| `examples/brainfuck.mg` | A Brainfuck interpreter built around `match` |
| `examples/tiny.mg` | No runtime at all, only a system call |

## Working with binary tools

Magnesium executables are ordinary, well-formed Mach-O and ELF files, so disassemblers, debuggers and reverse-engineering tools read them like any other program:

- **Symbols.** Every function and every global variable is a named symbol with its address (and, on ELF, its size and type). Methods are named `Type.method`. The entry stub is `_start` (`start` on macOS).
- **Sections.** Code, string literals, constants, initialized data and zeroed data sit in the conventional sections: `.text`, `.rodata`, `.data`, `.bss` on ELF and `__text`, `__cstring`, `__const`, `__data`, `__bss` on Mach-O.
- **Familiar calling convention.** Arguments travel in `rdi rsi rdx rcx r8 r9` and `xmm0`-`xmm7`, results in `rax` or `xmm0`, as in the System V convention, so the default assumptions of analysis tools fit. Structs and arrays are passed by pointer.

```sh
objdump -d -M intel prog            # disassembly with function labels and resolved calls
nm -n prog                          # symbol list (readelf -s / otool -l for more)
r2 -A prog                          # then: afl, pdf @ sym.Vec3.dot, axt sym.Vec3.dot, iz
gdb prog                            # break main, break 'Vec3.dot', run, bt
lldb prog                           # b main, breakpoint set -F Vec3.dot, run, bt
```

On macOS, symbol names carry the platform's leading underscore (`_main`, `sym._Vec3.dot` in radare2). Method names contain a dot, so gdb wants them quoted and lldb wants `-F`.

### Source-level debugging

Build with `-g` and the executable also carries DWARF debug information: which source file and line every instruction came from, and where each function is declared.

```sh
magnesium build -g prog.mg
gdb prog          # break prog.mg:12, run, next, bt      (lldb: breakpoint set -f prog.mg -l 12)
objdump -dl prog  # disassembly annotated with file:line
```

`-g` also turns inlining off, so every function stays a real function and breakpoints and backtraces match the source. Local variables and types are not described yet, so debuggers show lines and registers but cannot print a variable by name.

Checked with llvm-objdump, GNU objdump, nm, otool, readelf, dwarfdump, radare2, rizin, gdb and lldb; `tests/check_tools.sh` automates most of that. Ghidra and IDA read the same tables but have not been tried.

`--strip` removes the symbol table (and, on ELF, the section table) for the smallest possible file.

## Benchmarks

`make bench` (needs clang and python3) builds each program in `bench/` from Magnesium and from equivalent C at three optimization levels, checks that all outputs match, and reports the best CPU time of five runs.

Measured on an x86-64 Mac (macOS 12, Apple clang 14). CPU seconds, lower is better:

| Benchmark | What it stresses | Magnesium | C `-O0` | C `-O1` | C `-O2` | Magnesium / C `-O2` |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `fib` | recursive calls | 1.72 | 2.23 | 1.66 | 1.12 | 1.53× |
| `mandelbrot` | branchy float loop | 0.56 | 1.04 | 0.55 | 0.55 | 1.01× |
| `matmul` | 900×900 matrix product | 0.72 | 2.47 | 0.68 | 0.52 | 1.38× |
| `nbody` | float math on structs | 2.32 | 5.36 | 2.02 | 1.56 | 1.49× |
| `sieve` | 100 MB byte array | 1.36 | 2.38 | 1.40 | 1.26 | 1.08× |
| `xorshift` | 64-bit shifts and xors | 2.06 | 7.30 | 2.34 | 2.00 | 1.03× |

Magnesium runs within 15% of `clang -O1` on every program (and ahead of it on two) and 1.3 to 3.5 times faster than unoptimized C. `clang -O2` stays ahead by 1% to 53%, most where it vectorizes loops or rewrites recursion (`matmul`, `nbody`, `fib`), which Magnesium does not do.

## How it works

```
source.mg -> lexer -> parser -> type checker + IR builder -> optimizer -> register allocator
          -> x86-64 encoder -> Mach-O / ELF writer -> executable
```

The compiler is about 6,900 lines of C in `src/` with no dependencies; the runtime and library are about 600 lines of Magnesium in `lib/std/`.

| File | Job |
| --- | --- |
| `lex.c`, `parse.c` | Source text to syntax tree |
| `gen.c` | Type checking and lowering to a three-address IR over virtual registers |
| `back.c` | Inlining, optimization, register allocation, instruction selection |
| `x64.c` | Encodes each instruction into bytes (and into the listing for `magnesium asm`) |
| `dwarf.c` | Builds the debug information for `-g` |
| `exe.c` | Lays out code and data, resolves addresses, writes the Mach-O or ELF file with its symbol and section tables |

Optimizations:

- **Inlining.** Calls to small functions, and to any function with a single call site, are replaced by the function's body. Functions that end up with no callers are dropped.
- **Register allocation.** Linear scan over live intervals; scalar locals live in registers unless their address is taken or registers run out.
- **Constant folding and dead-code elimination**, including whole branches on compile-time conditions.
- **Loop-invariant code motion** and **common-subexpression elimination**.
- **Division by constants** becomes multiplication by a precomputed reciprocal; division and remainder by powers of two become shifts and masks.
- **Addressing modes.** Index arithmetic folds into `[base + index*scale + offset]`, and loads fold into the instruction that uses them.
- **Compare-and-branch fusion** and bottom-tested loops: one conditional jump per iteration.
- **Unreachable functions are dropped**, so a program only carries the runtime code it calls.

## How it is tested

```sh
make test     # the test suite
make check    # the test suite, plus the encoder and binary-tool checks below
```

- `make test` runs 45 programs: 11 that must print exact expected output and 34 that must be rejected with a specific error. Each of the 11 is built twice, normally and with `-g` (no inlining, debug info), and both must give the same output. `LINUX=1 make test` also cross-compiles them for Linux and runs them in Docker.
- Three of those (`backend.mg`, `calls.mg`, `constdiv.mg`) target the code generator: register pressure, calling-convention corner cases, and division by constants. Their expected outputs were checked value for value against equivalent C programs.
- `tests/check_encoder.sh` verifies the instruction encoder against NASM: the compiler's own listing for every test, example and benchmark, for both targets, must reassemble into exactly the bytes the compiler emitted.
- `tests/check_tools.sh` inspects built executables with nm, otool, objdump, dwarfdump, lldb and radare2 (and, with `LINUX=1`, readelf and gdb in Docker) and checks that functions, globals, sections, strings, cross-references and source lines are all found.

## Limits

- x86-64 only; no ARM backend. Programs are static and cannot link C libraries.
- No generics, closures, or tagged unions yet.
- No bounds checks. Out-of-range indexing, dangling pointers and oversized variable shifts are undefined; division by zero traps.
- The optimizer does not vectorize, and debug information covers lines and functions but not variables.
- On macOS, programs call the kernel directly. Apple does not promise that interface stays stable across OS releases (tested on macOS 12).
