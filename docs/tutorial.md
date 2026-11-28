# Magnesium tutorial

This tutorial takes you from an empty terminal to programs that read files, take command-line arguments, call the kernel directly and run under a debugger. Every program here is complete: copy it into a file, run it, and you get exactly the output shown (the documentation is checked by `tests/check_docs.sh`, which compiles and runs every one of them).

You should be comfortable with a terminal and have seen at least one C-like language. You do not need to know C.

**Contents**

1. [Installing](#1-installing)
2. [Hello, world](#2-hello-world)
3. [Variables and types](#3-variables-and-types)
4. [Functions](#4-functions)
5. [Control flow](#5-control-flow)
6. [Arrays](#6-arrays)
7. [Slices](#7-slices)
8. [Bounds checks and `assert`](#8-bounds-checks-and-assert)
9. [Structs, methods and enums](#9-structs-methods-and-enums)
10. [Pointers and memory](#10-pointers-and-memory)
11. [Strings](#11-strings)
12. [Reading input](#12-reading-input)
13. [Command-line arguments and exit codes](#13-command-line-arguments-and-exit-codes)
14. [Files](#14-files)
15. [Splitting a program into files](#15-splitting-a-program-into-files)
16. [System calls](#16-system-calls)
17. [Debugging with `-g`](#17-debugging-with--g)
18. [Looking at the assembly](#18-looking-at-the-assembly)
19. [Cross-compiling](#19-cross-compiling)
20. [Where to go next](#20-where-to-go-next)

## 1. Installing

Magnesium runs on x86-64 macOS and x86-64 Linux. Building the compiler needs a C compiler (`cc`, which is clang or gcc) and `make`; nothing else.

```sh
git clone https://github.com/accuratelyzVicxyle/magnesium.git
cd magnesium
make
./magnesium version
```

The last line prints `magnesium 0.2.0`. The compiler is the single file `./magnesium`; it finds its standard library in `lib/` next to itself.

To run the test suite:

```sh
make test
```

It ends with a line `N passed, 0 failed`.

To install it somewhere on your `PATH`, give `make install` a prefix. The compiler goes to `PREFIX/bin` and the library to `PREFIX/lib/magnesium/std`, where the installed compiler looks for it:

```sh
make install PREFIX="$HOME/.local"
```

If you would rather not install a C compiler, the repository has a `Dockerfile`. The image holds only the compiler and its library:

```sh
docker build -t magnesium .
docker run --rm -v "$PWD":/work magnesium run examples/hello.mg
```

The rest of the tutorial assumes you are in the repository directory and call the compiler as `./magnesium`. Save each program in that directory under the name given above it.

## 2. Hello, world

Save this as `hello.mg`:

```rust
fn main() {
    println("Hello, world!");
}
```

and run it:

```sh
./magnesium run hello.mg
```

```text
Hello, world!
```

`run` compiles the program into a temporary executable, runs it, deletes it and passes on its exit code. To keep the executable, use `build`:

```sh
./magnesium build hello.mg
./hello
ls -l hello
```

`build` writes `hello` (the source name without `.mg`); `-o path` chooses another name. The file is a complete static executable of about 9 KB on macOS (6 KB on Linux), most of it the symbol table and unwind tables that debuggers use (`--strip` leaves them out): there is no C library, no dynamic loader and nothing else to install next to it. `println` and everything it needs came from `lib/std/core.mg`, the runtime, which is itself written in Magnesium and compiled into your program.

A few things to notice already:

- `fn main()` is where the program starts. It can return nothing (exit code 0) or an integer exit code.
- Statements end with `;`. Blocks use `{ }`. Comments are `// ...` and `/* ... */`.
- `println` prints any mix of strings, numbers and booleans, then a newline. `print` does the same without the newline.

## 3. Variables and types

```rust
fn main() {
    let name = "Magnesium";     // immutable; the type (*u8, a string) is inferred
    let year = 2026;            // integer literals are i64 by default
    var count: u8 = 250;        // mutable, with an explicit type
    count += 10;                // u8 arithmetic wraps around: 260 - 256
    let ratio = 2.5;            // float literals are f64
    let ok = year > 2000;       // bool

    println(name, " ", year, " ", count, " ", ratio, " ", ok);
}
```

```text
Magnesium 2026 4 2.5 true
```

`let` makes a binding you cannot change; `var` makes one you can. Use `let` unless you need `var`.

The basic types are the integers `i8 i16 i32 i64` (signed) and `u8 u16 u32 u64` (unsigned), the floats `f32 f64`, and `bool`. `isize` and `usize` are other names for `i64` and `u64`.

A literal takes the type its context asks for, so `var count: u8 = 250;` makes `250` a `u8`, and a literal that does not fit is an error (`let x: u8 = 300;` is rejected). Apart from literals, nothing converts by itself. Mixing types is an error until you convert with `as`:

```rust
fn main() {
    let total: i64 = 7;
    let parts: i32 = 2;
    // let bad = total / parts;           // error: mismatched types for `/`: `i64` and `i32`
    let each = total / parts as i64;      // integer division: 3
    let exact = total as f64 / parts as f64;
    let small = 1000 as u8;               // `as` truncates: 1000 - 3 * 256 = 232
    let back = -1 as u8;                  // the same bits, read as unsigned: 255
    println(each, " ", exact, " ", small, " ", back);
}
```

```text
3 3.5 232 255
```

`as` binds tighter than arithmetic, so `total as f64 / parts as f64` divides two `f64` values.

A variable declared with a type but no value starts at zero:

```rust
fn main() {
    var hits: i64;
    var speed: f64;
    var done: bool;
    println(hits, " ", speed, " ", done);
}
```

```text
0 0 false
```

## 4. Functions

```rust
fn square(x: i64) i64 {
    return x * x;
}

fn fib(n: i64) i64 {
    if n < 2 { return n; }
    return fib(n - 1) + fib(n - 2);
}

fn greet(who: *u8) {           // no return type: returns nothing
    println("hello, ", who);
}

fn main() {
    println(square(12));
    println(fib(30));
    greet("reader");
}
```

```text
144
832040
hello, reader
```

The return type follows the parameter list, with no arrow. Parameters are read-only inside the function; copy one into a `var` if you need to change it. Functions can be declared in any order, and a function that returns a value must return on every path (the compiler checks).

## 5. Control flow

Conditions must be `bool` (there is no "nonzero means true"), and they need no parentheses:

```rust
fn classify(n: i64) *u8 {
    if n < 0 {
        return "negative";
    } else if n == 0 {
        return "zero";
    } else {
        return "positive";
    }
}

fn main() {
    println(classify(-5), " ", classify(0), " ", classify(7));

    // `for` counts over a range: `1..16` is 1, 2, ..., 15 (the end is excluded), `1..=15` the same
    for i in 1..=15 {
        if i % 15 == 0 { print("FizzBuzz "); }
        else if i % 3 == 0 { print("Fizz "); }
        else if i % 5 == 0 { print("Buzz "); }
        else { print(i, " "); }
    }
    println("");

    // `while` tests before each iteration
    var n = 27;
    var steps = 0;
    while n != 1 {
        if n % 2 == 0 { n = n / 2; } else { n = 3 * n + 1; }
        steps += 1;
    }
    println("27 reaches 1 after ", steps, " steps");

    // `loop` runs until `break` (or `return`); `continue` skips to the next iteration
    var k = 0;
    loop {
        k += 1;
        if k % 2 == 0 { continue; }
        if k > 7 { break; }
        print(k, " ");
    }
    println("");
}
```

```text
negative zero positive
1 2 Fizz 4 Buzz Fizz 7 8 Fizz Buzz 11 Fizz 13 14 FizzBuzz 
27 reaches 1 after 111 steps
1 3 5 7 
```

There is no `++`: write `k += 1`. Assignment is a statement, never an expression, and `if` is a statement too (there is no `x = if c { a } else { b }`; assign in each branch instead).

`match` picks one arm by value. Each arm lists one or more constants; there is no fall-through, and `else` catches everything else:

```rust
fn kind(c: u8) *u8 {
    match c {
        'a', 'e', 'i', 'o', 'u' => { return "vowel"; }
        ' ', '\t', '\n' => { return "space"; }
        else => {
            if c >= '0' && c <= '9' { return "digit"; }
            return "other";
        }
    }
}

fn main() {
    let word = "a b7";
    for i in 0..4 {
        println(word[i] as i64, " is a ", kind(word[i]));
    }
}
```

```text
97 is a vowel
32 is a space
98 is a other
55 is a digit
```

A character literal such as `'a'` is just a `u8` number, so `println` prints it as a number. To print it as a character, use `print_char(c)`.

## 6. Arrays

`[N]T` is an array of `N` values of type `T`. Arrays are values: assigning or passing one copies all of it.

```rust
fn main() {
    var primes = [2, 3, 5, 7, 11];        // type [5]i64
    var copy = primes;                    // a full copy
    copy[0] = 100;

    var sum = 0;
    for i in 0..5 { sum += primes[i]; }
    println("sum ", sum, ", primes[0] ", primes[0], ", copy[0] ", copy[0]);

    var grid: [3][4]i32;                  // zero-filled, 3 rows of 4
    grid[1][2] = 42;
    println("grid[1][2] = ", grid[1][2], ", size ", sizeof([3][4]i32), " bytes");
}
```

```text
sum 28, primes[0] 2, copy[0] 100
grid[1][2] = 42, size 48 bytes
```

Array lengths are fixed when the program is compiled, and `primes.len` is the length. `for x in primes` visits every element in turn, which is usually simpler than counting:

```rust
fn main() {
    let temps = [12, 17, 9, 21, 15];
    var hottest = temps[0];
    var total = 0;
    for t in temps {                       // t is each element in turn (a copy)
        total += t;
        if t > hottest { hottest = t; }
    }
    println(temps.len, " days, hottest ", hottest, ", average ", total / temps.len);
}
```

```text
5 days, hottest 21, average 14
```

Indexing is checked: `primes[9]` on a five-element array is an error the compiler reports when the index is a constant, and stops the program with a message when it is computed while the program runs (section 8). For arrays whose size is only known while the program runs, allocate memory (section 10).

## 7. Slices

To let a function work on any array, whatever its length, pass a **slice**: `[]T` is a pointer to some elements plus their number. `&data` (a pointer to an array) converts to a slice by itself, and `a[lo..hi]` is the part of `a` from `lo` up to, but not including, `hi`:

```rust
fn largest(xs: []i64) i64 {
    var best = xs[0];
    for x in xs {
        if x > best { best = x; }
    }
    return best;
}

fn main() {
    var data = [31, 41, 59, 26, 53];
    println(largest(&data));             // the whole array
    println(largest(data[3..]));         // 26 53: from index 3 to the end
    println(largest(data[..2]));         // 31 41: the first two

    let part = data[1..4];               // 41 59 26
    println(part.len, " elements, first ", part[0]);
    part[0] = 40;                        // a slice shares the array's memory
    println(data[1]);
}
```

```text
59
53
41
3 elements, first 41
40
```

A slice does not copy anything: it is two words (a pointer and a length, `s.ptr` and `s.len`), and changing an element through it changes the array. Slices of slices work too (`part[1..]`), and text is naturally a `[]u8`: a string literal becomes one where a `[]u8` is expected, and `println` prints a `[]u8` as text.

```rust
fn count(text: []u8, c: u8) i64 {
    var n = 0;
    for b in text {
        if b == c { n += 1; }
    }
    return n;
}

fn first_word(text: []u8) []u8 {
    for i in 0..text.len {
        if text[i] == ' ' { return text[..i]; }
    }
    return text;
}

fn main() {
    let line: []u8 = "the quick brown fox";
    println("'", first_word(line), "' and ", count(line, 'o'), " o's in ", line.len, " bytes");
}
```

```text
'the' and 2 o's in 19 bytes
```

A slice does not own its memory. Returning a slice of a local array from a function, or keeping one after freeing the memory it points into, is a bug the compiler does not catch.

## 8. Bounds checks and `assert`

Every index into an array or a slice is checked while the program runs. A bad index does not read or write random memory: the program stops with a message that names the index, the length, the file and the line, and exits with status 1. Save this as `bounds.mg`:

<!-- check: exit=1 name=bounds.mg -->
```rust
fn main() {
    var scores = [90, 85, 77];
    var i = 0;
    while i <= scores.len {               // a classic off-by-one: should be `<`
        println("score ", i, ": ", scores[i]);
        i += 1;
    }
}
```

```text
score 0: 90
score 1: 85
score 2: 77
score 3: panic: index 3 out of range for length 3 at bounds.mg:5
```

Output printed before the failure is flushed first, so you see everything up to the bad access, even `score 3: `, which `println` had already printed when it reached `scores[i]` (it prints its arguments one at a time). The checks cost one comparison each, and the compiler leaves them out when it can see they always pass: `for x in xs`, `for i in 0..xs.len`, `for i in 0..N` with a constant `N` that fits, and the common `while i < xs.len` loop. When the index is a constant, the compiler checks it before the program ever runs: `scores[3]` is a compile error.

`assert(condition)` checks something you know must be true, and stops the program the same way when it is not:

<!-- check: exit=1 name=average.mg -->
```rust
fn average(xs: []i64) i64 {
    assert(xs.len > 0);                  // an empty slice has no average
    var total = 0;
    for x in xs { total += x; }
    return total / xs.len;
}

fn main() {
    var a = [2, 4, 6, 8];
    println(average(&a));
    println(average(a[..0]));
}
```

```text
5
panic: assertion failed at average.mg:2
```

Assertions are always compiled in. The bounds checks can be switched off with `./magnesium build --unchecked file.mg` once a program is trusted and speed matters; then a bad index is as dangerous as in C. Raw pointers (`p[i]` with `p: *T`) are never checked, which is the other way to opt out for a single access.

## 9. Structs, methods and enums

```rust
struct Point {
    x: i64,
    y: i64,
}

// `Point.new` is an ordinary function that lives in the `Point` namespace
fn Point.new(x: i64, y: i64) Point {
    return Point { x: x, y: y };
}

// a method: its first parameter is the receiver
fn Point.shift(self: *Point, dx: i64, dy: i64) {
    self.x += dx;           // fields are reached through the pointer with `.`
    self.y += dy;
}

fn Point.manhattan(self: *Point) i64 {
    var d = 0;
    if self.x < 0 { d -= self.x; } else { d += self.x; }
    if self.y < 0 { d -= self.y; } else { d += self.y; }
    return d;
}

fn main() {
    var p = Point.new(3, -4);
    p.shift(1, 1);                         // passes &p automatically
    println(p.x, ",", p.y, " distance ", p.manhattan());

    let q = Point { x: 10 };               // fields left out are zero
    var r = q;                             // structs copy like arrays
    r.y = 5;
    println(q.x, ",", q.y, " and ", r.x, ",", r.y);
    println("sizeof(Point) = ", sizeof(Point));
}
```

```text
4,-3 distance 7
10,0 and 10,5
sizeof(Point) = 16
```

A method is any function named `Type.name` whose first parameter is `*Type` (or `Type`, for a copy). `p.shift(1, 1)` is shorthand for `Point.shift(&p, 1, 1)`. Struct layout follows the C rules (fields in order, each aligned to its size), so a Magnesium struct matches the equivalent C struct byte for byte.

An `enum` names a set of `i32` constants:

```rust
enum Shape { Circle, Square, Triangle = 10, Hexagon }

fn sides(s: Shape) i32 {
    match s {
        Shape.Circle => { return 0; }
        Shape.Square => { return 4; }
        Shape.Triangle => { return 3; }
        else => { return 6; }
    }
}

fn main() {
    println(Shape.Square, " ", Shape.Hexagon, " ", sides(Shape.Triangle));
}
```

```text
1 11 3
```

Members count up from 0 (or from the last explicit value). The enum's name is a synonym for `i32`, so any `i32` can be passed where a `Shape` is expected.

Functions are values too. A type such as `fn(i64) i64` holds a pointer to any function with that signature:

```rust
fn double(x: i64) i64 { return x * 2; }
fn negate(x: i64) i64 { return -x; }

fn apply_all(fs: *fn(i64) i64, n: i64, x: i64) {
    for i in 0..n { print(fs[i](x), " "); }
    println("");
}

fn main() {
    var table: [2]fn(i64) i64 = [double, negate];
    apply_all(&table, 2, 21);
}
```

```text
42 -21 
```

## 10. Pointers and memory

`&x` takes the address of a variable, `*p` reads or writes what a pointer points at, and `p[i]` is the same as `*(p + i)`. Pointer arithmetic counts in elements, not bytes:

```rust
fn swap(a: *i64, b: *i64) {
    let t = *a;
    *a = *b;
    *b = t;
}

fn main() {
    var x = 1;
    var y = 2;
    swap(&x, &y);
    println(x, " ", y);

    var arr = [10, 20, 30, 40];
    let p: *i64 = &arr;
    let third = p + 2;                 // two elements further on
    println(*third, " ", p[3], " ", third - p);
}
```

```text
2 1
30 40 2
```

`null` is the pointer to nothing. Dereferencing it crashes the program (the operating system stops it with a segmentation fault). Indexing through a raw pointer, `p[3]`, is not bounds-checked: a pointer does not know how many elements it points to. Prefer a slice when you can.

Heap memory comes from `alloc(bytes)` and goes back with `free(p)`. `alloc` returns `*void`, which converts to any other pointer type. `defer` runs a statement when the current block ends, however it ends, which is the natural place for `free`:

```rust
// A growable list of integers.
struct IntList {
    items: *i64,
    len: i64,
    cap: i64,
}

fn IntList.push(self: *IntList, v: i64) {
    if self.len == self.cap {
        if self.cap == 0 { self.cap = 4; } else { self.cap *= 2; }
        self.items = realloc(self.items, self.cap * sizeof(i64));
    }
    self.items[self.len] = v;
    self.len += 1;
}

fn IntList.free(self: *IntList) {
    free(self.items);
    self.items = null;
}

fn main() {
    var list = IntList {};
    defer list.free();

    for i in 0..10 { list.push(i * i); }
    for i in 0..list.len { print(list.items[i], " "); }
    println("");
    println("len ", list.len, ", capacity ", list.cap);
}
```

```text
0 1 4 9 16 25 36 49 64 81 
len 10, capacity 16
```

`realloc(null, n)` behaves like `alloc(n)`, so the empty list needs no special case. `alloc` never returns null: if the system runs out of memory the program stops with a message.

Deferred statements run in reverse order, when the block is left by falling off its end, by `return`, `break` or `continue`:

```rust
fn work(fail: bool) i64 {
    println("open A");
    defer println("close A");
    println("open B");
    defer println("close B");
    if fail { return -1; }
    println("working");
    return 0;
}

fn main() {
    let a = work(false);
    println("result ", a);
    let b = work(true);
    println("result ", b);
}
```

```text
open A
open B
working
close B
close A
result 0
open A
open B
close B
close A
result -1
```

(The results are stored in `a` and `b` first because `println` prints its arguments one at a time, left to right: `println("result ", work(false))` would print `result ` before `work` prints anything.)

There is no garbage collector, and memory reached through raw pointers is not checked. Reading past the end of an allocation, using memory after `free`, or keeping a pointer to a local variable after its function returns are all bugs the compiler does not catch; the [language reference](language.md#undefined-behaviour-and-traps) lists what is checked and what is not.

## 11. Strings

A string is a pointer to bytes ending in a zero byte: a `*u8`, exactly as in C. String literals are stored in the executable's read-only data. The runtime has the basics (`strlen`, `str_eq`, `mem_eq`, `parse_int`), and the rest is ordinary pointer code:

```rust
fn count_char(s: *u8, c: u8) i64 {
    var n = 0;
    var i = 0;
    while s[i] != 0 {
        if s[i] == c { n += 1; }
        i += 1;
    }
    return n;
}

// Write the reverse of `s` into `out`, which must have room for strlen(s) + 1 bytes.
fn reverse_into(s: *u8, out: *u8) {
    let n = strlen(s);
    for i in 0..n { out[i] = s[n - 1 - i]; }
    out[n] = 0;
}

fn main() {
    let s = "mississippi";
    println(s, " has ", strlen(s), " letters and ", count_char(s, 's'), " s's");

    var buf: [32]u8;
    reverse_into(s, &buf);
    println("reversed: ", &buf[0]);

    println(str_eq(s, "mississippi"), " ", str_eq(s, "missouri"));
    println(parse_int("-42") + 1);
}
```

```text
mississippi has 11 letters and 4 s's
reversed: ippississim
true false
-41
```

`println` prints a `*u8` as text, and also a pointer to a byte array such as `&buf` (up to its first zero byte) and a `[]u8` slice (exactly its `len` bytes); any other pointer prints as a hexadecimal address. Escapes inside literals are `\n \t \r \0 \e \\ \" \'` and `\xHH`.

String literals are read-only: writing through one (`let s = "abc"; s[0] = 'x';`) crashes. Copy the text into an array or an allocation first.

## 12. Reading input

`read_line(buf, cap)` reads one line from standard input into a buffer (without the newline) and returns its length, or -1 at the end of the input. `read_byte()` returns one byte at a time, or -1.

<!-- check: stdin="3\n4\nnot a number\n35\n" -->
```rust
fn main() {
    var line: [128]u8;
    var total = 0;
    var count = 0;
    loop {
        let n = read_line(&line, 128);
        if n < 0 { break; }                      // end of input
        if n == 0 || line[0] < '0' || line[0] > '9' {
            println("skipping: ", &line[0]);
            continue;
        }
        total += parse_int(&line);
        count += 1;
    }
    println(count, " numbers, total ", total);
}
```

Save it as `sum.mg` and give it some input:

```sh
printf '3\n4\nnot a number\n35\n' | ./magnesium run sum.mg
```

```text
skipping: not a number
3 numbers, total 42
```

Output is buffered and flushed when the program exits, when it reads input, and when you call `flush()`, so prompts appear before the program waits for an answer.

## 13. Command-line arguments and exit codes

Declare `main` with two parameters to receive the command line. `argv[0]` is the program's own path, and `argv[argc]` is null.

<!-- check: args="one two three" -->
```rust
fn main(argc: i64, argv: **u8) i64 {
    if argc < 2 {
        eprint("usage: args WORD...\n");
        return 2;
    }
    for i in 1..argc {
        println(i, ": ", argv[i], " (", strlen(argv[i]), " bytes)");
    }
    return 0;
}
```

Save it as `args.mg`. With `run`, everything after the source file goes to the program:

```sh
./magnesium run args.mg one two three
```

```text
1: one (3 bytes)
2: two (3 bytes)
3: three (5 bytes)
```

The value `main` returns becomes the process's exit status (the operating system keeps its low 8 bits). `eprint` writes to standard error. `exit(code)` ends the program from anywhere, and `panic(message)` prints `panic: message` to standard error and exits with status 1. Both flush buffered output first.

<!-- check: exit=1 -->
```rust
fn check_positive(x: i64) {
    if x <= 0 { panic("value must be positive"); }
}

fn main() {
    check_positive(5);
    println("5 is fine");
    check_positive(-1);
    println("never printed");
}
```

```text
5 is fine
panic: value must be positive
```

## 14. Files

`import "std/fs";` adds three functions on top of the system calls: `read_file(path, &len)` returns the whole file as a freshly allocated, NUL-terminated buffer (or null), `write_file(path, data, len)` creates or replaces a file, and `read_fd(fd, &len)` reads everything from an open file descriptor such as `STDIN`.

This program copies a file and reports what it did. Save it as `copy.mg`:

<!-- check: args="examples/hello.mg {tmp}/hello-copy.mg" -->
```rust
import "std/fs";

fn count_lines(data: *u8, len: i64) i64 {
    var n = 0;
    for i in 0..len {
        if data[i] == '\n' { n += 1; }
    }
    return n;
}

fn main(argc: i64, argv: **u8) i64 {
    if argc != 3 {
        eprint("usage: copy FROM TO\n");
        return 2;
    }
    var len = 0;
    let data = read_file(argv[1], &len);
    if data == null {
        eprint("copy: cannot read the input file\n");
        return 1;
    }
    defer free(data);
    if !write_file(argv[2], data, len) {
        eprint("copy: cannot write the output file\n");
        return 1;
    }
    println("copied ", len, " bytes, ", count_lines(data, len), " lines");
    return 0;
}
```

```sh
./magnesium run copy.mg examples/hello.mg hello-copy.mg
```

```text
copied 52 bytes, 3 lines
```

For anything else (appending, seeking, directories) use the system calls in `std/core` directly, or the modules listed in the [documentation index](README.md#standard-library).

## 15. Splitting a program into files

`import "path";` includes another source file. The path is looked up relative to the importing file (with or without `.mg`), then in the standard library directory. A file is included only once, however many files import it.

Save this as `geometry.mg`:

<!-- check: name=geometry.mg -->
```rust
// geometry.mg - a tiny library
struct Geo_Rect { w: f64, h: f64 }

fn Geo_Rect.area(self: *Geo_Rect) f64 { return self.w * self.h; }

fn geo_square(side: f64) Geo_Rect { return Geo_Rect { w: side, h: side }; }
```

and this as `shapes2.mg`, next to it:

```rust
import "geometry";

fn main() {
    var r = Geo_Rect { w: 2.0, h: 3.5 };
    var s = geo_square(4.0);
    println(r.area(), " ", s.area());
}
```

```sh
./magnesium run shapes2.mg
```

```text
7 16
```

There are no namespaces or visibility rules: every function, global, constant and type of every included file lives in **one global namespace**, and two declarations with the same name anywhere in the program are an error. Libraries therefore prefix their names (`Geo_Rect`, `geo_square`). The runtime's own names (`alloc`, `print_int`, `out_buf` and the rest, listed in [std/core](std/core.md)) are taken in every program.

## 16. System calls

Under all of this sits one primitive: `syscall(number, args...)` executes the processor's `syscall` instruction with up to six arguments and returns the kernel's answer. Errors come back as negative numbers (`-errno`) on both systems. The call numbers differ between macOS and Linux, and the compile-time constants `OS_MACOS` and `OS_LINUX` choose between them. An `if` on them costs nothing: the branch that does not apply is not compiled in.

```rust
fn getpid() i64 {
    if OS_MACOS { return syscall(0x2000014); }   // macOS: 0x2000000 + 20
    return syscall(39);                           // Linux
}

fn main() {
    let pid = getpid();
    println("pid is positive: ", pid > 0);

    // write(2) directly; flush first so earlier buffered output comes out in order
    flush();
    let msg = "straight to the kernel\n";
    let n = sys_write(STDOUT, msg, strlen(msg));
    println("wrote ", n, " bytes");

    // a failing call: closing a descriptor that is not open gives -EBADF (-9)
    println("close(99) = ", sys_close(99));
}
```

```text
pid is positive: true
straight to the kernel
wrote 23 bytes
close(99) = -9
```

`std/core` wraps the calls the runtime needs (`sys_read`, `sys_write`, `sys_open`, `sys_close`, `sys_exit`, `sys_mmap`, `sys_munmap`). On macOS a program calls the kernel directly rather than through Apple's system library; that works, but Apple does not promise the interface stays the same across releases.

## 17. Debugging with `-g`

Build with `-g` and the executable carries DWARF line information: which source line every instruction came from. `-g` also turns inlining and tail calls off, so every function you wrote is a real function in the binary and every caller shows up in a backtrace. (Every executable that is not stripped also carries unwind tables, so backtraces work without `-g` too; they just show addresses instead of lines.)

Save this as `debugme.mg`:

<!-- check: name=debugme.mg -->
```rust
fn average(xs: []i64) i64 {
    var sum = 0;
    for x in xs { sum += x; }
    return sum / xs.len;
}

fn main() {
    var data = [4, 8, 15, 16, 23, 42];
    println(average(&data));
}
```

```text
18
```

On macOS, with lldb:

```sh
./magnesium build -g debugme.mg
lldb -b -o "breakpoint set -f debugme.mg -l 4" -o run -o bt -o "register read rax rsi" debugme
```

lldb stops at line 4 and shows the source around it; the backtrace reads `average at debugme.mg:4`, `main at debugme.mg:9`, then the entry stub `start`. In this build the sum is in `rax` (`rax = 0x000000000000006c`, which is 108) and the slice's length in `rsi` (6), about to be divided. Interactively it is the same: `lldb debugme`, then `b debugme.mg:4`, `run`, `bt`, `next`, `step`.

On Linux, gdb works the same way: `gdb -q debugme`, then `break debugme.mg:4`, `run`, `bt`, `info registers rax`.

What the debug information does **not** describe yet is variables and types, so `print sum` does not work. Values are in registers: arguments arrive in `rdi rsi rdx rcx r8 r9` (floats in `xmm0` to `xmm7`; a slice, struct or array as a pointer to a copy of it), results leave in `rax` (or `xmm0`), and `magnesium asm` (next section) shows which register holds what. Methods have names with a dot, `Point.shift`: in gdb quote them (`break 'Point.shift'`), in lldb use `breakpoint set -F Point.shift`.

Two more habits help:

- `print`/`println` output is buffered. If a program crashes, output that was not flushed yet is lost. Call `flush()` after a debug print, or use `eprint`, which is unbuffered.
- `objdump -dl debugme` prints the disassembly annotated with `file:line`.

## 18. Looking at the assembly

`magnesium asm file.mg` prints exactly the instructions that will be in the executable, in Intel syntax, function by function. Save this as `square.mg`:

<!-- check: name=square.mg -->
```rust
fn sum_squares(n: i64) i64 {
    var total = 0;
    for i in 0..n { total += i * i; }
    return total;
}

fn main(argc: i64, argv: **u8) i64 {
    println(sum_squares(argc * 1000));
    return 0;
}
```

```text
332833500
```

```sh
./magnesium asm -g square.mg
```

Among the output (which also contains the parts of the runtime this program uses) is:

```asm
sum_squares:
    xor eax, eax
    xor edx, edx
    test rdi, rdi
    jle .L1
    nop word [dword rax+rax+0]
    nop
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

`n` arrives in `rdi`; `total` lives in `rax` (where the result has to end up anyway) and `i` in `rdx`. The loop has been rotated: the test `n > 0` is done once in front of it, and then each iteration ends with a single compare and conditional jump. The two `nop`s pad the code so the loop starts on a 16-byte boundary, and the function needs no stack frame at all.

Without `-g`, the optimizer inlines `sum_squares` into `main` (it is called from exactly one place) and the label disappears. Try both. The listing starts with `_start`, the entry stub that calls `main` and then `exit`, and every executable is also an ordinary file for binary tools:

```sh
./magnesium build square.mg
nm -n square
objdump -d -M intel square
```

`nm` lists every function and global variable by name (on macOS with the platform's leading underscore: `_main`, `_print_uint`). radare2 (`r2 -A square`, then `afl`, `pdf @ sym._main`), gdb and lldb read the same symbols.

## 19. Cross-compiling

Either system can build for the other: add `--target linux` or `--target macos`.

```sh
./magnesium build --target linux examples/hello.mg -o hello-linux
file hello-linux
```

`file` reports an `ELF 64-bit LSB executable, x86-64, ... statically linked`. With Docker you can run it on a Mac:

```sh
docker run --rm -v "$PWD":/w alpine:latest /w/hello-linux
```

```text
Hello from Magnesium!
```

The Linux executable needs nothing from the image it runs in: no libc, no loader. `magnesium run` only runs programs for the system you are on; use `build` for the other one.

Code that differs between the systems tests `OS_MACOS` or `OS_LINUX`, as in section 16. Everything in the standard library already does.

## 20. Where to go next

- The [language reference](language.md) has every rule, with the exact semantics of each operator, the conversion table and the grammar.
- The [standard library pages](README.md#standard-library) list every function.
- `examples/` has 21 longer programs: a hex dump tool, `ls`, `cat`, `wc` and `strings` clones, a SHA-256 tool, a word-frequency counter, a slices demo (`examples/slices.mg`), a ray tracer, the game of life, a tiny HTTP server and client, a Brainfuck interpreter, an arena allocator.
- `apps/` has two real tools written in Magnesium: the disassembler [mgdis](mgdis.md) and the formatter [mgfmt](mgfmt.md).
- [How the compiler works](internals.md), if you want to change it.
- The [FAQ](faq.md) answers the usual questions: speed, what is missing, how it compares to C.
