# Magnesium language reference

This is the complete description of the language accepted by the Magnesium compiler, version 0.4.0. It describes what the compiler in `src/` actually does; where a rule comes from a particular function, the function is named so you can check (`parse.c` for syntax, `gen.c` for types and meaning). The [tutorial](tutorial.md) is the gentler introduction.

Complete programs in this document are compiled and run by `tests/check_docs.sh`; the output shown after them is what they print.

**Contents**

1. [Notation](#1-notation)
2. [Lexical structure](#2-lexical-structure)
3. [Program structure](#3-program-structure)
4. [Types](#4-types)
5. [Values, objects and memory](#5-values-objects-and-memory)
6. [Declarations](#6-declarations)
7. [Expressions](#7-expressions)
8. [Conversions](#8-conversions)
9. [Statements](#9-statements)
10. [Constants and compile-time evaluation](#10-constants-and-compile-time-evaluation)
11. [Built-in functions and constants](#11-built-in-functions-and-constants)
12. [Program entry and exit](#12-program-entry-and-exit)
13. [Undefined behaviour and traps](#undefined-behaviour-and-traps)
14. [Imports and the global namespace](#14-imports-and-the-global-namespace)
15. [Grammar](#15-grammar)
16. [Differences from C](#16-differences-from-c)

## 1. Notation

Grammar rules use EBNF: `{ x }` is zero or more `x`, `[ x ]` is optional, `|` separates alternatives, and terminals are in double quotes. The full grammar is in [section 15](#15-grammar).

"Error" in this document always means a compile-time error: the compiler prints `file:line:col: error: message` with the offending line (see [Error reports](#error-reports)). Behaviour at run time is described as "traps" (the program is stopped by a signal) or "undefined" (anything may happen).

### Error reports

The compiler reports up to 20 errors in one run (`--max-errors N` changes the limit; 0 means no limit) and exits with status 1. Each one is three lines: the position and message, the source line, and a caret under the column. When a name, a field, a method, a type or an enum member is misspelled, a fourth line suggests the closest existing one:

```text
prog.mg:5:12: error: undefined name `cout`
    5 |     return cout;
      |            ^
      = help: did you mean `count`?
```

With two or more errors, a last line counts them (`magnesium: 3 errors`). The first error is always the one a compiler that stops at the first error would print. After an error the compiler goes on, and is careful not to report errors that only follow from it:

- A syntax error skips the rest of its statement (up to its `;`, or its `{ ... }` block) or, outside functions, the rest of its declaration (up to the next `fn`, `struct`, `enum`, `const`, `var`, `import` or `type` at the start of a line). At most one syntax error is reported per line, and one "unclosed" error at the end of a file.
- A file with lexical errors (a bad character, an unterminated string, ...) is not parsed at all, and a program with syntax errors is not type-checked.
- A type error abandons the statement it is in; checking goes on with the next statement, declaration or function. A local variable, global, constant, function, struct, enum or type alias whose declaration had an error is quietly skipped wherever it is used afterwards, and an undefined name is reported once per function.

`magnesium check FILE.mg` does all of this without generating code (no `main` needed), for editors and scripts; with `--stdin` it reads the text of `FILE.mg` from standard input (the file need not exist; its imports are looked up next to it), and with `--stdin-for PATH` standard input is the text of `PATH`, a file that `FILE.mg` imports directly or indirectly (matched by its real path).

## 2. Lexical structure

The lexer is `lex()` in `src/lex.c`.

### Source text

A source file is a sequence of bytes. Identifiers, keywords and punctuation are ASCII; other bytes (UTF-8 text, for example) may appear only inside comments, string literals and character literals, where they are taken as raw bytes.

Whitespace is space, tab, carriage return and newline. It separates tokens and is otherwise ignored; newlines have no meaning (statements end with `;`).

### Comments

`//` starts a comment that runs to the end of the line. `/*` starts a comment that runs to the next `*/`. Block comments do **not** nest: in `/* a /* b */ c */` the comment ends after `b */`. An unterminated block comment is an error.

### Identifiers and keywords

An identifier is a letter or `_` followed by letters, digits and `_`. Identifiers are case-sensitive. These are keywords and cannot be used as names:

```text
as break const continue defer else enum errdefer false fn for if import
in let loop match null return sizeof struct true try undefined var while
```

`type` is a keyword only at the start of a top-level declaration (`type Name = T;`), `priv` only before a top-level declaration (`priv fn helper()`), and `is` only right after a complete expression (`x is Some(v)`, see [`is`](#is-testing-a-pattern)); everywhere else they are ordinary identifiers, so `var type = 3;` and `let is = true;` are allowed. The same holds for the words of the low-level syntax: `union` (before a name and `{` at the start of a declaration), `packed` (directly before `struct` or `union`), `align` (as `align(N)` in front of a declaration or a field) and `asm` (followed by an architecture name, at the start of a statement); `let union = 2;`, `var asm = 0;` and `fn align(n: i64) i64` all stay legal. In the same way `trait` and `impl` are keywords only at the start of a top-level declaration, `dyn` only between `*` and a trait's name in a type, and `Self` only inside a trait or an impl (see [Traits](#traits)). In a [pattern](#patterns), the name `_` matches anything and binds nothing. The type names (`i64`, `bool`, `void`, ...), the built-in functions (`print`, `printf`, `assert`, `syscall`, ...) and the constants `OS_MACOS`, `OS_LINUX`, `ARCH_X86_64` and `ARCH_AARCH64` are not keywords; see [section 14](#14-imports-and-the-global-namespace) for what can shadow them.

### Integer literals

```text
42    1_000_000    0x2A    0xff_ff    0b1010_1010    0o755
```

A decimal literal is digits; `0x`/`0X` starts hexadecimal, `0b`/`0B` binary and `0o`/`0O` octal. Underscores may appear anywhere among the digits and are ignored. There are no type suffixes: a letter or `_` directly after a literal is an error (`10u8`, `1.5f`). There is no leading-zero octal: `017` is seventeen.

The value of an integer literal must fit in 64 bits unsigned (at most `0xFFFF_FFFF_FFFF_FFFF`), or it is an error. Literals have no sign; `-5` is the negation operator applied to `5` (which matters for [typing](#literal-typing)).

Right after a `.`, a number is read as plain decimal digits only: it numbers an element of a [tuple](#tuples), so `t.0.1` is `t`, `.`, `0`, `.`, `1` and not `t.` followed by the float `0.1`.

### Floating-point literals

```text
3.14    0.5    1e9    2.5e-3    6.02E23    1_000.5
```

A float literal is digits, then either a fraction (`.` followed by at least one digit), an exponent (`e` or `E`, an optional sign and digits), or both. Both sides of the point need digits: `.5` and `5.` are not float literals (`5.` is `5` followed by the field operator `.`). `1e3` is a float, not an integer. The value is converted with C's `strtod`, so it is the nearest `f64`.

### Character literals

A character literal is one byte between single quotes: `'a'`, `'\n'`, `'\x7f'`. Its value is that byte, an integer of type `u8` unless the context asks for another integer type. A character literal holds exactly one byte: `'é'` (two bytes of UTF-8) is an error.

### String literals

A string literal is a sequence of bytes between double quotes: `"hello\n"`. It may not contain a raw newline. Its value is a pointer of type `*u8` to a read-only copy of the bytes followed by a zero byte. Identical literals in a program share one copy. A string may contain `\0`; the stored bytes include it, but anything that looks for the terminating zero (such as `print`) stops there. There is no concatenation of adjacent literals.

### Escape sequences

In character and string literals:

| Escape | Byte |
| --- | --- |
| `\n` | 10, newline |
| `\t` | 9, tab |
| `\r` | 13, carriage return |
| `\0` | 0 |
| `\e` | 27, escape (for terminal colour codes) |
| `\\` `\"` `\'` | the character itself |
| `\xHH` | the byte with hexadecimal value `HH` (exactly two hex digits) |

Any other backslash sequence is an error.

### Operators and punctuation

```text
+  -  *  /  %  &  |  ^  ~  !  <<  >>  &&  ||
==  !=  <  <=  >  >=
=  +=  -=  *=  /=  %=  &=  |=  ^=  <<=  >>=
(  )  {  }  [  ]  ,  ;  :  .  ..  ..=  =>
```

The lexer takes the longest match, so `a<<=b` is `a <<= b`, `x..y` is a range and `x..=y` an inclusive range.

## 3. Program structure

A program is one or more source files. The file given on the command line is parsed after the runtime library `lib/std/core.mg` (which is left out with `--no-std`), and every `import` pulls in another file, once. All the declarations of all the files form one program.

At the top level a file contains only declarations:

| Declaration | Example |
| --- | --- |
| import | `import "std/fs";`, `import "geom" as geom;` |
| function | `fn add(a: i64, b: i64) i64 { return a + b; }` |
| method | `fn Point.len(self: *Point) f64 { ... }` |
| struct | `struct Point { x: f64, y: f64 }` |
| enum | `enum Color { Red, Green = 5, Blue }` |
| enum with payloads | `enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }` |
| type alias | `type Bytes = []u8;` |
| constant | `const LIMIT = 1024;` |
| global variable | `var counter: i64;` |
| generic function, struct, enum, method, alias | `fn max[T](a: T, b: T) T { ... }`, `struct Pair[A, B] { ... }`, `enum Option[T] { None, Some(T) }` |
| trait | `trait Shape { fn area(self: *Self) f64; }` |
| impl | `impl Shape for Circle { fn area(self: *Circle) f64 { ... } }` |

Any declaration but an import or an impl may start with `priv`, which makes it [private to its file](#private-declarations-priv).

`let` is not allowed at the top level (use `const` or `var`), and there are no nested functions. Declarations can come in any order and can refer to each other freely: the compiler collects all type names, constants and function signatures before it looks at any function body (`gen_module()` in `gen.c`).

Every program needs a function `main`; see [section 12](#12-program-entry-and-exit).

## 4. Types

### Integer types

| Type | Size | Range |
| --- | --- | --- |
| `i8` | 1 | -128 to 127 |
| `i16` | 2 | -32 768 to 32 767 |
| `i32` | 4 | -2^31 to 2^31 - 1 |
| `i64` | 8 | -2^63 to 2^63 - 1 |
| `u8` | 1 | 0 to 255 |
| `u16` | 2 | 0 to 65 535 |
| `u32` | 4 | 0 to 2^32 - 1 |
| `u64` | 8 | 0 to 2^64 - 1 |

`isize` is another name for `i64` and `usize` for `u64` (they are the same types, not distinct ones). Signed integers are two's complement. Alignment equals size.

### Floating-point types

`f32` and `f64` are IEEE 754 single and double precision (4 and 8 bytes). Arithmetic uses the SSE2 scalar instructions, rounding to nearest, without trapping: division by zero gives an infinity or NaN.

### `bool`

`bool` has the values `true` and `false`, stored as one byte holding 1 or 0. It is not an integer type: arithmetic on it is an error, and conditions must be `bool`. It supports `==`, `!=`, `!`, `&&`, `||` and the non-short-circuit `&`, `|`, `^`.

### `void`

`void` is the "no value" type. A function without a return type returns `void`. The only other use of `void` is `*void`, the untyped pointer. Variables, parameters, fields and array elements cannot have type `void`.

### Pointers: `*T`

A pointer holds a 64-bit address. `*T` points at a `T`; `**T` at a `*T`. `*void` is the generic pointer: it converts implicitly to and from every other pointer type, but it cannot be dereferenced or indexed (cast it first). Pointer arithmetic on `*void` counts in bytes.

`null` is the address 0, of any pointer or function type.

### Arrays: `[N]T`

An array of `N` elements of type `T`, laid out one after another. `N` must be a [compile-time integer constant](#10-constants-and-compile-time-evaluation) and not negative; `[0]T` is allowed and has size 0. Arrays are values: assigning, passing or returning an array copies every element. `[3][4]i32` is an array of three `[4]i32`.

A pointer to an array, `*[N]T`, converts implicitly to `*T` (a pointer to its first element) and to the slice `[]T`, and can be indexed directly: if `p: *[N]T`, `p[i]` is element `i` of the array. `a.len` is the length `N`, for an array and for a pointer to one (it is a value, not a compile-time constant: it cannot be used as an array length or in a `const`). Indexing an array is [bounds-checked](#bounds-checks).

### Slices: `[]T`

A slice is a view of consecutive elements that live somewhere else: a pointer and a length, laid out as `{ ptr: *T, len: i64 }` (16 bytes, alignment 8). It is a value like a small struct: assigning or passing a slice copies the two words, never the elements, and it does not own the memory it points into.

- **Making one.** `x[lo..hi]` is the elements `lo` to `hi - 1` of `x`; `x[lo..]` runs to the end, `x[..hi]` starts at 0, `x[..]` is everything. `x` may be an array, a pointer to an array or a slice; the bounds are checked (`0 <= lo <= hi <= length`). On a raw pointer `p: *T`, `p[lo..hi]` needs both ends and only `lo <= hi` is checked. `&array` converts to a slice wherever one is expected, and a string literal becomes a `[]u8` (without its terminating zero) where the context asks for one.
- **Using one.** `s.len` (`i64`) and `s.ptr` (`*T`) read the two parts; both are read-only (to shrink a slice, take a slice of it: `s = s[1..];`). `s[i]` reads or writes element `i`, bounds-checked; the elements are always writable, even through a `let` slice. `for x in s` visits the elements, and `print` prints a `[]u8` as text.
- Slices nest (`[][]u8`), can be fields, array elements, globals, parameters and results. There is no `==` on slices, no slice of `void`, and no cast between slice types other than to the same type.

```rust
fn sum(xs: []i64) i64 {
    var total = 0;
    for x in xs { total += x; }
    return total;
}

var table: [5]i64 = [1, 2, 3, 4, 5];
var middle: []i64 = table[1..4];          // a global slice: constant bounds

fn main() {
    var a = [10, 20, 30, 40, 50, 60];
    let mid = a[1..4];                    // 20 30 40: the end is excluded
    println(sum(&a), " ", sum(mid), " ", sum(a[4..]), " ", sum(a[..0]), " ", sum(middle));
    mid[0] = 21;                          // writes a[1]: a slice shares the array's memory
    let tail = mid[1..];                  // a slice of a slice
    println(a[1], " ", mid.len, " ", tail.len, " ", tail[0], " ", mid.ptr == &a[1], " ", a.len);

    let word: []u8 = "hello, world";      // a string literal as a []u8
    println(word[7..], " has ", word[7..].len, " bytes; sizeof([]u8) = ", sizeof([]u8));
    let c: *u8 = "C string";              // still a *u8 where no slice is wanted
    println(c[2..strlen(c)]);             // slicing a raw pointer needs both ends
}
```

```text
210 90 110 0 9
21 3 2 30 true 6
world has 5 bytes; sizeof([]u8) = 16
string
```

### Type aliases

`type Name = T;` at top level gives a type a second name. It is the same type, not a new one: a `Celsius` declared as `type Celsius = f64;` mixes freely with `f64`. Aliases may name any type, may be used before they are declared, and may refer to types declared later (`type NodeRef = *Node;`). An alias of a struct shares its literals and methods (`Alias { ... }`, and `fn Alias.m` declares a method of the struct); an alias of an enum shares its members. An alias defined in terms of itself (`type A = *A;`) is an error.

### Structs

```rust
struct Packet {
    kind: u8,
    length: u16,
    payload: *u8,
}
```

A struct is a value type made of named fields. Fields are separated by `,` or `;` (a trailing separator is allowed). The layout is C's: fields in declaration order, each at the next offset that is a multiple of its alignment; the struct's alignment is the largest field alignment and its size is rounded up to a multiple of it. So `Packet` has `kind` at 0, `length` at 2, `payload` at 8, and size 16. A struct cannot contain itself by value (error: use a pointer); it can contain a pointer to itself. Field names must be distinct.

Two struct types are the same only if they are the same declaration (nominal typing), or, for a [generic](#generics) struct, the same declaration with the same type arguments. All other types are compared structurally: `*[4]u8` written in two places is the same type.

### Unions

```rust
union Bits { f: f64, u: u64, b: [8]u8 }
```

A union is declared like a struct, with `union` instead of `struct`, and is untagged: every field starts at offset 0, so the fields share their bytes, and reading a field reinterprets the bytes that were last written, through whichever field. Its size is that of its largest field, rounded up to a multiple of its alignment, the largest field alignment (exactly C's `union`). A union literal names at most one field, `Bits { u: 1 }`; the bytes that field does not cover are zero, and `Bits {}` is all zero. Unions can be generic (`union Pair[T] { a: T, b: [2]u32 }`), have methods, and be fields, elements, parameters, results and globals; like structs they cannot be compared with `==`. Nothing records which field was written last (there is no tag): that is the programmer's business.

<!-- check: name=bits.mg -->
```rust
union Bits { f: f64, u: u64, b: [8]u8 }

fn main() {
    var x = Bits { f: 1.5 };
    printfln("{:x} {} {}", x.u, x.b[7], sizeof(Bits));
    x.u = 0x4000000000000000;
    println(x.f);
}
```

```text
3ff8000000000000 63 8
2
```

### Packed structs and explicit alignment

```rust
packed struct Header { tag: u8, len: u32, crc: u16 }   // tag at 0, len at 1, crc at 5; size 7, alignment 1
align(16) struct Vec4 { x: f32, y: f32, z: f32, w: f32 }  // alignment 16
struct Mixed { a: u8, align(8) b: u16 }                 // b at 8; size 16, alignment 8
align(64) var ring: [256]u8;                            // a global on a 64-byte boundary
```

`packed` before `struct` (or `union`) removes all padding: every field's alignment becomes 1, so each field follows the previous one directly, and the struct's alignment is 1. Fields of a packed struct can be read and written at any address, also through pointers to them (`&h.len` is a `*u32` that may be unaligned) and as elements of arrays; both processors load and store unaligned scalars correctly. This is C's `__attribute__((packed))`.

`align(N)` raises an alignment; `N` is a compile-time integer that is a power of two from 1 to 4096:

- in front of a `struct` or `union`: the type's alignment becomes N (and its size a multiple of N), like `__attribute__((aligned(N)))` in C. It cannot lower the natural alignment (error), except that `align(N) packed struct` sets it.
- in front of a field: the field starts at a multiple of N, like C's `_Alignas(N)` on a member. In a packed struct it sets that one field's alignment (which can then be anything).
- in front of a global `var`: the variable's address is a multiple of N (up to 4096).
- in front of a local `var` or `let`: its stack slot is aligned to N, which can be at most 16 (the stack is aligned to 16 bytes, no more); a local of a type whose alignment is above 16 is an error too ("make it a global or allocate it").

`alignof(T)` and `offsetof(T, field)` are the alignment of a type and the offset of a field, compile-time `i64` constants. The layouts are C's: `tests/check_layout.sh` compares a program full of unions, packed structs and aligned types with the same declarations compiled by clang.

<!-- check: name=layout.mg -->
```rust
packed struct Header { tag: u8, len: u32, crc: u16 }
struct Mixed { a: u8, align(8) b: u16 }
align(64) var ring: [256]u8;

fn main() {
    println(sizeof(Header), " ", alignof(Header), " ", offsetof(Header, crc));
    println(sizeof(Mixed), " ", alignof(Mixed), " ", offsetof(Mixed, b));
    var hs: [2]Header;
    hs[1].len = 0x01020304; // at offset 8: not aligned to 4
    println(hs[1].len, " ", (&ring as u64) % 64 == 0);
}
```

```text
7 1 5
16 8 8
16909060 true
```

### Enums

```rust
enum Color { Red, Green = 5, Blue }
```

An enum declares named `i32` constants, written `Color.Red`. Members count up from 0; a member with `= value` (any compile-time integer expression) restarts the count there, so `Color.Blue` is 6. Duplicate values are allowed, duplicate names are not.

The enum's name is a synonym for `i32`: `Color` and `i32` are the same type, and any `i32` value may be stored in a `Color`. A member such as `Color.Red` is an `i32` constant (not a literal that adapts; see [literal typing](#literal-typing)). Enums cannot have methods. (An enum whose members carry values is a different kind of type: see the next section.)

### Enums with payloads

```rust
enum Shape {
    Circle(f64),             // a payload of one or more types, in parentheses
    Rect { w: f64, h: f64 }, // a payload of named fields
    Empty,                   // no payload
}
```

An enum in which at least one member (a *variant*) has a payload, or which has [type parameters](#generics) (`enum Option[T] { None, Some(T) }`), is an **enum with payloads**, also called a sum type or tagged union: a value of it is exactly one of the variants, together with that variant's payload. Payload fields are separated by `,`; a payload cannot be empty (`Circle()` is an error: write `Circle`). Variants cannot have `= value`, their names must be distinct, and a method of the enum cannot have a variant's name. Without payloads and type parameters an enum is the plain `i32` enum of the previous section, exactly as before.

An enum with payloads is a new type, like a struct: two such types are the same only if they are the same declaration (with the same type arguments, for a generic one). Values are built by naming the variant through the type:

| Variant | Value |
| --- | --- |
| no payload | `Shape.Empty` |
| payload in parentheses | `Shape.Circle(2.0)`: one value per payload type, each converted as a call argument |
| named fields | `Shape.Rect { w: 1.0, h: 2.0 }`: as a struct literal; fields not given are zero |

The type may be written any way that names it: through an alias (`type S = Shape;` then `S.Empty`), a module (`geo.Shape.Empty`) or with type arguments (`Option[i64].None`). A generic enum written *without* type arguments takes them from the type the context expects (`let n: Option[u8] = Option.Some(7);`: the `7` is a `u8`; `return Option.None;` in a function that returns `Option[*u8]`), and otherwise infers them from the payload as a [generic call](#generics) does (`Option.Some(3)` is an `Option[i64]`); `Option.None` with no expected type is an error that asks for `Option[...].None`. A variant used in the wrong form is an error that says the right one (`Shape.Circle` without its payload, `Shape.Empty(...)`, `Shape.Rect(...)`).

The payload is reached with [`match`](#match) or [`is`](#is-testing-a-pattern), never as a field (`s.w` is an error). Enums with payloads can have [methods](#methods) and static functions like structs (`fn Shape.area(self: *Shape) f64`, `fn Option[T].unwrap(self: Option[T]) T`), are copied, passed and returned by value like structs, and may be used in arrays, struct fields, globals and other payloads; an enum cannot contain itself by value (`enum List { Nil, Cons(i64, List) }` is an error: use a pointer, `Cons(i64, *List)`). `==`, `<`, `print`, `{}` and the other operators apply to them when the enum implements the matching [trait](#traits); `impl Eq for Shape {}` and `impl Display for Shape {}` give it [derived](#traits) ones (the tag, then the payload). A global variable may be initialized with a variant whose payload values are constants (`var g: Option[i64] = Option.Some(42);`).

**Layout.** The **tag**, the index of the variant in declaration order (from 0), comes first: a `u8`, or a `u16` (a `u32`) for an enum with more than 256 (65536) variants. The payload area follows, at the first offset after the tag that is aligned for the most aligned payload field of all the variants; each variant's payload is laid out there like a C struct of its fields. The alignment of the whole is the largest of the tag's and the payload fields', and the size is rounded up to it. This is exactly C's

```c
struct Shape {
    uint8_t tag;                                  /* 0 Circle, 1 Rect, 2 Empty */
    union { double Circle; struct { double w, h; } Rect; } payload;   /* at offset 8 */
};                                                /* size 24, alignment 8 */
```

so `sizeof(Shape)` is 24, `Option[u8]` is 2 bytes, `Option[i64]` and `Option[*T]` are 16 (there is no niche optimisation), and `Result[u8, i32]` is 8. The bytes of the payload area that the current variant does not use, and padding, have unspecified contents. The zero value (`var s: Shape;`, a zero-filled global) is the first variant with a zeroed payload, which is why `std/option` lists `None` first.

### Function types: `fn(A, B) R`

A function type holds the address of a function with exactly those parameter and return types; leave out `R` for a function that returns nothing. Parameter names may be written for documentation and are ignored: `fn(x: i64, y: i64) bool` is the same type as `fn(i64, i64) bool`. A function value is 8 bytes. Function types compare structurally.

### Tuples: `(A, B, ...)`

A tuple type groups two or more values of possibly different types without declaring a struct: `(i64, *u8)`, `(f64, f64, bool)`, `((i64, i64), u8)`. Tuple types are structural: `(i64, *u8)` written anywhere is the same type, and two tuple types are equal when they have the same element types in the same order; `type Pair = (i64, i64);` gives one a name. There are no tuples of zero or one element: `(T)` and `()` are errors (a function that returns nothing simply has no result type).

A tuple is laid out exactly like a C struct of its elements, in order: `(u8, i64, u16)` is `struct { uint8_t _0; int64_t _1; uint16_t _2; }`, 24 bytes with alignment 8 and the elements at offsets 0, 8 and 16. It is passed and returned like a struct, so `fn divmod(a: i64, b: i64) (i64, i64)` returns two values. Tuples can be type arguments (`Option[(i64, i64)]`, `Vec[(i64, *u8)]`), array elements and struct fields. [Tuples](#tuples) under expressions shows literals, `t.0`, destructuring and comparison. A tuple has no methods, and `print` cannot print it (print its elements).

### Closure types: `|A, B| R`

A closure is a function together with copies of the variables it uses from the function it is written in (see [Closures](#closures)). Its type is written like the closure's parameter list, followed by the result type if there is one: `|i64, i64| bool`, `|*Button|` (no result), `|| i64` (no parameters). Closure types compare structurally, like function types, and an alias can name one (`type Handler = |i64|;`; a closure type whose first parameter is itself a closure type needs one: `| |i64| i64 | ...` would read `| |` as an empty parameter list).

A closure value is 64 bytes with alignment 8: the address of its code, then 56 bytes holding the captured values (`CLOSURE_ENV_BYTES` in `gen.c`; [Closures](#closures) explains the size). It is passed, returned, copied and stored like a struct; nothing in it points into a stack frame and nothing has to be freed. The zero value (`var f: |i64| i64;`, a zeroed field) has no code: `f == null` is true, and calling it crashes like calling a null `fn`.

The plain function type `fn(A) R` and the closure type `|A| R` are different types. Every `fn(A) R` value converts implicitly to `|A| R` (a closure that captured nothing), so a parameter of closure type takes functions, function values and closures alike. A closure never converts to `fn(A) R`: a plain function pointer has no room for captured values.

### Trait objects: `*dyn Trait`

`*dyn Shape` is a pointer to a value of *any* type that implements the [trait](#traits) `Shape`, together with what is needed to call the trait's functions on it: a **trait object**. A pointer `*T` converts to it implicitly wherever a value is converted (an initializer, an assignment, an argument, a `return`, a field or an array element), when `T` implements the trait; `null` converts to an empty one. Calling a function of the trait on it, `s.area()`, calls the implementation of whatever type the value has (dynamic dispatch), so one array, slice or `Vec` can hold values of different types:

```rust
trait Shape {
    fn area(self: *Self) f64;
    fn name(self: *Self) *u8 { return "shape"; }
}
struct Circle { r: f64 }
struct Square { side: f64 }
impl Shape for Circle {
    fn area(self: *Circle) f64 { return 3.0 * self.r * self.r; }
    fn name(self: *Circle) *u8 { return "circle"; }
}
impl Shape for Square { fn area(self: *Square) f64 { return self.side * self.side; } }

fn largest(shapes: []*dyn Shape) *dyn Shape {
    var best = shapes[0];
    for s in shapes { if s.area() > best.area() { best = s; } }   // calls through the vtables
    return best;
}

fn main() {
    var c = Circle { r: 1.0 };
    var q = Square { side: 2.0 };
    var all: [2]*dyn Shape = [&c, &q];        // *Circle and *Square convert to *dyn Shape
    let big = largest(&all);
    println(big.name(), " ", big.area(), " ", sizeof(*dyn Shape));
    let d: *dyn Display = &q.side;            // the built-in types implement std's traits
    println(d);
}
```

```text
shape 4 16
2
```

- A value of `*dyn Trait` is two words, 16 bytes with alignment 8: the data pointer, then the address of the type's **vtable** for the trait (see [Traits](#traits) and [internals](internals.md#traits-and-dynamic-dispatch)). It is copied, passed and returned like a slice; the value it points to is not copied.
- Only the functions whose receiver is `self: *Self`, and which use `Self` nowhere else in their signature, can be called through it (they are the ones in the vtable); calling another is an error that says why. `print`, `println` and `{}` work on a `*dyn Display`.
- `d == null` and `d != null` test the data pointer; `==` and `!=` between two values of the same `*dyn` type compare both words. There are no other operators, no casts from `*dyn` back to `*T`, and a `*dyn Trait` does not itself satisfy the bound `T: Trait`.

### Sizes and alignment

| Type | Size | Alignment |
| --- | --- | --- |
| `bool`, `i8`, `u8` | 1 | 1 |
| `i16`, `u16` | 2 | 2 |
| `i32`, `u32`, `f32` | 4 | 4 |
| `i64`, `u64`, `f64`, `*T`, `fn(...)` | 8 | 8 |
| `[]T`, `*dyn Trait` | 16 | 8 |
| `[N]T` | N × size of T | alignment of T |
| `(A, B, ...)` | as the C struct of the elements | largest element alignment |
| `\|A\| R` (a closure) | 64 | 8 |
| struct | see above | largest field alignment |
| enum with payloads | tag, then the payload area (see [above](#enums-with-payloads)) | largest of the tag's and the payload fields' |
| union | largest field, rounded up to the alignment | largest field alignment |
| `packed` struct or union | sum of the fields (union: largest) | 1 |
| with `align(N)` | rounded up to a multiple of N | at least N |

Global arrays and structs of 16 bytes or more are additionally aligned to 16 bytes. No object may be 2 GiB or larger: a type of that size is an error ("objects are limited to 2 GiB"), as is a struct whose layout depends on its own size (`struct S { a: [sizeof(S)]u8 }`).

## 5. Values, objects and memory

**Scalars** are integers, floats, `bool`, pointers and function values. **Aggregates** are arrays, structs, slices, tuples and closures. Both are values: there is no reference type, and `let b = a;` copies `a` whatever its type.

**Places** are the expressions that denote memory and can be assigned to or have their address taken: a variable, `*p`, `a[i]` and `s.f` (when their base is a place). Everything else is a temporary value.

**Mutability.** A place is assignable if it is:

- a variable declared with `var` (local or global), or a field or element of one;
- anything reached through a pointer or a slice: `*p`, `p[i]` with `p` a pointer, `p.f` with `p` a pointer to a struct, `s[i]` with `s` a slice.

`let` bindings, function parameters, `for` loop variables (including the element variable of a for-each), constants, the `len` and `ptr` of a slice, the `len` of an array, and temporaries (such as the result of a call) are not assignable, nor are their fields and elements. There are no read-only pointers: `let p = &x;` only makes `p` itself read-only, not `x`. One gap in the rule is method calls: `v.m()` passes `&v` to a method whose receiver is `*T` even when `v` is a `let` binding, so the method can change it.

**Initialization.** A local variable declared without an initializer is zero-filled (`var n: i64;` is 0, `var buf: [64]u8;` is 64 zero bytes). `= undefined` leaves it uninitialized, which saves the time of zeroing a large buffer; reading it before writing gives whatever was in that memory. `let` must have an initializer. Global variables are always zero-filled or initialized from constants before the program starts.

**Storage.** A scalar local whose address is never taken lives in a register, and so do the pointer and length of a local slice whose address is never taken; aggregates and scalars whose address is taken (`&x`, `&x.f`, `&x[i]` anywhere in the function) live in the function's stack frame. Globals live in the executable's data section (`.data`/`.bss`). Heap memory comes from `alloc` in `std/core` (the allocator is described in [The heap](heap.md)). The stack is the one the operating system gives the process (typically 8 MB); running past it crashes.

**Lifetime.** A local lives until its function returns. A pointer or slice to it that outlives the call dangles; using it is undefined behaviour. The compiler does not track lifetimes.

## 6. Declarations

### Functions

```text
FnDecl = "fn" Ident [ "." Ident ] "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .
Param  = Ident ":" Type .
```

A function has typed parameters and an optional return type. Parameters are immutable inside the body. A function with a return type must end every path with `return value;`; if control can reach the end of the body, it is an error ("can reach its end without returning a value"). The compiler decides this from the control-flow graph, so a body ending in `loop { }` without `break`, or in `if c { return 1; } else { return 2; }`, needs no final `return`.

Any number of parameters is allowed. Functions are not overloaded: one name, one function.

### Methods

A function named `Type.name`, where `Type` is a struct or an [enum with payloads](#enums-with-payloads), is a method of that type. It is an ordinary function in every other way: it can be called as `Type.name(args)`, used as a value `Type.name`, and its name in the executable's symbol table is `Type.name`.

If its first parameter has type `*Type` or `Type`, it can also be called with method syntax: `v.name(args)` passes `&v` (for `*Type`) or a copy of `v` (for `Type`) as the first argument. `v` may itself be a pointer to the struct; then that pointer is passed (or the struct it points to is copied). A method cannot have the same name as a field of its struct.

```rust
struct Counter { n: i64, step: fn(i64) i64 }

fn add_one(x: i64) i64 { return x + 1; }

fn Counter.new() Counter { return Counter { step: add_one }; }
fn Counter.tick(self: *Counter) { self.n = self.step(self.n); }   // `step` is a field: called through it
fn Counter.value(self: Counter) i64 { return self.n; }            // receives a copy

fn main() {
    var c = Counter.new();
    c.tick();
    c.tick();
    let p = &c;
    p.tick();                       // through a pointer
    Counter.tick(&c);               // the same call, spelled out
    println(c.value(), " ", Counter.value(c));
}
```

```text
4 4
```

When `v.name(...)` is written and the struct has a **field** `name` of function type, the field is called (with exactly the arguments written); otherwise the method `Type.name` is called.

### Structs and enums

See [Types](#structs) and [enums with payloads](#enums-with-payloads). They are only allowed at the top level.

### Constants

```text
ConstDecl = "const" Ident [ ":" Type ] "=" Expr ";" .
```

A constant names a compile-time value. Its initializer may use literals, other constants, enum members, `sizeof`, `OS_MACOS`/`OS_LINUX`, function names, the arithmetic, bitwise, comparison and logical operators, `as`, and struct and array literals built from those; not variables, calls, `&` or `*`. A constant defined in terms of itself is an error. A constant that names a function can be called like the function (`const F = twice; F(2)`).

A constant without a type annotation whose value is a number behaves like a literal: it takes the type its context asks for. With an annotation it has exactly that type.

```rust
const KB = 1024;          // untyped: adapts like a literal
const MASK: u8 = 0x0f;    // always u8
const GREETING = "hi";    // a *u8
const SCALE = 2.5;

struct Pair { a: i64, b: i64 }
const ORIGIN = Pair { a: 1, b: 2 };

fn main() {
    let small: u16 = KB;            // KB is a u16 here
    let big: i64 = KB * KB;
    let f: f32 = SCALE;
    var bits: u8 = 0xab;
    bits &= MASK;
    println(small, " ", big, " ", f, " ", bits, " ", GREETING, " ", ORIGIN.a + ORIGIN.b);
}
```

```text
1024 1048576 2.5 11 hi 3
```

Constants have no address: `&KB` and `KB = 2` are errors. A struct or array constant is rebuilt where it is used.

### Global variables

```text
GlobalVar = "var" Ident ( ":" Type [ "=" Expr ] | "=" Expr ) ";" .
```

A global variable lives for the whole run of the program. Its initializer must be a compile-time constant of its type:

- integers, floats and booleans: any constant expression, evaluated exactly as it would be in code, in the global's type (so a literal that does not fit, `var g: u8 = 300;`, is an error, and `var g: u8 = 255 + 1;` wraps to 0); integer constants are accepted for float globals;
- pointers: `null`, a string literal (for `*u8`, `*i8` or `*void`), or `&g` for another global `g`;
- function types: `null` or the name of a function (`f`, `&f` or `Type.method`);
- arrays: an array literal of such constants, which may be shorter than the array (the rest is zero);
- slices: a string literal (for `[]u8`), `&g` for a global array `g`, or `g[lo..hi]` with constant bounds;
- structs: a struct literal of such constants (missing fields are zero).

Without an initializer, or with `= undefined`, the variable is zero. Without a type, the type comes from the initializer: `i64` for an integer constant, `f64` for a float, `bool`, or `*u8` for a string literal; anything else needs an annotation.

A struct literal is not one of the forms whose type can be inferred, so a struct global needs its type written:

<!-- check: error="cannot infer the type of global `cfg`" -->
```rust
struct Config { name: *u8, retries: i32 }
var cfg = Config { name: "default", retries: 3 };
fn main() { println(cfg.retries); }
```

With the annotation it compiles. A larger example:

```rust
struct Config { name: *u8, retries: i32, ratio: f64 }

fn twice(x: i64) i64 { return 2 * x; }

var count = 10;                                // i64
var table: [8]u16 = [1, 1, 2, 3, 5];
var cfg: Config = Config { name: "default", retries: 3 };
var handler: fn(i64) i64 = twice;
var where: *i64 = &count;

fn main() {
    *where += 1;
    println(count, " ", table[4], " ", table[7], " ", cfg.name, " ", cfg.retries, " ", handler(21));
}
```

```text
11 5 0 default 3 42
```

### Local variables

```text
LocalDecl = ( "let" | "var" ) Ident [ ":" Type ] [ "=" ( Expr | "undefined" ) ] ";"
          | ( "let" | "var" ) TuplePat [ ":" Type ] "=" Expr ";" .
TuplePat  = "(" ( Ident | TuplePat ) "," ( Ident | TuplePat ) { "," ( Ident | TuplePat ) } [ "," ] ")" .
```

`let` declares an immutable binding and needs an initializer. `var` declares a mutable one. Either the type or the initializer (or both) must be given; with both, the initializer must have that type (after [literal typing](#literal-typing) and the [implicit conversions](#implicit-conversions)). `= undefined` is only allowed with `var` and a type.

A local is visible from the end of its declaration to the end of the enclosing block. A declaration may reuse a name already visible, in the same block or an outer one: the new variable **shadows** the old one from then on, and the initializer still sees the old one (`let x = x + 1;`). Locals may also shadow functions, globals and constants.

**Destructuring.** `let (q, r) = divmod(17, 5);` takes a [tuple](#tuples) apart: the value must be a tuple with as many elements as the pattern (nested patterns take nested tuples apart: `let ((a, b), c) = t;`), and each name gets a copy of its element. `_` skips an element. With `var` all the names are mutable. With `: T` the value is converted to `T` first. A name may appear only once in the pattern; `align(N)` cannot be put in front.

### Local functions

```text
LocalFn = "fn" Ident "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .     (* a statement *)
```

A function declared inside a function body is a [closure](#closures) with a name: it can use the local variables and parameters of the functions around it (it captures copies of them where it is declared), and inside its own body its name calls it, so it can be recursive. After the declaration the name is an immutable local, visible to the end of the block: a plain `fn` value if the function captures nothing, else a closure. Its parameters and result are written as in a top-level declaration.

```rust
fn count_paths(n: i64) i64 {
    fn walk(i: i64) i64 {          // uses n; calls itself
        if i == n { return 1; }
        if i > n { return 0; }
        return walk(i + 1) + walk(i + 2);
    }
    return walk(0);
}

fn main() { println(count_paths(10)); }
```

```text
89
```

A local function cannot be generic, cannot use its own name as a value inside its body (only call it), cannot be called by a closure written inside it, and two local functions cannot call each other: declare such functions at the top level.

### Generics

A function, a struct, an [enum with payloads](#enums-with-payloads), a method or a type alias can take **type parameters**, written in square brackets after its name. Each use with particular types (an *instantiation*) gets its own copy of the code, compiled for those types (*monomorphization*), so generic code is as fast as code written for one type and nothing of it remains at run time.

```text
FnDecl     = "fn" Ident [ TypeParams ] [ "." Ident [ TypeParams ] ] "(" ... ")" [ Type ] Block .
StructDecl = "struct" Ident [ TypeParams ] "{" ... "}" .
EnumDecl   = "enum" Ident [ TypeParams ] "{" ... "}" .        (* an enum with payloads *)
TypeAlias  = "type" Ident [ TypeParams ] "=" Type ";" .
TypeParams = "[" TypeParam { "," TypeParam } [ "," ] "]" .      (* TypeParam: a name, with bounds: see below *)
```

```rust
fn max[T](a: T, b: T) T {
    if a > b { return a; }
    return b;
}

struct Pair[A, B] { first: A, second: B }

fn Pair[A, B].swap(self: *Pair[A, B]) Pair[B, A] {
    return Pair[B, A] { first: self.second, second: self.first };
}

type Grid[T] = [2][2]T;

fn main() {
    let small: u8 = 200;
    println(max(3, 9), " ", max(small, 7), " ", max[f32](1.5, 2.5));
    var p = Pair[i64, *u8] { first: 1, second: "one" };
    let q = p.swap();
    println(q.first, " ", q.second);
    var g: Grid[bool];
    g[1][0] = true;
    println(g[1][0], " ", sizeof(Pair[u8, i64]), " ", sizeof(Grid[i32]));
}
```

```text
9 200 2.5
one 1
true 16 16
```

**Type arguments.** `Name[A, B]` names an instance: `Pair[i64, *u8]` is a struct type, `max[f32]` a function. Square brackets are used because `<` and `>` are comparison operators. In a type, a name followed by `[` always takes type arguments. In an expression, `name[...]` holds type arguments when `name` is a generic function or a generic struct (and no local variable of that name hides it), and is indexing otherwise; an argument that can only be a type (`[]u8`, `[4]i64`, `*[4]u8`, `fn(i64) bool`) may be written there too, so `f[[]u8](s)` is a call of an instance, not an index. A generic struct's literal is `Pair[i64, bool] { first: 1, second: true }`; without the brackets, `Pair { ... }` takes its type arguments from the type the context expects (`let p: Pair[i64, bool] = Pair { ... };`), and is an error anywhere else.

**Inference.** A call of a generic function may leave out the type arguments: they are inferred from the arguments, matching each parameter type against the type of its argument (`T` against anything; `*T`, `[]T`, `[N]T`, `fn(T) U` and `Pair[T, U]` against the same shape; a `*[N]T` argument against a `[]T` parameter). The arguments are matched from left to right, except that literals (and untyped constants, `sizeof` and `null`) wait until another argument has fixed the type: `max(small, 7)` above is `max[u8]`, and so is `max(7, small)`. When only literals determine a parameter, it gets the literal's default type (`max(3, 9)` is `max[i64]`). A static function of a generic struct infers the struct's arguments the same way: `Pair.new(1, "one")` for a `fn Pair[A, B].new(a: A, b: B) Pair[A, B]`. Nothing is inferred from the result type; a parameter that cannot be inferred is an error that asks for explicit arguments (`make[i64]()`). A generic function used as a value needs its arguments: `let f = max[i64];`.

**Methods.** `fn Pair[A, B].swap(self: *Pair[A, B]) ...` declares a method of the generic struct: the names in the brackets are the struct's type parameters (as many as the struct has; the names are the method's own choice), and the method exists for every instance. A method may have type parameters of its own after its name, inferred from its arguments: `fn Pair[A, B].with[C](self: *Pair[A, B], c: C) Pair[A, C]` is called as `p.with(true)`. Methods are instantiated when they are first called, so a method that does not make sense for some instance is only an error if it is called on it. A method cannot be declared for one instance only (`fn Pair[i64, i64].sum` is an error: type parameter names cannot be built-in type names).

**Checking.** A type parameter may carry [bounds](#bounds-on-type-parameters) (`fn max[T: Ord]`); a generic with bounds is also checked once where it is declared. Without bounds, a generic function is parsed when its file is read but checked only when it is instantiated, with the type arguments in place of its parameters: `max[bool](a, b)` is an error at `a > b` because `bool` has no `>`. Such an error points at the line in the generic code and is followed by notes that show where each instance was asked for, innermost first:

```text
prog.mg:3:10: error: `bool` values can only be compared with `==` and `!=`
    3 |     if a > b { return a; }
      |          ^
      = note: in `max[bool]`, instantiated at prog.mg:6:32
      = note: in `pick[bool]`, instantiated at prog.mg:9:17
```

A type parameter can be used everywhere a type can (`sizeof(T)`, `x as T`, `var t: T;`, `[]T`), and `T.name(...)` calls a static function of whatever struct type `T` is. Bounds are the checked way to ask a type argument for an operation: see [Traits](#traits).

**Instances.** There is one instance per generic and distinct list of type arguments, after aliases are resolved (`max[isize]` is `max[i64]`). A generic enum (`enum Option[T] { None, Some(T) }`) is instantiated like a generic struct, and its methods are declared and called the same way (`fn Option[T].unwrap(self: Option[T]) T`, `Option.Some(3)`). Generic struct instances are distinct struct types: `Pair[i64, u8]` and `Pair[i64, i64]` are different types, and two uses of `Pair[i64, u8]` are the same type. A generic struct may have the same name as a non-generic struct (`std/vec` has both `Vec` and `Vec[T]`); they are unrelated types, told apart by the brackets. A chain of instantiations deeper than 64 (a generic that instantiates itself with ever larger types, such as `fn f[T](x: T) { f(&x); }`) is an error.

**Names in the executable.** An instance's symbol is its name with the type arguments and without spaces: `max[i64]`, `Pair[i64,*u8].swap`. `nm`, `objdump`, mgdis and the DWARF information (`-g`) show these names (radare2 turns the brackets into underscores: `sym._max_i64_`); in gdb and lldb, quote them because of the brackets (`break 'max[i64]'`, `b "max[i64]"`). In assembly listings (`magnesium asm`), whose labels an assembler must accept, an instance is labelled with its name's other characters turned into `_` and its number added: `max_i64_.57`.

### Traits

A **trait** names functions that types can provide. A type provides them with an **impl**; generic code can then require the trait of its type arguments ([bounds](#bounds-on-type-parameters)), operators and printing on structs and enums go through std's traits, and a pointer to any type that implements a trait can be held as a [trait object](#trait-objects-dyn-trait).

```text
TraitDecl = "trait" Ident "{" { TraitFn } "}" .
TraitFn   = "fn" Ident "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] ( ";" | Block ) .
ImplDecl  = "impl" [ Ident "." ] Ident "for" [ Ident "." ] Ident [ TypeParams ] "{" { ImplFn } "}" .
ImplFn    = "fn" Ident "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .
```

```rust
trait Shape {
    fn area(self: *Self) f64;                  // required
    fn describe(self: *Self) {                 // a default: used unless the impl writes one
        println("an area of ", self.area());
    }
    fn unit() Self;                            // a static function: no receiver
}

struct Circle { r: f64 }
struct Square { side: f64 }

impl Shape for Circle {
    fn area(self: *Circle) f64 { return 3.0 * self.r * self.r; }
    fn unit() Self { return Self { r: 1.0 }; }   // `Self` is Circle here
}

fn Square.area(self: *Square) f64 { return self.side * self.side; }
fn Square.unit() Square { return Square { side: 1.0 }; }
impl Shape for Square {}                       // uses the methods declared above

fn main() {
    let c = Circle { r: 2.0 };
    c.describe();
    Square.unit().describe();
    println(Circle.area(&c), " ", Square.unit().area());
}
```

```text
an area of 12
an area of 1
12 1
```

- **Declaring.** A trait holds functions only. `fn name(...) R;` declares one that every type must provide; one with a body is a **default**, compiled for each type that does not write its own. A default is also checked once where it is written, with `Self` standing for an unknown type that implements the trait (as in a [definition check](#bounds-on-type-parameters)): it may call the trait's other functions, but not use fields. Inside a trait and an impl, `Self` is the implementing type. A function whose first parameter is `self: *Self` or `self: Self` is called with method syntax (`x.area()`); one without is a static function (`T.unit()`, `Circle.unit()`). Trait functions have no type parameters of their own, and traits are not generic.
- **Traits have a namespace of their own.** A trait is only named in bounds, impls, `*dyn` and `if T:`, so a trait and a type, function or constant may have the same name, and std's traits (`Eq`, `Ord`, `Add`, ...) take no name away from programs. A trait in a module is `m.Shape`; `priv trait` keeps it in its file. Two traits with the same name in the shared namespace are an error.
- **Implementing.** `impl Trait for Type { ... }`: the functions in the block are written without the type's name and become **methods of the type** (`Circle.area`, which is also its name in the executable), callable like any method. Each must have exactly the trait's signature with `Self` replaced by the type (parameter names are free; `self: *Self` may be spelled `self: *Circle`). A function of the trait that the block leaves out is, in this order, the type's method of that name declared elsewhere (`impl Shape for Square {}` above; its signature must match), the trait's default, a [derived](#derived-implementations) one for std's `Eq`, `Ord`, `Hash` and `Display`, or else an error for each: `` `Square` does not implement `Shape`: missing method `area` ``. A type has one method of a name, so two traits with a function of the same name share it.
- **What can implement a trait:** a struct, an enum with payloads, a built-in scalar type (`impl Shape for f64`), or every instance of a generic struct or enum: in `impl Eq for Pair[A: Eq, B: Eq] { ... }` the brackets name the type's parameters (as in `fn Pair[A, B].swap`) and their [bounds](#bounds-on-type-parameters), which an instance's arguments must meet to implement the trait. Pointer, array, slice and function types, plain enums and single instances such as `Pair[i64, i64]` cannot.
- **Coherence.** A type implements a trait at most once in the whole program, and an impl must be in the file that declares the trait or in the one that declares the type (for a built-in type, the trait's file), so two libraries cannot write impls that conflict. The built-in types implement std's traits already: `impl Eq for i64` is an error.

**std's traits** are declared in `std/core` ([std/traits](std/traits.md)) and have a meaning for the compiler:

| Trait | Function | Used by |
| --- | --- | --- |
| `Eq` | `fn eq(self: *Self, other: *Self) bool` | `==`, `!=` |
| `Ord` | `fn less(self: *Self, other: *Self) bool` | `<`, `<=`, `>`, `>=` |
| `Hash` | `fn hash(self: *Self) u64` | `std/map`'s keys |
| `Display` | `fn fmt(self: *Self, out: *FmtOut)` | `print`, `println`, `{}` |
| `Add`, `Sub`, `Mul`, `Div`, `Rem` | `fn add(self: Self, other: Self) Self` (`sub`, ...) | `+`, `-`, `*`, `/`, `%` |
| `Neg` | `fn neg(self: Self) Self` | `-x` |
| `Scalar` | (none) | implemented by the compiler for the built-in scalar types |

The built-in types implement them as their operators do: `Eq` for integers, floats, `bool`, pointers and functions; `Ord` for integers, floats and pointers; `Hash` for integers, `bool`, pointers and functions; `Display` for everything `print` prints; `Add`, `Sub`, `Mul`, `Div` and `Neg` for integers and floats, `Rem` for integers. Their methods exist when they are used (`x.hash()`, `T.less`, a vtable), as `i64.hash` and so on.

<a id="derived-implementations"></a>**Derived implementations.** An impl of `Eq`, `Ord`, `Hash` or `Display` for a struct or an enum with payloads that does not write the function (when the type has no method of that name either) gets one that the compiler writes, going through the fields in their order:

- `Eq`: equal when every field is equal (`==`); for an enum, the same variant and equal payloads.
- `Ord`: the first field that differs decides (`<`); for an enum, the variant declared first is the smaller, then the payloads are compared.
- `Hash`: the hashes of the fields combined (an enum: its tag's too).
- `Display`: `Point { x: 1, y: 2 }`, `Circle(2)`, `Rect { w: 1, h: 2 }`, `Empty`; text fields in quotes, arrays and slices as `[1, 2]`.

Every field (and payload) type must implement the trait itself, arrays element by element; otherwise the impl is an error that names the field. Pointers are compared and hashed by address; floats have no `Hash`, `bool` has no `Ord`.

```rust
enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }
impl Eq for Shape {}
impl Display for Shape {}

struct Point { x: i64, y: i64 }
impl Eq for Point {}
impl Ord for Point {}
impl Hash for Point {}
impl Display for Point {}

fn main() {
    let s = Shape.Rect { w: 1.0, h: 2.0 };
    println(s, " ", s == Shape.Rect { w: 1.0, h: 2.0 }, " ", s == Shape.Empty);
    let a = Point { x: 1, y: 2 };
    let b = Point { x: 1, y: 3 };
    printfln("{} < {}: {}; equal hashes: {}", a, b, a < b, a.hash() == Point { x: 1, y: 2 }.hash());
}
```

```text
Rect { w: 1, h: 2 } true false
Point { x: 1, y: 2 } < Point { x: 1, y: 3 }: true; equal hashes: true
```

### Bounds on type parameters

```text
TypeParams = "[" TypeParam { "," TypeParam } [ "," ] "]" .
TypeParam  = Ident [ ":" Bound { "+" Bound } ] .
Bound      = [ Ident "." ] Ident .                       (* a trait *)
```

A type parameter may require traits of its type argument: `fn max[T: Ord](a: T, b: T) T`, `fn index[K: Eq + Hash, V](...)`. Bounds can be written wherever type parameters are declared: generic functions, structs, enums, aliases, impls, and methods, both on a method's own parameters and on its struct's (`fn Vec[T: Ord].sort_ord(self: *Vec[T])` is a method only of the instances whose `T` implements `Ord`; the struct's own bounds hold in all its methods). Inside the generic, a value of type `T` can use the functions of its bounds' traits, as methods (`a.less(&b)`) or static functions (`T.unit()`), and the operators and printing they provide.

```rust
import "std/vec";

fn largest[T: Ord](xs: []T) T {
    var best = xs[0];
    for x in xs { if x > best { best = x; } }   // `>` on T: it implements Ord
    return best;
}

fn count[T: Eq + Display](xs: []T, v: T) i64 {
    var n = 0;
    for x in xs { if x == v { n += 1; } }
    printfln("{} appears {} times", v, n);
    return n;
}

struct Version { major: i64, minor: i64 }
impl Eq for Version {}
impl Ord for Version {}
impl Display for Version {}

fn main() {
    var vs = [Version { major: 1, minor: 4 }, Version { major: 2, minor: 0 }, Version { major: 1, minor: 9 }];
    println(largest(&vs), " ", largest(&[3, 8, 1]));
    count(&vs, Version { major: 1, minor: 9 });
    var v: Vec[Version];
    defer v.free();
    for x in vs { v.push(x); }
    v.sort_ord();                               // a method that needs `T: Ord`
    println(v);
}
```

```text
Version { major: 2, minor: 0 } 8
Version { major: 1, minor: 9 } appears 1 times
[Version { major: 1, minor: 4 }, Version { major: 1, minor: 9 }, Version { major: 2, minor: 0 }]
```

**Where they are checked.** Each bound is checked where the generic is instantiated: a call, `f[A]`, a type `S[A]`, a method called on an instance. A type argument that does not implement the trait is an error at that place, with a line that says what to write:

```text
prog.mg:9:20: error: `largest` requires `T: Ord`, but `Point` does not implement `Ord`
    9 |     let p = largest(&ps);
      |                    ^
      = help: add `impl Ord for Point {}` (derived: orders by the fields), or write `fn less(self: *Point, other: *Point) bool` in it
```

A generic that has bounds (its own, its struct's or its impl's) is also **checked at its definition**, once, even if nothing uses it: each type parameter then stands for an unknown type that implements exactly its bounds. On such a value the body may copy, assign, pass and return it, take its address, make pointers, arrays, slices and generic structs of its type, use `sizeof`, zero it (`var t: T;`), call the functions of its bounds' traits, use the operators they provide, print it with `Display`, and pass it to generics whose bounds its own bounds meet. Fields, casts, literals as `T` and every other operator or method are errors there, with a note that names the generic and its bounds:

```text
prog.mg:3:33: error: operator `+` cannot be applied to `T`: the type parameter `T` is not known to implement `Add` (add it to its bounds)
    3 |     for x in xs { total = total + x; }
      |                                 ^
      = note: in `sum_all`, checked for any `T: Ord`
```

A generic without bounds is checked per instance only, as before; every instance of every generic is still compiled for its own type arguments. A generic whose definition check failed is not instantiated again (its uses report nothing more).

## 7. Expressions

### Precedence and associativity

From the tightest binding to the loosest (`binprec()` and `parse_unary()` in `parse.c`):

| Level | Operators | Associativity |
| --- | --- | --- |
| 1 | `f(args)`  `a[i]`  `s.field` (postfix) | left to right |
| 2 | `-x`  `!x`  `~x`  `&x`  `*p`  `try x` (prefix) | right to left |
| 3 | `x as T` | left to right |
| 4 | `*`  `/`  `%` | left to right |
| 5 | `+`  `-` | left to right |
| 6 | `<<`  `>>` | left to right |
| 7 | `&` | left to right |
| 8 | `^` | left to right |
| 9 | `\|` | left to right |
| 10 | `==`  `!=`  `<`  `<=`  `>`  `>=`  `is` | none: `a < b < c` is an error |
| 11 | `&&` | left to right |
| 12 | `\|\|` | left to right |

Unlike C, the bitwise operators bind tighter than comparisons: `x & mask == 0` means `(x & mask) == 0`. `as` binds tighter than every binary operator and looser than prefix operators: `-x as f64` is `(-x) as f64` and `a + b as i64` is `a + (b as i64)`.

### Evaluation order

Operands are evaluated left to right, then the operator is applied. Call arguments are evaluated left to right, before the call. The exceptions are invisible: when the left operand of a binary operator is a literal and the right one is not, the right one is compiled first so the literal can take its type, but a literal has no side effects. `&&` and `||` evaluate their right operand only when needed. In an assignment, the address of the target is computed first, then the value (see [Assignment](#assignment)).

`print` and `println` print each argument as soon as it is evaluated, so in `println("a", f())` the `a` is printed before `f` runs. The same holds for `printf` and the other [formatting functions](#formatted-output): the text before a placeholder is written before the placeholder's argument is evaluated.

### Literal typing

Magnesium has no implicit numeric conversions, but literals adapt. An expression is *literal-like* if it is an integer or float literal, a character literal, `sizeof(T)`, an untyped numeric constant, or `-`, `~` or a binary arithmetic or bitwise operator (`+ - * / % & | ^ << >>`) applied to literal-like operands. A literal-like expression is evaluated **in the type its context expects**, if the context expects a numeric type:

| Context | Expected type |
| --- | --- |
| `let x: T = e;`, `x = e;`, `x op= e;` | the variable's (target's) type |
| function argument | the parameter type |
| `return e;` | the function's return type |
| struct literal field, array literal element | the field's or element's type |
| other operand of a binary operator | that operand's type |
| `match` pattern | the type of the matched value |
| one end of a `for` range | the type of the other end |
| array index, slice bounds | `i64` |
| `syscall` argument, `mem_copy`/`mem_fill` length | `i64` |
| `mem_fill` fill byte | `u8` |
| `sqrt` argument | `f64` |

With no expected type, an integer literal is `i64`, a character literal `u8` and a float literal `f64`. An integer literal in a float context becomes that float (`let y: f32 = 1;`). A float literal in an integer context is an error.

Each integer literal (with its `-` sign, if it has one) must fit in the type it takes, or it is an error: `let x: u8 = 300;` and `let y: u8 = -1;` are both rejected. Only the literals themselves are checked, not the result of arithmetic on them, which wraps like any other arithmetic in that type. Because the whole literal-like expression is computed in the context type, these two are worth knowing:

```rust
fn main() {
    let third: f64 = 1 / 3;      // float division: both literals are f64 here
    let wrapped: u8 = 255 + 1;   // u8 arithmetic: wraps to 0
    let n = 7;                   // i64
    let half = n / 2;            // integer division, i64
    println(third, " ", wrapped, " ", half);
}
```

```text
0.333333 0 3
```

`expr as T` gives no context to `expr`; an integer literal cast with `as` is simply truncated to `T` (`1000 as u8` is 232, no error).

### Primary expressions

- Literals: integers, floats, characters, strings, `true`, `false`, `null`.
- A name: a local, parameter, global, constant or function (a function name is a value of its function type).
- `Enum.Member`, `Type.method` (a function value).
- `(expr)`, and a tuple `(a, b, ...)`: see [Tuples](#tuples).
- A closure `|x| x * k`, `|x: i64| { ... }`, or a function literal `fn(x: i64) i64 { ... }`: see [Closures](#closures).
- `sizeof(T)`: the size of type `T` in bytes, a literal-like integer (`i64` by default). `sizeof(void)` is an error.
- A struct literal `Name { field: value, ... }` (a trailing comma is allowed). Fields may be given in any order, each at most once; fields left out are zero. `Name {}` is all zeros.
- A slice `x[lo..hi]`, `x[lo..]`, `x[..hi]`, `x[..]`: see [Slices](#slices-t) and [Bounds checks](#bounds-checks).
- An array literal `[a, b, c]` (a trailing comma is allowed). Its type is `[n]T`, where `T` is the element type the context expects, or else the type of the first element; the other elements must have that type. An empty `[]` is an error. A local array literal must have exactly the length of the variable it initializes; only a global initializer may be shorter.

**Struct literals in headers.** Inside the condition of `if`, `while`, `match` and the bounds of `for`, `Name {` starts the block, not a struct literal. Put a struct literal there in parentheses: `if (Point { x: 1, y: 2 }).x == a { ... }`.

### Arithmetic operators

`+ - * / %` take two operands of the same numeric type and give that type. Integer `+ - *` wrap around modulo 2^bits (two's complement for signed types); there is no overflow check.

`/` on integers truncates toward zero and `%` gives the remainder with the sign of the left operand, so `a == (a / b) * b + a % b`: `-7 / 2` is -3, `-7 % 2` is -1, `7 % -2` is 1.

Division and remainder by zero:

- by a constant zero: error;
- at run time: **traps** (`SIGFPE`, exit status 136 from a shell).

The quotient of the most negative value by -1 does not fit. For `i32` and `i64` at run time this **traps** like division by zero (the CPU raises the same exception), both for `/` and `%`. For `i8` and `i16`, and when both operands are constants, it wraps: `-128 as i8 / -1` is -128 and the remainder is 0.

On floats, `+ - * /` follow IEEE 754: `1.0 / 0.0` is `inf`, `0.0 / 0.0` is `nan`. There is no `%` on floats.

### Pointer arithmetic

| Expression | Operands | Result |
| --- | --- | --- |
| `p + n`, `p - n` | `p: *T`, `n` any integer type | `*T`, moved by `n` elements (`n × sizeof(T)` bytes) |
| `p += n`, `p -= n` | same | |
| `p - q` | both `*T` | `i64`: the number of elements between them |

For `*void`, an element is one byte. The integer must be on the right: `n + p` is an error. Pointer arithmetic is not checked; going outside the object the pointer points into is undefined behaviour (except computing, but not dereferencing, the address just past its end).

### Bitwise operators

`&`, `|` and `^` take two operands of the same integer type, or two `bool`s (then they are the logical operations without short-circuiting). `~x` flips every bit of an integer (`!` is the boolean not; `~` on a `bool` is an error).

### Shifts

`x << n` and `x >> n`: `x` is any integer type and gives the result type; `n` may be any integer type. `<<` shifts in zeros and wraps (bits shifted past the width are lost). `>>` is arithmetic (copies the sign bit) for signed `x` and logical (shifts in zeros) for unsigned `x`.

A constant shift count must be in `0..width` (0 to 63 for 64-bit `x`, 0 to 7 for `u8`, and so on), or it is an error. A count outside that range computed at run time is **undefined**. (What happens on x86-64 today: the shift is done on the 64-bit register with the count taken modulo 64, then the result is truncated to `x`'s width, so `(1 as i64) << 64` is 1 and `(1 as u8) << 9` is 0. Do not rely on it.)

### Comparison operators

`== != < <= > >=` compare two operands of the same type and give `bool`:

- integers: signed or unsigned according to the type;
- floats: IEEE comparison; every comparison with NaN is false except `!=`, which is true;
- pointers and function values: by address, as unsigned numbers. A `*void` can be compared with any pointer, and `null` with any pointer or function value;
- `bool`: only `==` and `!=`.

Arrays cannot be compared, nor structs and enums with payloads unless they implement std's `Eq` (for `==`, `!=`) and `Ord` (for `<`, `<=`, `>`, `>=`): see [Operators on structs and enums](#operators-on-structs-and-enums). Tuples can be compared with `==` and `!=`: element by element, left to right, each pair with `==` (so every element type must be comparable: a struct or enum element through its `Eq`), stopping at the first difference; `(a, b) == (1, 2)`. A closure can only be compared with `null` (`==`, `!=`: does it have code?). Comparisons do not chain: `a < b < c` is an error; write `a < b && b < c`.

### Operators on structs and enums

An operand that is a struct, an enum with payloads or a type parameter makes the operator call a function of one of [std's traits](#traits), which its type must implement; both operands must have the same type. Built-in types keep their built-in operators.

| Expression | Calls |
| --- | --- |
| `a + b`, `a - b`, `a * b`, `a / b`, `a % b` | `Add.add(a, b)`, `Sub.sub`, `Mul.mul`, `Div.div`, `Rem.rem`: copies of the operands, a new value |
| `-a` | `Neg.neg(a)` |
| `a == b`, `a != b` | `Eq.eq(&a, &b)`, `!Eq.eq(&a, &b)` |
| `a < b`, `a > b`, `a <= b`, `a >= b` | `Ord.less(&a, &b)`, `less(&b, &a)`, `!less(&b, &a)`, `!less(&a, &b)` |
| `a += b` (and the other compound forms) | `a = a + b` |

The functions that take `*Self` get the addresses of the operands themselves (as a method call would). Bitwise operators and shifts do not apply. A type without the trait is an error that says which impl to write (`` operator `+` cannot be applied to `Point` and `Point`: `Point` does not implement `Add` ``).

```rust
struct Money { cents: i64 }
impl Add for Money { fn add(self: Money, other: Money) Money { return Money { cents: self.cents + other.cents }; } }
impl Neg for Money { fn neg(self: Money) Money { return Money { cents: -self.cents }; } }
impl Eq for Money {}
impl Ord for Money {}
impl Display for Money {
    fn fmt(self: *Money, out: *FmtOut) { format(out, "${}.{:02}", self.cents / 100, self.cents % 100); }
}

fn total[T: Add](xs: []T) T {
    var sum: T;                                // the zero value
    for x in xs { sum = sum + x; }
    return sum;
}

fn main() {
    var prices = [Money { cents: 250 }, Money { cents: 1999 }];
    var t = total(&prices);
    t += Money { cents: 1 };
    println(t, " ", -t < t, " ", t == Money { cents: 2250 }, " ", total(&[1.5, 2.5]));
}
```

```text
$22.50 true true 4
```

### Logical operators

`&&`, `||` and `!` take `bool` operands and give `bool`. `a && b` evaluates `b` only if `a` is true, `a || b` only if `a` is false. In a condition they compile to jumps; as values they give 0 or 1.

### Unary operators

| Operator | Operand | Result |
| --- | --- | --- |
| `-x` | integer or float | negation; for integers it wraps (`-x` of the most negative value is itself) and is allowed on unsigned types (`0 - x`) |
| `~x` | integer | bitwise complement |
| `!x` | `bool` | logical not |
| `&x` | a place, or a function name | pointer to `x` (`*T`), or the function's value |
| `*p` | `*T`, `T` not `void` | the place `p` points at |

`&` also accepts a struct or array temporary (`&make_point()` points at a temporary copy that lives until the function returns). `&` of a scalar temporary or a constant is an error ("expression is not addressable"). `&&x` parses as `&(&x)` and is therefore always an error.

### `try`: passing failures on

Magnesium has no exceptions. Functions report failure through their result: the standard library returns a negative error code (`-errno`) from functions that return an integer, `false` from those that return `bool`, and `null` from those that return a pointer. `try` checks such a result and, on failure, returns from the current function:

```text
Try = "try" Unary [ "else" Unary ] .
```

`try x` evaluates `x` once. What counts as a failure depends only on the type of `x`:

| Type of `x` | Failure when |
| --- | --- |
| a signed integer (`i8` ... `i64`, `isize`, an enum) | `x < 0` |
| `bool` | `x` is `false` |
| a pointer `*T` or a function pointer | `x` is `null` |
| an Option-like enum (variants `Some(T)` and `None`, such as [`Option[T]`](std/option.md)) | `x` is `None` |
| a Result-like enum (variants `Ok(T)` and `Err(E)`, such as [`Result[T, E]`](std/option.md)) | `x` is `Err(e)` |
| anything else (unsigned integers, floats, structs, ...) | error: "`try` needs a value that can report a failure" |

If `x` did not fail, `try x` is `x` (same type and value; an integer is then known to be `>= 0`), or for an Option-like or Result-like enum the payload of `Some(v)` or `Ok(v)`: `v`, of type `T`. If it failed, the function returns, exactly as `return` would: the deferred statements of every enclosing block run (innermost first, and here also the [`errdefer`](#errdefer)s), after the returned value has been fixed. What is returned:

| `x` | The function returns | Returned value |
| --- | --- | --- |
| a signed integer of type `T` | a signed integer type at least as wide as `T` | `x` itself: the error code is passed on |
| `bool` | `bool` | `false` |
| a pointer | any pointer or function type | `null` |
| `None` of an Option-like enum | any Option-like enum (whatever its payload type) | its `None` |
| `Err(e)` of a Result-like enum `R[T, E]` | a Result-like enum whose `Err` payload type is `E` | its `Err(e)` |
| a signed integer, `bool` or pointer | an Option-like enum | its `None` |
| a signed integer of type `T` | a Result-like enum whose `Err` payload is a signed integer at least as wide as `T` | its `Err(x)` |
| any of the above, written `try x else v` | anything (structs too) | `v`, converted as by `return v` and evaluated only on failure |

Any other combination is an error that says what to write, usually `try x else VALUE` (for example a `bool` failure in a function that returns `i64`, an `i64` error code in a function that returns `i32`: it is refused rather than truncated, so a failure can never turn into a success; or a `None` in a function that returns a `Result`).

An enum is **Option-like** when it has exactly two variants, `None` without a payload and `Some` with a payload of one type, and **Result-like** when it has exactly two variants `Ok` and `Err`, each with a payload of one type; the order does not matter and the enum may be the standard library's or your own. `try` is an error in a function that returns nothing (the failure would be lost), inside a deferred statement (like `return`), and outside functions.

`try` is a prefix operator like `-`: `try f() + 1` is `(try f()) + 1`, `try f() as u64` is `(try f()) as u64`, and `if try f() == 0` compares the result of `try f()`. The value after `else` is a unary expression too: `-1`, `ERR_X`, `null`, `g(x)` or `(a + b)`.

```rust
import "std/os";

// The number of `#` among the first 64 bytes of a file, or a negative errno.
fn hashes(path: *u8) i64 {
    let fd = try os_open_read(path);
    defer os_close(fd);
    var buf: [64]u8;
    let n = try os_read(fd, &buf[0], 64);
    var count = 0;
    for i in 0..n {
        if buf[i] == '#' { count += 1; }
    }
    return count;
}

// The same question with another answer to a failure.
fn has_hash(path: *u8) bool {
    return try hashes(path) else false > 0;
}

fn main() {
    println(hashes("docs/language.md"), " ", hashes("/nonexistent"));
    println(has_hash("docs/language.md"), " ", has_hash("/nonexistent"));
}
```

```text
1 -2
true false
```

`try` costs one compare and one branch; the code that runs the deferred statements and returns is placed out of the way.

With [`std/option`](std/option.md):

```rust
import "std/option";

fn digit(c: u8) Result[i64, *u8] {
    if c < '0' || c > '9' { return Result.Err("not a digit"); }
    return Result.Ok((c - '0') as i64);
}

fn two_digits(s: *u8) Result[i64, *u8] {
    let a = try digit(s[0]);      // an Err is returned as it is
    let b = try digit(s[1]);
    return Result.Ok(a * 10 + b);
}

fn first_digit(s: *u8) Option[i64] {
    let r = digit(s[0]);
    let v = try r.ok();           // an Option: None is returned
    return Option.Some(v);
}

fn main() {
    println(two_digits("42").unwrap(), " ", two_digits("4x").unwrap_err());
    println(first_digit("7").unwrap(), " ", first_digit("x").is_none(), " ", try_or_zero("x"));
}

fn try_or_zero(s: *u8) i64 { return try digit(s[0]) else 0; }
```

```text
42 not a digit
7 true 0
```

### `is`: testing a pattern

```text
IsExpr = Shift "is" Pattern .
```

`x is P` tests the value `x`, of an [enum with payloads](#enums-with-payloads) or a pointer to one, against the [pattern](#patterns) `P`, and is a `bool`. It binds as tightly as a comparison (`x is P && y` is `(x is P) && y`; `x is P == true` is an error, as chained comparisons are), and `x` is evaluated once. `is` is a keyword only in this position; elsewhere it is an ordinary name.

When `x is P` is the condition of an `if` or a `while`, or one of the operands of `&&` that make up that condition, the names its pattern binds are variables in the rest of the condition and in the body (not in the `else` branch). Anywhere else a pattern after `is` cannot bind names (use `_`): under `||` or `!`, a name might not have a value. A `while` whose condition has an `is` tests it before every iteration, as any `while` does, and gives the names new values each time.

```rust
import "std/option";

enum Token { Num(i64), Op(u8), End }

fn next(s: *u8, pos: *i64) Token {
    let c = s[*pos];
    if c == 0 { return Token.End; }
    *pos += 1;
    if c >= '0' && c <= '9' { return Token.Num((c - '0') as i64); }
    return Token.Op(c);
}

fn main() {
    var pos = 0;
    var sum = 0;
    loop {
        let t = next("1+2*3", &pos);
        if t is Token.End { break; }
        if t is Token.Num(n) && n > 1 { sum += n; }
    }
    let o = Option.Some(4);
    while pos > 0 && o is Some(k) {
        pos -= k;
    }
    println(sum, " ", pos, " ", o is None);
}
```

```text
5 -3 false
```

### Indexing

`a[i]` where `i` is any integer type:

- `a: [N]T`: element `i` of the array, [bounds-checked](#bounds-checks);
- `a: *[N]T`: element `i` of the array `a` points at, bounds-checked;
- `a: []T`: element `i` of the slice, bounds-checked against `a.len`;
- `a: *T`: the same as `*(a + i)`, **not checked**; `i` may be negative.

`*void` cannot be indexed. The result is a place; it is assignable when the array is (a `var` array, or anything through a pointer or a slice).

`&a[i]` (the address of an element) also accepts `i` equal to the length: the address just past the last element is a valid end pointer (`let end = &buf[buf.len];`), as long as nothing is read or written through it.

### Bounds checks

Indexing a fixed array (directly or through a pointer to it) or a slice, and taking a slice of an array, a pointer to an array or a slice, are checked when the program runs. A failed check flushes buffered output, prints a message with the source file (its base name) and line on standard error, and exits with status 1:

```text
panic: index 12 out of range for length 10 at prog.mg:8
panic: slice [4..11] out of range for length 10 at prog.mg:9
panic: slice [5..2] ends before it starts at prog.mg:10      (a raw pointer sliced backwards)
```

A negative index fails the same way (`index -1 out of range for length 10`).

- **At compile time**: a constant index out of range for a fixed array (`a[10]` or `a[-1]` for a `[10]T`), and constant slice bounds that cannot be right (`a[3..2]`, `a[..11]`), are errors, even in unreachable code and with `--unchecked`.
- **Raw pointers are never checked**: `p[i]` with `p: *T`, and `s.ptr[i]` for a slice, which is the way to skip the check for one access. `p[lo..hi]` on a raw pointer checks only `lo <= hi`.
- **Checks the compiler can prove are not emitted.** The rules are patterns: `for x in xs`; `for i in a..b` (or `a..=b`) with `a >= 0` and `b` a constant that fits the array, or `xs.len` for a slice variable the loop does not assign, including an inner loop that starts at the outer loop's variable or that plus one; `var i = 0; while i < xs.len { ... xs[i] ...; i += 1; }` until the body changes `i`; an index checked by a `while` condition (`while i < n && s[i] != ' '`) inside its body; and the same index of the same slice (or of an array of the same length) used again in straight-line code. Everything else costs one compare and one branch that is not taken.
- **`--unchecked`** removes the run-time checks; indexing outside the object is then undefined behaviour, as for raw pointers. `assert` stays.
- **`assert(cond)`** uses the same machinery: `panic: assertion failed at prog.mg:LINE`, status 1.

This program, saved as `table.mg`, shows a check that cannot be removed and fails:

<!-- check: exit=1 name=table.mg -->
```rust
var table: [10]i64;

fn fill(n: i64) {
    for i in 0..n { table[i] = i * i; }   // checked: n is not known here
}

fn main() {
    fill(10);
    println("filled ", table.len, " entries, last ", table[9]);
    let end = &table[table.len];          // an end pointer is fine
    println(end - &table[0], " elements");
    fill(12);                             // fails when i reaches 10
    println("not reached");
}
```

```text
filled 10 entries, last 81
10 elements
panic: index 10 out of range for length 10 at table.mg:4
```

- **With `--no-std`** there is no runtime to format the message: a failed check writes a fixed text such as `panic: index out of range at prog.mg:8` with a raw `write` system call and exits with status 1. A `--no-std` program can provide the handlers itself; see [std/core](std/core.md#failed-run-time-checks).

### Field access

`s.f` where `s` is a struct or a pointer to a struct (one level of pointer: for `**S`, write `(*pp).f`). The result is a place. Slices have the two read-only fields `len` and `ptr`; arrays and pointers to arrays have the read-only `len`. `t.0`, `t.1`, ... are the elements of a tuple or of a tuple behind a pointer, places like fields: see [Tuples](#tuples).

### Calls

`f(args)` where `f` is a function name, a value of function or [closure](#closures) type (a variable, a field, a tuple or array element, the result of another call), `Type.function`, or a method call `v.method(args)`. The number of arguments must match exactly, and each argument must have (or convert implicitly to) the parameter's type.

Scalars are passed in registers. Structs, arrays and slices are passed by value: the callee receives a private copy (of a slice, that is the pointer and length, not the elements). A function returning one returns a copy too. There is no recursion limit other than the stack.

A call to a function that returns nothing has no value: using it as a value is an error ("cannot bind a `void` value").

### Tuples

```text
TupleLit = "(" Expr "," Expr { "," Expr } [ "," ] ")" .     (* `(e)` is just e in parentheses *)
Element  = Postfix "." IntLit .                              (* t.0, t.1, t.0.1 *)
```

A tuple literal `(a, b, c)` makes a tuple of its values, evaluated left to right. Where a tuple type is expected (`let p: (u8, f32) = (1, 2.5);`, a parameter, a `return`), the elements take its element types, as [literals](#literal-typing) do; otherwise each element has its own type. `t.0`, `t.1`, ... are the elements, numbered from 0: the number is plain decimal digits, checked when compiling (`t.2` of a pair is an error), and `t.0.1` is element 1 of element 0. An element is a place when the tuple is one: `t.1 = 5;` for a `var t`, `&t.0`, and through a pointer `p.0`.

Several values can be returned, assigned and taken apart at once ([destructuring](#local-variables), [assignment](#assignment), [`for`](#for), [patterns](#patterns)):

```rust
fn divmod(a: i64, b: i64) (i64, i64) { return (a / b, a % b); }

fn main() {
    let (q, r) = divmod(17, 5);        // destructuring: q = 3, r = 2
    var (lo, hi) = (10, 20);
    (lo, hi) = (hi, lo);               // assigns both; the right side is complete first
    let t = (1, (2.5, true));
    println(q, " ", r, " ", lo, " ", hi, " ", t.1.0, " ", t == (1, (2.5, true)));
    let pairs = [(1, "one"), (2, "two")];
    for (n, name) in pairs { print(n, "=", name, " "); }
    println();
}
```

```text
3 2 20 10 2.5 true
1=one 2=two 
```

`==` and `!=` compare tuples element by element ([comparison operators](#comparison-operators)); the orderings `<`, `<=`, `>`, `>=` do not apply to tuples.

### Closures

```text
Closure = "|" [ CParam { "," CParam } [ "," ] ] "|" ( Block | Expr [ AssignOp Expr ] )    (* `||`: none *)
        | "fn" "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .
CParam  = Ident [ ":" Type ] .
```

A closure is an anonymous function written where a value is wanted. It can use the local variables and parameters of the functions it is written in: the values it uses are **captured**, copied into the closure value when the closure expression is evaluated.

```rust
fn apply(f: |i64| i64, x: i64) i64 { return f(x); }

fn make_adder(n: i64) |i64| i64 { return |x| x + n; }   // n is copied into the closure

fn main() {
    let k = 10;
    let add_k = |x: i64| x + k;
    println(add_k(5), " ", apply(add_k, 1), " ", apply(|x| x * x, 7));
    let add3 = make_adder(3);
    println(add3(4), " ", make_adder(100)(1));
    let twice = fn(x: i64) i64 { return 2 * x; };   // captures nothing: a plain fn(i64) i64
    println(apply(twice, 21));
}
```

```text
15 11 49
7 101
42
```

**Forms.** `|a, b| expr` returns the value of the expression, `|a, b| { ... }` is a block with `return` statements, and `|x| total += x` has an assignment as its body (and returns nothing); `||` starts a closure without parameters. The body of `|...|` extends as far as an expression does: `f(|a, b| a < b, 3)`, `let g = |x| x * k;`, and `|x| |y| x + y` returns a closure. `fn(a: T, b: U) R { ... }` is a function literal, written like a declaration without a name: its parameter and result types are as written.

**Types.** In the `|...|` forms, parameter types can be left out where the closure is used as a value of a known function or closure type: an argument (`v.sort(|a, b| a < b)`), an initializer with a type, a `return`, a field. In a call of a [generic](#generics) function, a closure argument gets its parameter types from the generic's parameter type as soon as the type parameters in it are known, and its result type then gives the rest: `opt.map(|x| x * 2)` makes `U` the type of `x * 2` (a closure argument whose parameter types are not known yet is made after the other arguments, which may fix them). Written parameter types must agree with the expected ones. The result type of a `|...|` closure is the expected type's when there is one; otherwise the type of its expression, or for a block body the type of its first `return` (without a `return` with a value it returns nothing; a `try` before that first `return` needs a written result type, so use the `fn` form).

The type of the closure expression itself: where a plain function type is expected, the closure must capture nothing and is a plain function; where a closure type is expected, it is a closure value; without an expected type, it is a plain `fn(...)` if it captures nothing and a closure `|...| R` if it does.

**Captures.** A closure captures every local variable and parameter of an enclosing function (of any enclosing function, through nested closures) that its body names; globals, constants and functions are used directly. A captured value is a **copy**, made when the closure is created: changing the variable afterwards does not change the closure, and closures created in a loop each have that iteration's values. Inside the closure a captured name is read-only: assigning it, taking its address with `&`, and calling a method that takes `self: *T` on it are errors, because they could only change the closure's own copy. To share state, capture a pointer:

```rust
fn each(xs: []i64, f: |i64|) { for x in xs { f(x); } }

fn main() {
    var total = 0;
    let t = &total;                    // the closure gets a copy of the pointer
    each([1, 2, 3][..], |x| *t += x);
    var fs: [3]|| i64;
    for i in 0..3 { fs[i] = || i * 10; }   // each closure has its own copy of i
    println(total, " ", fs[0](), " ", fs[2]());
}
```

```text
6 0 20
```

The pointer follows the rule for every `&x`: it must not be used after the function that owns `x` has returned.

**Memory.** The captured values live inside the closure value, after its code address: at most 56 bytes, in the order the body first uses them, each at its natural alignment. Nothing is allocated and nothing points into a stack frame, so a closure can be returned (`make_adder` above), stored in structs, arrays, `Vec[|i64| i64]` and globals, and copied freely: it never dangles and never needs freeing. 56 bytes (seven words) hold the few small values that closures capture in practice (numbers, pointers, slices, small structs) and keep every closure value one cache line. A closure that would need more is an error that lists its captures with their sizes: capture a pointer to the data instead (for instance to a struct that holds it). In particular a closure cannot hold another closure (64 bytes): one that calls other closures captures pointers to them, to copies that live long enough (made with `alloc`, for example).

**Calls.** A closure is called like a function, wherever it is: `f(x)`, `obj.handler(x)` for a field, `t.0(x)`, `v[i](x)`, `make_adder(1)(2)`. The closure value used is the one from before the arguments were evaluated. Its code receives the arguments and, as a hidden last argument, the address of the closure value, through which it reads the captured values; a plain function stored in a closure value ignores that extra argument ([internals](internals.md#closures)). A call through a closure costs one load and one argument more than a call through a `fn` value, and a closure called where it is created can be inlined like a direct call.

**Recursion.** A closure has no name to call itself by; a [local function](#local-functions) does.

**Names.** The code of a closure is a function named after the function it is written in, `main.closure1`, `main.closure2`, ... in source order (`max[i64].closure1` in an instance of a generic), and a local function `main.name`: `nm`, debuggers and `mgdis` show these names.

### Casts

`expr as T` converts explicitly; see [section 8](#8-conversions).

## 8. Conversions

### Implicit conversions

Apart from [literal typing](#literal-typing), only these happen without `as` (`coerce()` in `gen.c`), wherever a value is assigned, passed, returned or compared:

- `*void` to any pointer type, and any pointer type to `*void`;
- `*[N]T` to `*T`, and `*[N]T` to the slice `[]T`;
- a string literal to `[]u8` (the bytes without the terminating zero) where a `[]u8` is expected;
- a `fn(A) R` value to the closure type `|A| R` (a closure that captured nothing);
- `null` to any pointer, function or closure type.

Every other combination of different types is an error: `i32` and `i64` do not mix, nor `u8` and `i64`, nor `f32` and `f64`.

### Explicit conversions with `as`

`gen_cast()` in `gen.c`:

| From | To | Result |
| --- | --- | --- |
| integer | integer | Narrowing keeps the low bits. Widening sign-extends a signed source and zero-extends an unsigned one. So `-1 as u8` is 255, `300 as u8` is 44, `-2 as i8 as u8` is 254, `3000000000 as i32` is -1294967296. |
| integer | float | The nearest representable value (round to nearest even). `u64` values above 2^63 are converted correctly. |
| float | integer | Truncates toward zero (`-3.99 as i64` is -3). If the truncated value does not fit in the target (or is NaN), the result is **unspecified**; what happens today, both at run time and when the compiler folds a constant, is that the 64-bit conversion gives 0x8000000000000000 (-9223372036854775808), which is then narrowed to the target (so `1e30 as i32` is 0). `u64` targets convert values up to 2^64 correctly, and a negative value gives its 64-bit two's complement (`-1.0 as u64` is 18446744073709551615). |
| float | float | `f64` to `f32` rounds to nearest; `f32` to `f64` is exact. |
| `bool` | integer | 0 or 1 |
| `bool` | float | 0.0 or 1.0 |
| integer | `bool` | `true` if not zero |
| pointer or function | integer | the address |
| integer | pointer or function | that address |
| pointer or function | pointer or function | the same address, any types |
| `T` | `T` | unchanged (also for structs, arrays and slices) |
| `*[N]T`, string literal | `[]T`, `[]u8` | the implicit conversions above, written out |

Everything else is an error: float to `bool`, pointer to `bool`, `bool` to pointer, and any cast to or from a struct, array or slice type other than its own (apart from the two conversions to slices above).

```rust
fn main() {
    let big: i64 = 1000;
    println(big as u8, " ", -1 as u32, " ", 3.99 as i64, " ", -3.99 as i64);
    println(true as i64, " ", 7 as bool, " ", 7 as f32 / 2 as f32);
    let x = 5;
    let addr = &x as u64;
    println(addr != 0, " ", (addr as *i64)[0]);
}
```

```text
232 4294967295 3 -3
1 true 3.5
true 5
```

## 9. Statements

### Blocks and scopes

A block `{ ... }` is a sequence of statements and a scope: variables declared in it are visible to its end. A block may appear anywhere a statement can.

### Expression statements

`expr;` evaluates an expression for its effect and discards its value. Any expression is allowed.

### Assignment

```text
Assign  = Place ( "=" | "+=" | "-=" | "*=" | "/=" | "%=" | "&=" | "|=" | "^=" | "<<=" | ">>=" ) Expr ";"
        | Targets "=" Expr ";" .
Targets = "(" Target "," Target { "," Target } [ "," ] ")" .
Target  = Place | "_" | Targets .
```

The target must be an assignable [place](#5-values-objects-and-memory). Assignment is a statement, not an expression: it has no value, and `a = b = c;` is an error.

`(a, b) = (b, a);` assigns several places at once. The right side, a [tuple](#tuples), is evaluated completely first, into a temporary, so the swap works; then its elements are stored into the targets from left to right (each target's address is computed just before its store). A target is a place, `_` (nothing is stored) or a nested tuple of targets. Only `=` works with a tuple of targets.

The address of the target is computed once, first; then the right side is evaluated; then the store happens. `x op= e` is `x = x op e` with `x` evaluated once, so `a[next()] += 1` calls `next` once. Compound assignment is not allowed on structs and arrays; plain assignment copies them.

There are no `++` and `--` operators.

### `if`

```text
If = "if" Expr Block [ "else" ( If | Block ) ] .
```

The condition must be `bool`, needs no parentheses, and the branches must be blocks (`if c x = 1;` is an error). When the condition is a compile-time constant, only the taken branch is compiled into the program, but both are type-checked. A condition `x is P` (possibly joined with others by `&&`) binds the names of the pattern `P` for the body: see [`is`](#is-testing-a-pattern).

```text
If = "if" Ident ":" Bound { "+" Bound } Block [ "else" ( If | Block ) ] .   (* a type test *)
```

`if T: Trait { ... } else { ... }` tests at compile time whether the type `T` (usually a type parameter) implements the traits: only the chosen branch is checked and compiled, the other one is not looked at at all. It lets generic code use an operation when the type argument has it (`std/map` hashes a key with its `Hash` unless it is a `Scalar`); in a [definition check](#bounds-on-type-parameters), where `T` is not known, both branches are checked, the first with `T` assumed to implement the traits.

```rust
fn show[T](x: T) {
    if T: Display { println("value: ", x); } else { println("a value without Display"); }
}

struct Opaque { n: i64 }

fn main() {
    show(42);
    show(Opaque { n: 1 });
}
```

```text
value: 42
a value without Display
```

### `while`

`while cond { ... }` tests `cond` before every iteration. `while true { }` is the same as `loop { }`. With `while x is P { ... }` the names `P` binds get new values each time: see [`is`](#is-testing-a-pattern).

### `for`

```text
For = "for" Ident "in" Expr ( ".." | "..=" ) Expr Block     (* a range *)
    | "for" ( Ident | TuplePat ) "in" Expr Block .         (* a collection *)
```

**Ranges.** `for i in a..b { body }` runs `body` with `i` equal to `a`, `a + 1`, ..., `b - 1`; if `a >= b` it does not run at all. `for i in a..=b` includes `b`, runs zero times when `a > b`, and is correct even when `b` is the largest value of its type (`for x in 0..=top` with `top: u8 = 255` runs 256 times and stops). `a` and `b` must be integers of the same type (a literal end takes the other end's type), and `i` has that type. `b` is evaluated once, before the first iteration. `i` is a new immutable variable for each iteration, visible only in the body. The counting cannot overflow. The only kind of loop over a range is ascending with step 1; for anything else use `while`.

**Collections.** `for x in c { body }` runs `body` once per element of `c`, which must be a fixed array, a pointer to one, or a slice. `x` is a copy of the element, immutable. `c` is evaluated once: a slice is captured when the loop starts (assigning to the slice variable in the body does not change the loop), while an array is walked in place (a body that writes to later elements sees its own writes). The loop needs no bounds checks. To change the elements, loop over the indexes: `for i in 0..xs.len { xs[i] = ...; }`. A string literal is a `*u8` here; write `for c in "text" as []u8` to loop over its bytes. With a [tuple pattern](#local-variables) instead of a name, `for (k, v) in pairs { ... }` takes each element (a tuple) apart.

`break`, `continue` and `defer` work in both kinds as in every loop.

```rust
struct Item { name: []u8, qty: i64 }

fn main() {
    var items: [3]Item = [Item { name: "bolt", qty: 4 }, Item { name: "nut", qty: 9 }, Item { name: "gear", qty: 1 }];
    var total = 0;
    for it in items { total += it.qty; }
    for it in items[1..] { print(it.name, " "); }
    println(total);

    for i in 1..=3 { print(i, " "); }      // 1 2 3
    for i in 3..=1 { print("never"); }     // empty
    let top: u8 = 255;
    var n = 0;
    for b in 0..=top { n += 1; }           // all 256 values of u8, then it stops
    println(n);
}
```

```text
nut gear 14
1 2 3 256
```

### `loop`

`loop { ... }` repeats forever; leave it with `break` or `return`.

### `break` and `continue`

`break;` leaves the innermost enclosing loop; `continue;` goes to its next iteration (for `while`, the condition test; for `for`, the increment). Outside a loop they are an error. There are no labels.

### `return`

`return expr;` in a function with a return type, `return;` in one without. The value is computed before any deferred statements run, so a `defer` cannot change what is returned (even `defer n += 1;` where `n` is the returned variable).

### `defer`

```text
Defer = "defer" ( Block | SimpleStmt ) .
SimpleStmt = Expr ";" | Assign .
```

`defer s` schedules `s` (an expression statement, an assignment, or a block) to run when the block containing the `defer` is left:

- by reaching its end;
- by `return` (deferred statements of every enclosing block of the function run);
- by `break` or `continue` (those of every block inside the loop being left or continued).

Deferred statements of one block run in the reverse order of their `defer`s; inner blocks' before outer blocks'. A `defer` only takes effect once it has been reached: a `return` before the `defer` statement does not run it. In a loop body, the body's deferred statements run at the end of every iteration.

Inside the deferred statement, names mean what they meant at the `defer` (a later shadowing declaration does not change them), but values are read when it runs. A deferred statement may not contain `return` or another `defer`, and may not `break` or `continue` out of itself (a loop entirely inside a deferred block is fine).

`exit`, `panic` and crashes end the process at once: deferred statements do not run.

```rust
fn trace(s: *u8) { print(s, " "); }

fn f(n: i64) i64 {
    defer trace("outer");
    var x = n;
    defer println("x was ", x);   // reads x when it runs
    if n > 0 {
        defer trace("inner");
        x = 100;
        return x;                 // runs inner, then the println, then outer
    }
    return -1;
}

fn main() {
    let r = f(1);
    println("=> ", r);
    for i in 0..3 {
        defer trace("end-of-iteration");
        if i == 1 { continue; }
        trace("body");
    }
    println("");
}
```

```text
inner x was 100
outer => 100
body end-of-iteration end-of-iteration body end-of-iteration 
```

Deferred code is copied to every exit it runs on, so a long deferred block used with many `return`s makes the function bigger.

### `errdefer`

```text
Defer = ( "defer" | "errdefer" ) ( Block | SimpleStmt ) .
```

`errdefer s` is a `defer` that runs only when its block is left through a failing [`try`](#try-passing-failures-on). That is the one exit the compiler knows to be a failure; leaving by `return` (whatever is returned), by reaching the end, by `break` or by `continue` skips it. Defers and errdefers of a block run together, in the reverse order in which they were reached. Everything else is as for `defer`: an `errdefer` takes effect only once it has been reached, names mean what they meant there, and it may not contain `return`, `try` or another `defer` or `errdefer`.

It is the natural way to undo the first steps of something that fails later:

```rust
import "std/os";

var opened: i64;

// Pretend to validate a file: 0, or -22 (EINVAL) when `ok` is false.
fn validate(fd: i64, ok: bool) i64 {
    if ok { return 0; }
    return -22;
}

// A descriptor for `path`, validated; on failure nothing stays open.
fn open_checked(path: *u8, ok: bool) i64 {
    let fd = try os_open_read(path);
    errdefer {
        os_close(fd);
        println("  closed ", path, " again");
    }
    opened += 1;
    try validate(fd, ok);
    return fd;
}

fn main() {
    let a = open_checked("docs/language.md", true);
    println("a: ", a >= 0);
    let b = open_checked("docs/language.md", false);
    println("b: ", b);
    let c = open_checked("/nonexistent", true);
    println("c: ", c);
    println("opened ", opened);
}
```

```text
a: true
  closed docs/language.md again
b: -22
c: -2
opened 2
```

### Inline assembly: `asm`

```text
AsmStmt    = "asm" AsmArch [ "(" [ AsmOperand { "," AsmOperand } [ "," ] ] ")" ] "{" { StringLit } "}" .
AsmArch    = "x86_64" | "aarch64" .
AsmOperand = [ Ident "=" ] ( "in" | "out" | "inout" ) "(" AsmWhere ")" Expr
           | Ident "=" "const" Expr
           | "clobber" "(" [ Ident { "," Ident } [ "," ] ] ")"
           | "nomem" .
AsmWhere   = "reg" | "freg" | Ident .             (* a register name *)
```

An `asm` statement puts machine instructions into a function. The compiler assembles them itself, with the same encoders it uses for the code it generates (there is no external assembler), so they appear in `magnesium asm` listings and in `-g` line tables like any other code.

<!-- check: name=asmdemo.mg -->
```rust
fn popcount(x: u64) u64 {
    var n: u64;
    asm x86_64 (out(reg) n, in(reg) x, nomem) { "popcnt {n}, {x}" }
    asm aarch64 (out(reg) n, in(reg) x, nomem, clobber(v31)) {
        "fmov d31, {x}"
        "cnt v31.8b, v31.8b"
        "addv b31, v31.8b"
        "fmov {n:w}, s31"
    }
    return n;
}

// returns the old value: an atomic increment of *p
fn fetch_add(p: *i64, v: i64) i64 {
    var old: i64 = v;
    asm x86_64 (in(reg) p, inout(reg) old) { "lock xadd [{p}], {old}" }
    asm aarch64 (in(reg) p, in(reg) v, out(reg) old, clobber(x16, x17)) {
        "again:"
        "ldaxr {old}, [{p}]"
        "add x16, {old}, {v}"
        "stlxr w17, x16, [{p}]"
        "cbnz w17, again"
    }
    return old;
}

fn main() {
    var counter: i64 = 40;
    let before = fetch_add(&counter, 2);
    println(popcount(0xff00ff), " ", before, " ", counter);
}
```

```text
16 40 42
```

**Architecture.** A block names the processor it is written for, `x86_64` or `aarch64`, and is compiled only when the program is built for that processor (`--arch`); for the other one it is checked (its operands are type-checked and its text is assembled with stand-in registers, so a typo is an error on both) but produces no code. Write one block per architecture side by side, as above, or put a block under `if ARCH_X86_64 { ... }`.

**Text.** Each string is one instruction, or several separated by `\n`. A line may begin with a label, `name:`, which is local to the block: jumps (`jmp`, `jcc`, `b`, `b.cond`, `cbz`, `tbz`, ...) may only go to labels of the same block. x86-64 text uses NASM's Intel syntax, as `magnesium asm` prints it (`;` starts a comment); AArch64 text uses the GNU syntax of `magnesium asm --arch aarch64` (`//` starts a comment). Mnemonics and register names may be in upper or lower case. `{name}` inserts an operand (`{0}`, `{1}`, ... by position, counting every operand but `clobber` and `nomem`); `{{` and `}}` are literal braces. A mistake in the text is reported at its column inside the string, prefixed with `asm:`.

**Operands** bind Magnesium values to registers:

| Operand | Meaning |
| --- | --- |
| `in(where) expr` | `expr` is evaluated before the block and is in that register when the block starts. The block must not change the register (use `inout` or a clobber). |
| `out(where) place` | After the block, the register's value is stored into `place`: a `var` local or global, a field or element of one, or `*p`. |
| `inout(where) place` | Both: the place's value goes in, the register's value comes back into the place. |
| `name = const expr` | A compile-time integer, inserted into the text as a number (`#{name}` on AArch64). No register. |
| `clobber(r, ...)` | Registers the block destroys; also `memory` and `flags` (see below). |
| `nomem` | A promise that the block reads and writes no memory. |

`where` is `reg` (an integer register chosen by the compiler), `freg` (a float register chosen by the compiler) or a register name: `rax` ... `r15` (any width names the register: `eax` is `rax`), `xmm0` ... `xmm15`; `x0` ... `x30` (or `w0` ...), `d0`/`s0`/`v0` ... for float registers. An operand's name is the one given with `name =`, else its expression when that is a plain identifier. Operands may be integers, `bool`s, pointers and function values (integer registers) or `f32`/`f64` (float registers). A value narrower than 8 bytes is extended to 64 bits as usual when it goes in; when it comes out, the compiler truncates and extends the register to the type again, so only the low bytes the type has matter (a `bool` output must be 0 or 1).

**Register names in the text.** `{x}` is spelled at the width of the operand's type: on x86-64 `rax` for 8 bytes, `eax` for 4, `ax` for 2, `al` for 1, and `xmm0` for floats; on AArch64 `x0` for 8 bytes, `w0` otherwise, `d0` for `f64` and `s0` for `f32`. A modifier picks another width: on x86-64 `{x:r}` `{x:e}` `{x:x}` `{x:l}` (64, 32, 16, 8 bits); on AArch64 `{x:x}` `{x:w}`, and for float operands `{x:b}` `{x:h}` `{x:s}` `{x:d}` `{x:q}` and `{x:v}` (followed by an arrangement: `{x:v}.16b`). Inside `[...]` an x86-64 operand always names the 64-bit register.

**What the compiler guarantees.** All register operands of a block get different registers, except that an `in` and an `out` may name the same fixed register (that is how a value comes back where it went in: `in(rax) n, out(rax) r`); two inputs or two outputs in one register are an error. A `reg`/`freg` operand never gets a register the block names in an operand or a clobber. Every register the block names is treated as destroyed: no value is kept in it across the block. Callee-saved registers the block uses (x86-64: `rbx rbp r12`-`r15`; AArch64: `x19`-`x28`, `d8`-`d15`) are saved and restored by the function's prologue and epilogue, and clobbering AArch64's link register `x30` makes the function save it. The compiler's scratch registers (x86-64 `r10 r11 xmm14 xmm15`, AArch64 `x8 x16 x17 v30 v31`) can be used as fixed operands and clobbers like any other. `rsp` (x86-64), `sp`, `x18` (the platform register) and `x29` (the frame pointer, AArch64) cannot be operands or clobbers.

**What the block must do.** Leave the stack pointer as it found it (balanced `push`/`pop` is fine; there is no red zone, and the frame is addressed from the stack pointer, so do not rely on its layout); not change `in`-only registers, nor any register it does not declare; not leave the block: `call`, `ret`, `bl`, `br`, indirect jumps and jumps to outside labels are rejected (and `loop`/`jrcxz` are not supported); not depend on what the compiler does around it. The flags are always assumed destroyed (`clobber(flags)` says it again).

**Side effects.** Every block is volatile: it runs exactly as often as control reaches it, and the optimizer never removes it (not even when its outputs are unused), merges two blocks, or moves a block, a call, a volatile access or another block across it. A block is assumed to read and write any memory it can reach (through pointers it gets and through globals), so memory values are not kept in registers across it, stores before it are not dropped, and loads are not hoisted out of loops containing it; `clobber(memory)` says so explicitly. With `nomem` the block promises not to touch memory, and ordinary loads and stores may be optimized across it (it still stays in place).

**The instructions.** x86-64: `mov` (all forms, also `mov r64, imm64`), `movzx movsx movsxd lea xchg push pop cmovCC setCC bswap`, `cbw cwde cdqe cwd cdq cqo`; `add or adc sbb and sub xor cmp test inc dec neg not mul imul div idiv`; `shl sal shr sar rol ror rcl rcr` (by 1, an immediate or `cl`), `shld shrd`; `popcnt lzcnt tzcnt bsf bsr bt bts btr btc`; `xadd cmpxchg cmpxchg8b cmpxchg16b`, and `lock` before the read-modify-write forms with a memory destination; `syscall rdtsc rdtscp rdpmc cpuid pause mfence lfence sfence nop` (also `nop r/m`), `int3 int ud2 hlt clc stc cmc cld std rdrand rdseed clflush prefetcht0 prefetcht1 prefetcht2 prefetchnta`; the string instructions `movs stos lods scas cmps` (`b w d q`) with `rep`, `repe`, `repne`; SSE/SSE2 `movd movq movss movsd movaps movups movapd movupd movdqa movdqu`, `addss`/`sd` `subss mulss divss sqrtss minss maxss` (and `sd`), `ucomiss ucomisd comiss comisd cvtsi2ss cvtsi2sd cvttss2si cvttsd2si cvtss2si cvtsd2si cvtss2sd cvtsd2ss`, `xorps xorpd andps andpd andnps orps orpd pxor pand pandn por padd`/`psub` (`b w d q`), `pcmpeqb pcmpeqw pcmpeqd pmovmskb`, `crc32`; `jmp` and `jCC` to the block's labels. Not supported: AVX and other VEX/EVEX encodings, x87, segment registers, `ah`-`dh`, 32-bit addressing, absolute addresses and symbols (pass an address as an operand). AArch64: `mov movz movn movk` (an immediate `mov` must fit one instruction, as for clang), `add adds sub subs cmp cmn neg negs` (immediates, shifted and extended registers), `and orr eor ands bic bics orn eon tst mvn` (logical immediates, shifted registers), `adc adcs sbc sbcs mul mneg madd msub smull umull smnegl umnegl smaddl umaddl smsubl umsubl smulh umulh sdiv udiv lsl lsr asr ror clz cls rbit rev rev16 rev32 csel csinc csinv csneg cset csetm cinc cinv cneg ubfx sbfx bfi bfxil ubfiz sbfiz ubfm sbfm bfm extr sxtb sxth sxtw uxtb uxth ccmp ccmn`; `ldr str ldrb strb ldrh strh ldrsb ldrsh ldrsw` (offset, pre- and post-index, register offset), `ldur stur` and their byte, halfword and signed forms, `ldp stp ldpsw`; `ldxr ldaxr stxr stlxr ldar stlr ldxp ldaxp stxp stlxp` (with `b` and `h` forms), the ARMv8.1 atomics `ldadd ldclr ldeor ldset ldsmax ldsmin ldumax ldumin swp cas` (with `a`, `l`, `al` and `b`, `h`) and `stadd stclr steor stset stsmax stsmin stumax stumin` (with `l` and `b`, `h`); `svc brk udf nop yield wfe wfi sev sevl isb dmb dsb clrex`, `mrs`/`msr` of `nzcv fpcr fpsr tpidr_el0 tpidrro_el0 cntvct_el0 cntpct_el0 cntfrq_el0 ctr_el0 dczid_el0 midr_el1 mpidr_el1 revidr_el1 id_aa64isar0_el1 id_aa64pfr0_el1`, `dc zva civac cvac cvau`, `ic ivau`, `crc32b`/`h`/`w`/`x` and `crc32c...`; scalar `fmov fadd fsub fmul fdiv fmax fmin fmaxnm fminnm fnmul fabs fneg fsqrt frint* fcmp fcmpe fccmp fcsel fcvt scvtf ucvtf fcvtzs fcvtzu fcvtns fcvtnu fcvtps fcvtpu fcvtms fcvtmu fcvtas fcvtau fmadd fmsub fnmadd fnmsub`; vector `add sub mul mla mls and orr eor bic orn bsl bit bif cmeq cmgt cmge cmhi cmhs smax smin umax umin addp sshl ushl zip1 zip2 uzp1 uzp2 trn1 trn2 neg abs mvn cnt rev64 fadd fsub fmul fdiv fmax fmin fmaxnm fminnm fmla fmls faddp fcmeq fcmge fcmgt fneg fabs fsqrt scvtf ucvtf fcvtzs fcvtzu shl ushr sshr ext dup umov smov ins movi` (zero only) `addv smaxv sminv umaxv uminv uaddlv`; `b b.CC cbz cbnz tbz tbnz adr` to the block's labels. Not supported: SVE, register lists (`ld1 {...}`), literal loads. Every form is checked byte for byte against NASM and clang (`tests/check_asm_forms.sh`), from the text as written and from the listing.

### `match`

```text
Match = "match" Expr "{" { Arm } "}" .
Arm   = ( Pattern { "," Pattern } | "else" ) [ "if" Expr ] "=>" Block [ "," ] .
```

`match v { ... }` tests `v` against the patterns of each arm in order and runs the block of the first arm with a pattern that matches (and whose guard, if it has one, is true). Then execution continues after the `match`; there is no fall-through. `match` is a statement and has no value.

**Integers, enums and `bool`.** When `v` is an integer (including a plain enum) or a `bool`:

- Patterns must be compile-time constants (literals, constants, enum members, constant expressions) of `v`'s type; a literal takes that type.
- A value may appear in only one pattern (error: "this value is already matched by an earlier arm"), except after an arm with a guard.
- `else =>` (or `_ =>`) matches everything else and must be the last arm. Without it, a value that matches nothing runs nothing.
- There are no ranges or bindings in these patterns; use a guard.

**Enums with payloads.** When `v` is a value of an [enum with payloads](#enums-with-payloads), or a pointer to one, the patterns are those of the next section, and the match must be **exhaustive**: every variant must be handled by an arm without a guard, or the last arm must be `_ =>` (or `else =>`). Otherwise it is an error that lists what is missing, down into the payloads:

```text
prog.mg:9:5: error: `match` on `Option[Shape]` does not handle every variant: missing `Option.None` and `Option.Some(Shape.Empty)`
      = help: add an arm for each, or a final `_ => { ... }` arm
```

A pattern that can match nothing that the arms before it (without guards) do not already match is an error too ("this pattern is unreachable"). Because the match is exhaustive, a function whose `match` returns from every arm needs no `return` after it.

**Guards.** `pattern if cond =>` runs the arm only when `cond` (a `bool`, which may use the arm's bindings) is true; otherwise matching goes on with the next arm. An arm with a guard counts for nothing in the exhaustiveness check.

**Several patterns.** `A, B =>` matches either; with patterns that bind names, each pattern must bind the same names with the same types.

**Bindings.** When `v` is an enum value, each name a pattern binds is a new variable (immutable, like `let`) holding a copy of that part of the payload. When `v` is a *pointer* to an enum (`match &shape`, or `match self` in a method that takes `self: *Shape`), each binding is a pointer to that part of the payload instead, so the payload can be read and changed in place. Bindings are visible in the guard and in the arm's block.

```rust
enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }

fn Shape.area(self: *Shape) f64 {
    match self {                       // a pointer: r, w and h are pointers into the payload
        Shape.Circle(r) => { return 3.0 * *r * *r; }
        Shape.Rect { w, h } => { return *w * *h; }
        Shape.Empty => { return 0.0; }
    }
}

fn describe(s: Shape) {
    match s {
        Shape.Circle(r) if r > 10.0 => { println("a big circle"); }
        Circle(r) => { println("a circle of radius ", r); }    // the variant alone
        Rect { w, h: height } => { println("a ", w, " by ", height, " rectangle"); }
        _ => { println("nothing"); }
    }
}

fn main() {
    var s = Shape.Circle(2.0);
    describe(s);
    match &s { Shape.Circle(r) => { *r *= 10.0; } _ => {} }  // changes s
    describe(s);
    describe(Shape.Rect { w: 2.0, h: 3.0 });
    describe(Shape.Empty);
    println(s.area(), " ", Shape.Rect { w: 2.0, h: 3.0 }.area());
}
```

```text
a circle of radius 2
a big circle
a 2 by 3 rectangle
nothing
1200 6
```

The compiled code loads the tag once and tests the arms one after the other; the last arm of an exhaustive match is not tested at all.

### Patterns

```text
Pattern        = "_" | VariantPattern | TuplePattern | Expr .        (* Expr: a constant *)
VariantPattern = [ TypePath "." ] Ident
                 [ "(" Pattern { "," Pattern } [ "," ] ")"
                 | "{" FieldPattern { "," FieldPattern } [ "," ] "}" ] .
FieldPattern   = Ident [ ":" Pattern ] .
TuplePattern   = "(" Pattern "," Pattern { "," Pattern } [ "," ] ")" .
```

Patterns are used by [`match`](#match) and [`is`](#is-testing-a-pattern). Against a value of an enum with payloads:

| Pattern | Matches |
| --- | --- |
| `_` | anything |
| `Shape.Circle`, `Circle` | the variant, whatever its payload |
| `Shape.Circle(p)` | the variant, if its payload matches `p` (one pattern per payload value) |
| `Shape.Rect { w, h: p }` | the variant, if the named fields match: `w` alone binds the field `w`, `h: p` matches `h` against `p`; fields not named match anything |

`TypePath` names the matched value's enum in any way that names it: `Shape`, an alias, `m.Shape`, `Option` (no type arguments needed) or `Option[i64]`. It may be left out: `Some(x)` names the variant `Some` of whatever enum the matched value has. Inside a payload, a pattern can be:

- `_`, or a name, which binds that part of the payload (a name that is a variant of the payload's own enum is that variant: `Some(Empty)`);
- another variant pattern, to any depth: `Some(Shape.Circle(r))`, `Some(Shape.Rect { w: _, h })`;
- a compile-time constant, for an integer, enum or `bool` payload field: `Token.Op('+')`, `Some(0)`, `Paren { open: true }`. A float payload can only be matched with a name or `_` (use a guard), and a name never matches a named constant: it binds a new variable (use a guard, `Some(c) if c == LIMIT`).

The exhaustiveness check knows that `false` and `true` are all the values of a `bool`, and that integers have too many values to list: an arm `Some(0)` does not handle `Some(1)`.

Against a [tuple](#tuples), `(p, q, ...)` (one pattern per element) matches when every element matches its pattern; elements are matched like payload values above (names bind, `_`, constants, variant and tuple patterns to any depth). The matched value of such a `match` can be a tuple, a pointer to one (names then bind pointers into it, as for enums), or a tuple literal, which is evaluated once: `match (x, opt) { ... }`. A `match` on a tuple must be exhaustive, checked like one on an enum with payloads, and `is` takes tuple patterns too (`if pair is (Some(a), Some(b)) { ... }`).

```rust
import "std/option";

fn describe(p: (i64, Option[i64])) *u8 {
    match p {
        (0, None) => { return "nothing"; }
        (_, Some(v)) if v < 0 => { return "negative"; }
        (_, Some(_)) => { return "something"; }
        (_, None) => { return "only a number"; }
    }
}

fn main() {
    println(describe((0, Option.None)), ", ", describe((1, Option.Some(-5))), ", ", describe((2, Option.Some(5))));
}
```

```text
nothing, negative, something
```

## 10. Constants and compile-time evaluation

A **compile-time constant expression** is built from literals, `true`, `false`, named constants, enum members, `sizeof(T)`, `alignof(T)`, `offsetof(T, field)`, `OS_MACOS`, `OS_LINUX`, `ARCH_X86_64`, `ARCH_AARCH64`, the unary operators `- ~ !`, the binary arithmetic, bitwise, shift, comparison and logical operators, and `as` between integers, floats and booleans (`const_eval()` in `gen.c`). In array lengths, enum values and `match` patterns, integer arithmetic is done in 64 bits, wrapping; a global initializer is folded in the global's type, exactly like the same expression in code. Division by zero is an error. `a.len` of an array is not a constant expression.

Constant integer expressions are required in four places:

| Where | Example |
| --- | --- |
| array lengths | `var buf: [PAGE * 2]u8;` |
| enum member values | `enum Flag { A = 1 << 0, B = 1 << 1 }` |
| global variable initializers | `var limit: i64 = MAX - 1;` |
| `match` patterns | `match c { 'a', 'b' => { } }` |

Everywhere else the compiler also folds whatever it can: an operation on two constants is computed at compile time, `if` and `while` on a constant condition keep only the branch that runs, and multiplication, division and remainder by constants become shifts, masks and multiplications. This is why `if OS_MACOS { ... } else { ... }` and `if DEBUG { ... }` with `const DEBUG = false;` cost nothing at run time.

## 11. Built-in functions and constants

These are provided by the compiler itself (`gen_builtin()` in `gen.c`), not by the library:

| Built-in | Meaning |
| --- | --- |
| `print(a, b, ...)` | Prints each argument in turn, with no separator: a `*u8` or `*i8`, and a pointer to a byte array (`&buf`, a `*[N]u8`), as a NUL-terminated string, a `[]u8` as exactly its `len` bytes, a signed integer in decimal, an unsigned integer in decimal (so a `u8` such as `'a'` prints as `97`), a `bool` as `true`/`false`, a float like `print_float` (up to 6 decimals, trailing zeros dropped), any other pointer or function value in hexadecimal (`0x1000020a0`), and a value of a type that implements [`Display`](#traits) (a struct, an enum with payloads, a `*dyn Display`) as its `fmt` writes it. Other structs, arrays and other slices are an error. Takes any number of arguments, including none. Returns nothing. |
| `println(...)` | `print`, then a newline. |
| `printf(fmt, ...)` | Prints the format string `fmt`, a string literal, with each `{}` replaced by the next argument; see [Formatted output](#formatted-output). Returns nothing. |
| `printfln(fmt, ...)` | `printf`, then a newline. |
| `eprintf(fmt, ...)`, `eprintfln(fmt, ...)` | The same on standard error. Buffered standard output is flushed first, so the two stay in order. |
| `format(dest, fmt, ...)` | Formats into `dest` instead of printing, and returns an `i64`; see [Formatted output](#formatted-output). |
| `assert(cond)` | Does nothing when `cond` (a `bool`) is true. Otherwise flushes buffered output, prints `panic: assertion failed at file.mg:LINE` on standard error and exits with status 1. Never removed, also not by `--unchecked`. |
| `syscall(n, a1, ..., a6)` | Executes the `syscall` instruction with number `n` and up to six arguments (integers, `bool`s or pointers; literals are `i64`). Returns the kernel's result as `i64`. Errors are returned as `-errno` on both systems (on macOS, where the kernel reports errors with the carry flag, the compiler negates the value for you). |
| `sqrt(x)` | Square root of an `f32` or `f64`, one `sqrtsd`/`sqrtss` instruction. A literal argument is `f64`. |
| `mem_copy(dst, src, n)` | Copies `n` bytes from pointer `src` to pointer `dst` (`rep movsb`). The regions should not overlap. |
| `mem_fill(dst, byte, n)` | Sets `n` bytes at `dst` to `byte` (a `u8`; `rep stosb`). |
| `sizeof(T)` | The size of `T`, a constant (this one is a keyword). |
| `alignof(T)` | The alignment of `T`, an `i64` constant. `T` is written as in `sizeof`. |
| `offsetof(T, field)` | The offset of `field` in the struct or union `T`, an `i64` constant. |
| `volatile_load(p)` | Reads the value `p` points to (`p: *T`, `T` an integer, `bool`, float or pointer type) with exactly one load of `T`'s size. See [Volatile accesses](#volatile-accesses). |
| `volatile_store(p, v)` | Writes `v` (converted to `T`) where `p: *T` points, with exactly one store. |
| `OS_MACOS`, `OS_LINUX` | `bool` constants: which system the program is being compiled for (`--target`). |
| `ARCH_X86_64`, `ARCH_AARCH64` | `bool` constants: which processor the program is being compiled for. |

`print` and `println` are compiled into calls to the runtime's `print_str`, `print_int`, `print_uint`, `print_bool`, `print_float`, `print_hex` and `print_char`, and the formatting functions into calls to `std/fmt`, so with `--no-std` they are unavailable (error: "the runtime function `print_str` is missing"). The others need no runtime.

The built-in names are not reserved: a function declared with the same name (say `fn sqrt(x: f64) f64`) replaces the built-in in the whole program, and a local variable with the same name hides it.

The [standard library](README.md#standard-library) provides everything else, starting with `std/core`, which every program includes.

### Volatile accesses

`volatile_load(p)` and `volatile_store(p, v)` are for memory that something other than the program's own code can see or change: device registers, memory shared with another process or the kernel, a variable a signal handler sets. Each is exactly one load or store of the type's size at that address, in the program's order relative to every other volatile access, every call and every `asm` block. The optimizer never removes one (also when the loaded value is unused), merges two, forwards a stored value to a later load, keeps a loaded value for later, hoists one out of a loop or vectorizes a loop that contains one; `tests/check_volatile.sh` checks this in the optimized code. Ordinary loads and stores may still be moved around them, as in C. There is no `volatile` type qualifier; volatile accesses are not atomic and do not order the accesses of other processors (use `asm` with `lock`, `dmb` or the acquire/release instructions for that).

```rust
var flag: i32;

fn wait_for_flag() {
    while volatile_load(&flag) == 0 { } // reloaded on every iteration
}
```

### Formatted output

`printf`, `printfln`, `eprintf`, `eprintfln` and `format` take a **format string**, which must be a string literal (or a `const` whose value is one), followed by the values to put into it. **Placeholders are written `{}`, not `%d`:** a C-style `%d` is just text (when the number of arguments does not match, the error points this out).

```text
Placeholder = "{" [ ":" Spec ] "}" .                      "{{" and "}}" stand for "{" and "}"
Spec        = [ [ Fill ] Align ] [ "+" ] [ "#" ] [ "0" ] [ Width ] [ "." Precision ] [ Type ] .
Align       = "<" | ">" | "^" .
Type        = "d" | "x" | "X" | "b" | "o" | "c" .
```

The compiler takes the format string apart when it compiles the call and checks it against the arguments: there must be exactly one argument per placeholder, every argument must be printable, and every spec must suit its argument's type. Each mistake is an error that points at the placeholder (or at the extra argument).

`{}` prints a value exactly as `println` does: integers in decimal (a `u8` too: `{:c}` prints it as a character), `bool` as `true` or `false`, floats like `print_float`, `*u8` and `*[N]u8` as C strings, `[]u8` as its bytes, and other pointers and function values as `0x...` in hexadecimal, and a value whose type implements [`Display`](#traits) as its `fmt` writes it (only with `{}`: a spec on such a value is an error). Other structs, arrays and other slices are an error. The parts of a spec:

| Part | Meaning | Applies to |
| --- | --- | --- |
| `Width` | at least this many characters (UTF-8 code points), padded; at most 1000 | everything |
| `Align`, `Fill` | `<` left, `>` right, `^` centred, padded with `Fill` (any printable ASCII character but `{` and `}`; a space by default). Without an alignment, numbers go right and text and `bool` left | everything |
| `+` | a `+` before positive numbers (and zero) | integers, floats |
| `0` | pad with zeros after the sign and the `0x` (not together with an alignment) | integers, floats, pointers |
| `.Precision` | floats: exactly that many decimals, rounded as `print_fixed` does (at most 18 are computed); text: at most that many code points | floats, text |
| `x` `X` `b` `o` | hexadecimal (lower or upper case), binary, octal. A negative number shows its bits at its own width: `{:x}` of `-1 as i8` is `ff` | integers; `x` and `X` also pointers |
| `#` | with `x`, `X`, `b`, `o`: the prefix `0x`, `0b`, `0o` | |
| `d` | decimal (the default) | integers |
| `c` | the low byte as a character | integers |

```rust
fn main() {
    let name = "Mg";
    let n = 42;
    printfln("{} has {} protons", name, 12);
    printfln("[{:6}] [{:<6}] [{:^6}] [{:>6}] [{:06}] [{:+}]", n, n, n, name, -n, n);
    printfln("{:x} {:#x} {:#010X} {:b} {:#o} {:c}", 255, 255, 255, 5, 8, 65);
    printfln("{} {:.2} {:8.3}| {:.3}", 3.14159, 3.14159, 2.5, "truncated");
    printfln("{{}} is a placeholder, {} is not", "%d");
}
```

```text
Mg has 12 protons
[    42] [42    ] [  42  ] [    Mg] [-00042] [+42]
ff 0xff 0x000000FF 101 0o10 A
3.14159 3.14    2.500| tru
{} is a placeholder, %d is not
```

The arguments are evaluated one at a time, left to right, as their placeholders are reached.

**Destinations.** `printf` writes to the same buffered standard output as `print`. `eprintf` writes to standard error, after flushing standard output, collecting the text in a 256-byte buffer on the stack (so a message usually takes one `write`). `format(dest, fmt, ...)` writes into `dest` and returns an `i64`:

| `dest` | What happens | `format` returns |
| --- | --- | --- |
| `[]u8` or `*[N]u8` (`&buf`) | the text is stored like C's `snprintf`: at most `len - 1` bytes, then a NUL (nothing at all into an empty buffer) | the length of the whole text, so a result `>= len` means it was cut off |
| `*StrBuf` (needs `import "std/str";`) | appended; the buffer grows as needed | the number of bytes appended |
| `*FmtOut` | each piece of text is handed to `out.write(out, ptr, len)`, a function of your own; `out.ctx` is free for it | the number of bytes produced |

`FmtOut` is declared in `std/fmt` (part of `std/core`):

```rust
// fragment
struct FmtOut {
    write: fn(*FmtOut, *u8, i64), // receives the text, piece by piece
    ctx: *void,                   // free for `write`
    buf: *u8, cap: i64, used: i64, // used by the built-in destinations
    len: i64,                     // bytes produced so far
}
```

```rust
import "std/str";

// A destination of our own: standard output, in capitals.
fn shout(out: *FmtOut, p: *u8, n: i64) {
    for i in 0..n { print_char(char_upper(p[i])); }
}

fn main() {
    var buf: [8]u8;
    let n = format(&buf, "{}-{}", 2024, 12);
    println(n, " ", &buf);
    let cut = format(&buf, "{}", "far too long");
    println(cut, " ", &buf);
    var sb: StrBuf;
    for i in 0..3 { format(&sb, "<{:02}>", i); }
    println(sb.str());
    var loud = FmtOut { write: shout };
    format(&loud, "{} warnings, {}\n", 0, "all good");
}
```

```text
7 2024-12
12 far too
<00><01><02>
0 WARNINGS, ALL GOOD
```

A placeholder without a spec in `printf` and `printfln` compiles to the same call as in `println`; everything else becomes calls of `rt_fmt_int`, `rt_fmt_uint`, `rt_fmt_float`, `rt_fmt_str` and `rt_fmt_bool` in `std/fmt`, with the spec packed into one integer constant.

## 12. Program entry and exit

Every program must have a function `main` with one of these signatures:

```text
fn main()                                fn main(argc: i64, argv: **u8)
fn main() i64                            fn main(argc: i64, argv: **u8) i64
fn main() i32                            fn main(argc: i64, argv: **u8) i32
```

`argc` is the number of command-line arguments including the program name, `argv[0]` to `argv[argc - 1]` are the arguments as NUL-terminated strings, and `argv[argc]` is null. The environment strings follow, after that null pointer (`argv + argc + 1` is the start of the null-terminated `envp` array, on both systems).

What happens around `main` (the `_start` stub, written by `backend_run()` in `back.c`):

1. The kernel starts the process at the stub with `argc` at the top of the stack and the `argv` pointers above it. There is no dynamic loader and no C runtime.
2. The stub passes `argc` and `argv` to `main` and aligns the stack.
3. When `main` returns, its result (0 if it returns nothing; an `i32` result is sign-extended) is passed to `exit` from `std/core`, which flushes buffered output and makes the exit system call. With `--no-std`, the stub makes the system call itself.

The exit status the parent sees is the low 8 bits of the value: returning 256 gives 0, returning -1 gives 255. Global variables are initialized before the program starts (they are part of the executable file); there are no constructors and nothing runs before `main`.

Ways to end a program:

| | Flushes buffered output | Status |
| --- | --- | --- |
| `return` from `main` | yes | the returned value |
| `exit(code)` | yes | `code` |
| `panic(msg)` | yes | 1, after printing `panic: msg` to stderr |
| a failed bounds check or `assert` | yes | 1, after printing `panic: ...` with the file and line to stderr |
| `sys_exit(code)` | **no** | `code` |
| a trap or crash | **no** (pending output is lost) | killed by a signal |

## Undefined behaviour and traps

Magnesium checks types at compile time; at run time it checks the indexes of arrays and slices (see [Bounds checks](#bounds-checks): a failure prints a message and exits with status 1) and `assert`, and nothing else. The following **trap**: the CPU or the kernel stops the program with a signal, deterministically. `magnesium run` reports `magnesium: program killed by signal N` and exits with 128 + N; a shell reports the same status.

| What | Signal |
| --- | --- |
| integer division or remainder by zero | `SIGFPE` (8) |
| `i32`/`i64` division or remainder of the minimum value by -1 | `SIGFPE` (8) |
| reading or writing through `null` (or any address in the unmapped first page(s)) | `SIGSEGV` (11) |
| writing to a string literal (it is in read-only memory) | `SIGBUS` (10) on macOS, `SIGSEGV` on Linux |
| calling a null function value | `SIGSEGV` (11) |
| running out of stack (deep recursion that is not a tail call) | `SIGSEGV` (11) |
| `panic(msg)`, a failed bounds check, a failed `assert` | not a signal: exits with status 1 |
| a heap error the allocator detects (double free, invalid free, damaged canary or poison) | not a signal: exits with status 1 ([details](heap.md#hardening)) |
| an overflow past a huge heap block (above 1 MiB) into its guard page | `SIGSEGV` (11) or `SIGBUS` (10, macOS) |

Two caveats. The optimizer removes computations whose result is never used, so a division whose result is unused may disappear and then not trap. And `return f(x)` is compiled as a jump (a tail call) when nothing of the caller's frame is still needed, so a recursion through tail calls does not use stack and does not overflow; with `-g` tail calls are off.

The following are **undefined behaviour**. The compiler does not detect them and assumes they do not happen; the program may crash, compute garbage, or appear to work:

- indexing a raw pointer outside the object it points into (raw pointers are not checked), and any out-of-range index in a program built with `--unchecked`;
- pointer arithmetic that leaves the object (beyond one past its end), and dereferencing such a pointer. The optimizer relies on this: it assumes an index or offset stays inside the object it starts from (so `a[i]` and `b[j]` of two different globals never refer to the same memory) and that address arithmetic does not wrap around, and may keep a value in a register across a store it believes cannot touch it;
- using a slice after the memory it points into is freed, or a slice of a local array after its function has returned (slices do not own memory);
- using memory after `free`, freeing twice, or freeing a pointer that did not come from `alloc`/`realloc`. The allocator detects many of these at run time (freeing twice or an invalid pointer always, while the block has not been handed out again; writes after free into the poisoned part of a block before it is reused; overflows past the end of a block when it is freed), see [The heap](heap.md#hardening), but not all: reads of freed memory, and anything done through a pointer to a block that has been reused, go unnoticed;
- using a pointer to a local variable after its function has returned;
- reading a variable declared `= undefined` before writing it: the value is arbitrary, and the optimizer may assume any value it likes (two reads need not agree);
- a shift count, computed at run time, that is negative or not less than the operand's width;
- `mem_copy` with overlapping regions (the copy runs forwards, byte by byte);
- calling a function through a function value of the wrong type (after a cast);
- casting an integer to a pointer that does not point to a live object, then using it;
- an `asm` block that breaks its rules: it changes a register it does not declare (as an output or a clobber), changes an `in`-only register, leaves the stack pointer changed, accesses memory after promising `nomem`, or writes an output of a type narrower than 8 bytes as anything but that type (for `bool`: 0 or 1). The compiler cannot see inside the text;
- reading a union field other than the one last written, when the bytes are not a valid value of its type (any bit pattern is a valid integer or float; a `bool` must be 0 or 1).

Not undefined, but worth knowing: integer overflow wraps (it is defined); floating-point operations never trap; an out-of-range float-to-integer conversion gives an unspecified value but does no harm.

**Compiler limits.** An object (a type, a global, a local) may not be 2 GiB or larger, and code may not be nested more than 1500 levels deep (blocks, `else if` chains, parentheses, operators: "code is nested too deeply" or "expression is too deep or too long; split it into several statements").

## 14. Imports and the global namespace

### `import`

```text
Import = "import" StringLit [ "as" Ident ] ";" .
```

`import "name";` is allowed only at the top level. It includes the file `name` refers to, looked up in this order (`resolve_import()` in `parse.c`):

1. `name` relative to the directory of the importing file;
2. `name.mg` relative to that directory;
3. `LIB/name.mg`;
4. `LIB/name`.

`LIB` is the library directory: the `MAGNESIUM_LIB` environment variable if it is set, otherwise the first of `lib/`, `../lib/magnesium/` and `../lib/` (relative to the directory holding the compiler executable) that contains a `std` directory (`find_lib_dir()` in `main.c`). So `import "std/fs";` finds `lib/std/fs.mg`, and `import "util";` finds `util.mg` next to the importing file.

A file is included at most once, however many files import it and by whatever path (files are identified by their real path), so circular imports are harmless. An import that cannot be found is an error. `lib/std/core.mg` is always included first, unless `--no-std` is given. There is no conditional import.

### One global namespace

A file included with a plain `import "name";` (and the main file, and `std/core`) is **open**: all its public struct names, enum names, functions (including methods, which are named `Type.method`), global variables, constants and type aliases join **one namespace** shared by the whole program, together with the built-in type names (`i64`, `bool`, `void`, `isize`, ...). Declaring the same name twice in that namespace is an error (`` `name` is already defined `` or `` function `name` is already defined ``), even in different files. This is how every program written before modules works, and how the standard library is organized.

Consequences:

- Libraries meant to be imported plainly prefix their names: `sort_i64`, `Rng.new`, `read_file`. A new module must not reuse a name that another module, or `std/core`, already defines.
- `std/core` is in every program, so its names are taken everywhere: the functions listed in [std/core](std/core.md#reserved-names) and also its internal globals and constants (`STDIN`, `STDOUT`, `STDERR`, `OUT_CAP`, `out_buf`, `out_len`, `IN_CAP`, `in_buf`, `in_pos`, `in_len`, the heap's `rb`, `Ribbon` and every name starting with `rb_`, `Rb` or `RB_`, and the bounds-check handlers and their state, whose names start with `rt_` or `RT_`). Names starting with `rt_` are reserved for code the compiler calls.
- Enum members are qualified by their enum (`Color.Red`), so two enums may have members with the same name. Struct fields are per struct. A type alias is a name in the namespace like any other type name.

What can shadow a global name: a local variable or parameter (inside its scope it hides a function, global or constant of the same name, so `let print_int = 3;` hides the function), and a declared function hides a built-in function of the same name everywhere.

### Modules: `import "name" as m;`

`import "name" as m;` includes the file in the same way, and makes its public names reachable from the importing file as `m.x`: functions `m.f(...)` and `m.f` as a value, generic functions `m.f[T]`, types `m.Point` and `m.Vec[i64]` (in types, struct literals `m.Point { x: 1 }` and static functions `m.Point.new()`), constants `m.LIMIT`, enum members `m.Color.Red`, and global variables `m.count`, which can be assigned and have their address taken. The module name `m` belongs to the importing file only, may not be the name of a declaration in that file, and is hidden by a local variable of the same name.

**A file that no file imports plainly stays closed**: its names do not enter the shared namespace, so they cannot collide with anything, and another file can only reach them through a module name. Inside the file itself, its own names are used as usual. A program can therefore import two libraries that both define a `Point`, as long as it imports them with names.

**A plain import anywhere opens the file** for the whole program: if one file writes `import "shapes" as s;` and another writes `import "shapes";`, then `shapes.mg` is open, its names are shared (and can collide with the program's), and `s.Square` still works. The two files below, with `shapes.mg` defining a struct `Square`, show the collision this can cause:

<!-- check: skip -->
```rust
// opener.mg
import "shapes";                       // opens shapes.mg for everyone
```

<!-- check: skip -->
```rust
import "shapes" as s;
import "opener";
struct Square { n: i64 }               // error: `Square` is already defined
fn main() { }
```

```text
prog.mg:3:8: error: `Square` is already defined
    3 | struct Square { n: i64 }               // error: `Square` is already defined
      |        ^
      = help: the other `Square` is declared at ./shapes.mg:1; the names of a file imported without `as` are shared by the whole program
```

### Private declarations: `priv`

`priv` before `fn`, `struct`, `enum`, `const`, `var` or `type` makes the declaration private to its file: other files cannot use it, neither by its name nor as `m.name` (error: `` `name` is private to `file.mg` ``), and it never collides with another file's names. `priv` is special only at the start of a top-level declaration, so it remains usable as a name elsewhere.

How a name written in a file is found: first the local variables, then the file's own declarations (private and public, and those of a closed file), then the shared namespace, then the built-ins. So a private name, or a name in a closed file, takes precedence over a shared name inside its own file.

Methods belong to their struct: `v.m()` and `m.Point.new()` work wherever the struct's values are, also in files that cannot name the struct. `fn S.m` declares a method of the struct `S` as the declaring file sees it (its own, or a shared one), and `priv fn S.m` is a method that only its file can call. Method names are unique per struct. A generic's body sees the names of the file where it is declared, private ones included; its type arguments come from where it is used.

Private functions and globals, and those of closed files, are local symbols in the executable (not exported in the symbol table), so two files may each have a private `helper` and the executable holds two local symbols of that name (in `magnesium asm` listings they are told apart by their number: `helper.12`). `main` must be a public function.

```rust
import "std/map" as maps;          // std/map stays closed unless something imports it plainly

priv fn count_words(text: []u8, out: *maps.StrMap[i64]) {
    var start = 0;
    for i in 0..=text.len {
        if i == text.len || text[i] == ' ' {
            if i > start { *out.entry(text[start..i]) += 1; }
            start = i + 1;
        }
    }
}

fn main() {
    var m: maps.StrMap[i64];
    count_words("the cat and the hat and the bat", &m);
    println(m.get_or("the", 0), " ", m.get_or("and", 0), " ", m.get_or("dog", 0), " ", m.len());
}
```

```text
3 2 0 5
```

## 15. Grammar

The complete syntax, as accepted by `parse.c`. `Ident`, `IntLit`, `FloatLit`, `CharLit` and `StringLit` are the tokens of [section 2](#2-lexical-structure).

```ebnf
Program     = { TopDecl } .
TopDecl     = Import | ImplDecl
            | [ "priv" ] ( FnDecl | StructDecl | EnumDecl | TypeAlias | ConstDecl | GlobalVar | TraitDecl ) .
                                                       (* `priv` is special only here *)
Import      = "import" StringLit [ "as" Ident ] ";" .
FnDecl      = "fn" Ident [ TypeParams ] [ "." Ident [ TypeParams ] ]
              "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .
TypeParams  = "[" TypeParam { "," TypeParam } [ "," ] "]" .
TypeParam   = Ident [ ":" Bound { "+" Bound } ] .
Bound       = [ Ident "." ] Ident .                    (* a trait *)
Param       = Ident ":" Type .
StructDecl  = [ Align ] [ "packed" ] ( "struct" | "union" ) Ident [ TypeParams ]
              "{" [ Field { ( "," | ";" ) Field } [ "," | ";" ] ] "}" .
Field       = [ Align ] Ident ":" Type .
Align       = "align" "(" Expr ")" .                 (* `union`, `packed`, `align` are special only here *)
EnumDecl    = "enum" Ident [ TypeParams ] "{" [ Member { "," Member } [ "," ] ] "}" .
Member      = Ident [ Payload ] [ "=" Expr ] .         (* a payload or type parameters: an enum with payloads *)
Payload     = "(" Type { "," Type } [ "," ] ")"
            | "{" Field { "," Field } [ "," ] "}" .
TypeAlias   = "type" Ident [ TypeParams ] "=" Type ";" .  (* `type` is special only here *)
ConstDecl   = "const" Ident [ ":" Type ] "=" Expr ";" .
GlobalVar   = [ Align ] "var" Ident ( ":" Type [ "=" Expr ] | "=" Expr ) ";" .
TraitDecl   = "trait" Ident "{" { TraitFn } "}" .     (* `trait` and `impl` are special only here *)
TraitFn     = "fn" Ident "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] ( ";" | Block ) .
ImplDecl    = "impl" Bound "for" [ Ident "." ] Ident [ TypeParams ] "{" { ImplFn } "}" .
ImplFn      = "fn" Ident "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .

Type        = [ Ident "." ] Ident [ TypeArgs ]        (* i64, a struct or enum name, mod.Name, Vec[T], ... *)
            | "*" Type
            | "*" "dyn" Bound                           (* a trait object; `dyn` is special only here *)
            | "[" Expr "]" Type                        (* array *)
            | "[" "]" Type                             (* slice *)
            | "fn" "(" [ FnTypeParam { "," FnTypeParam } [ "," ] ] ")" [ Type ]
            | "(" Type "," Type { "," Type } [ "," ] ")"          (* tuple *)
            | "|" [ Type { "," Type } [ "," ] ] "|" [ Type ] .   (* closure; `||` without parameters *)
FnTypeParam = [ Ident ":" ] Type .
TypeArgs    = "[" Type { "," Type } [ "," ] "]" .

Block       = "{" { Stmt } "}" .
Stmt        = LocalDecl | LocalFn | If | While | For | Loop | Match | Defer | AsmStmt
            | "break" ";" | "continue" ";" | "return" [ Expr ] ";"
            | Block | SimpleStmt .
LocalDecl   = [ Align ] ( "let" | "var" ) Ident [ ":" Type ] [ "=" Expr ] ";"   (* Expr may be `undefined` *)
            | ( "let" | "var" ) TuplePat [ ":" Type ] "=" Expr ";" .
TuplePat    = "(" ( Ident | TuplePat ) { "," ( Ident | TuplePat ) } [ "," ] ")" .   (* 2 or more *)
LocalFn     = "fn" Ident "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .
AsmStmt     = "asm" Ident [ "(" [ AsmOperand { "," AsmOperand } [ "," ] ] ")" ] "{" { StringLit } "}" .
                                                       (* `asm` followed by a name *)
AsmOperand  = [ Ident "=" ] ( "in" | "out" | "inout" ) "(" Ident ")" Expr
            | Ident "=" "const" Expr
            | "clobber" "(" [ Ident { "," Ident } [ "," ] ] ")"
            | "nomem" .
SimpleStmt  = Expr [ AssignOp Expr ] ";" .       (* a tuple of targets `(a, b) = ...` is an Expr *)
AssignOp    = "=" | "+=" | "-=" | "*=" | "/=" | "%=" | "&=" | "|=" | "^=" | "<<=" | ">>=" .
If          = "if" ( HeaderExpr | Ident ":" Bound { "+" Bound } ) Block [ "else" ( If | Block ) ] .
While       = "while" HeaderExpr Block .
For         = "for" ( Ident | TuplePat ) "in" HeaderExpr [ ( ".." | "..=" ) HeaderExpr ] Block .
Loop        = "loop" Block .
Match       = "match" HeaderExpr "{" { Arm } "}" .
Arm         = ( Pattern { "," Pattern } | "else" ) [ "if" HeaderExpr ] "=>" Block [ "," ] .
Pattern     = Expr .                    (* read in pattern mode: see the notes *)
Defer       = ( "defer" | "errdefer" ) ( Block | SimpleStmt ) .
HeaderExpr  = Expr .                    (* but a struct literal must be parenthesized *)

Expr        = OrExpr .
OrExpr      = AndExpr { "||" AndExpr } .
AndExpr     = CmpExpr { "&&" CmpExpr } .
CmpExpr     = BitOr [ ( "==" | "!=" | "<" | "<=" | ">" | ">=" ) BitOr | "is" SubPattern ] .
SubPattern  = BitOr .                   (* read in pattern mode *)
BitOr       = BitXor { "|" BitXor } .
BitXor      = BitAnd { "^" BitAnd } .
BitAnd      = Shift { "&" Shift } .
Shift       = Sum { ( "<<" | ">>" ) Sum } .
Sum         = Product { ( "+" | "-" ) Product } .
Product     = Cast { ( "*" | "/" | "%" ) Cast } .
Cast        = Unary { "as" Type } .
Unary       = ( "-" | "!" | "~" | "&" | "*" ) Unary
            | "&&" Unary                          (* the same as "&" "&" Unary *)
            | "try" Unary [ "else" Unary ]
            | Postfix .
Postfix     = Primary { "(" [ Expr { "," Expr } [ "," ] ] ")"
                      | "[" Expr "]"
                      | "[" [ Expr ] ".." [ Expr ] "]"     (* slice: a[lo..hi], a[lo..], a[..hi], a[..] *)
                      | "[" TypeArg { "," TypeArg } [ "," ] "]"   (* type arguments: f[A, B] *)
                      | "." Ident
                      | "." IntLit }                     (* an element of a tuple: t.0 *)
              [ StructBody ]             (* after `m.Name`, `Name[...]` or `m.Name[...]`: a struct literal *)
TypeArg     = Expr | Type .              (* a Type where only a type fits: []T, [N]T, *[N]T, fn(...) *)
StructBody  = "{" [ Ident ":" Expr { "," Ident ":" Expr } [ "," ] ] "}" .
Primary     = IntLit | FloatLit | CharLit | StringLit
            | "true" | "false" | "null" | "undefined"
            | "sizeof" "(" Type ")"
            | "(" Expr ")"
            | "(" Expr "," Expr { "," Expr } [ "," ] ")"   (* tuple *)
            | "[" [ Expr { "," Expr } [ "," ] ] "]"
            | Closure
            | Ident StructBody                         (* struct literal *)
            | Ident .
Closure     = "|" [ CParam { "," CParam } [ "," ] ] "|" ( Block | Expr [ AssignOp Expr ] )   (* or `||` *)
            | "fn" "(" [ Param { "," Param } [ "," ] ] ")" [ Type ] Block .
CParam      = Ident [ ":" Type ] .
```

Notes on the grammar:

- `for x in e` without `..` loops over a collection; with `..` or `..=` it is a range.
- In a slice, `..=` is rejected with a specific error (a slice excludes its end).
- `undefined` is accepted by the parser anywhere an expression is, but it is an error everywhere except as the whole initializer of a `var` (local or global).
- A struct literal is recognized only when `Ident {` is followed by `}` or by `Ident :`, and never directly in a `HeaderExpr` (where `Ident { Ident :` is an error that suggests parentheses); inside parentheses, brackets or call arguments it is allowed again.
- Blocks, expressions and `else if` chains may not be nested more than 1500 levels deep.
- `a < b < c` matches the grammar of `CmpExpr` only once; a second comparison operator is an error, not a parse of `(a < b) < c`.
- In `try x else v`, `else` always belongs to the nearest `try`; `v` is a `Unary`, so `try f() else a + b` is `(try f() else a) + b`.
- `name[x]` is indexing or type arguments depending on what `name` is (see [Generics](#generics)); the parser reads an item as a `Type` only when it starts like one and cannot be an expression: `[]T`, `[N]T` (a `[...]` followed by a type), `fn(...)`, and those behind `*`. A struct literal after `m.Name`, `Name[...]` or `m.Name[...]` follows the same rules as after a plain name (parentheses in headers).
- Format strings have a small grammar of their own, checked by the compiler: see [Formatted output](#formatted-output).
- `is` in `CmpExpr` is the identifier `is` (it is no keyword), recognized only right after a complete operand.
- A pattern (`Pattern` in an arm, `SubPattern` after `is`, and each argument of a call inside a pattern, which is a `SubPattern` too) is an expression read in *pattern mode*: struct literals are not recognized (as in a header), and `{` after a name, `m.Name` or `Name[...]` starts a field pattern `{ f, g: SubPattern }` when it is followed by a name and then `,`, `:` or `}` (nothing can follow a field pattern's `}` in the same operand: `V { f }.x` is an error). What a pattern means is decided by the checker from the type of the matched value: see [Patterns](#patterns). An arm's patterns are whole expressions (an integer pattern is a constant expression); after `is` and inside a variant's parentheses a pattern stops before a comparison, `&&` or `||`, so that `x is Some(v) && v > 0` reads as expected.
- After `E[A].V`, `m.E.V` or `m.E[A].V`, a `StructBody` is the literal of a variant of an enum with payloads, as after `m.Name` (`Shape.Rect { w: 1.0, h: 2.0 }` is read as such a `m.Name { ... }`).
- The text of an `asm` block is assembly, with the grammar of its architecture's assembler: see [Inline assembly](#inline-assembly-asm). In `alignof(...)` and `offsetof(...)` the first argument is read like a type argument (`alignof([4]u8)`).
- `(e)` is a parenthesized expression; a comma makes it a tuple, which has at least two elements (`(e,)` is an error). In a pattern, `(p, q)` is a tuple pattern.
- A closure's body is a `Block` when it starts with `{`; otherwise it is an expression, which extends as far as an expression can (`|x| x + 1, 2` in an argument list ends at the comma), optionally followed by an assignment operator and a second expression. `|` and `||` start a closure only where an operand starts; elsewhere they are the operators. In a statement, `fn` followed by a name is a local function, `fn (` an expression.
- In the parameter list of a closure (type or literal) a `|` ends the list, so a `fn(...)` parameter type there has no result type of the form `|...|`, and the first parameter of a closure type cannot itself be a closure type (`| |i64| R |` reads `| |` as an empty list): use a type alias.
- Inside `name[...]`, an item that starts with `|`, `||` or `fn`, or a parenthesized list with such an item, is read as a type (`Vec[|i64| i64]`, `Vec[(i64, []u8)]`); `(i64, *u8)` is read as an expression that spells a type.

## 16. Differences from C

For readers who know C, the points most likely to surprise:

| C | Magnesium |
| --- | --- |
| implicit integer promotions and conversions | none; `as` everywhere, literals adapt |
| `x & m == 0` means `x & (m == 0)` | means `(x & m) == 0` |
| signed overflow is undefined | wraps |
| `if (n)` with an integer | condition must be `bool`: `if n != 0` |
| `a = b` is an expression; `i++` | assignment is a statement; `i += 1` |
| `cond ? a : b` | no conditional expression; use `if` |
| `switch` with fall-through | `match`, no fall-through; on integers: constants (and guards) |
| tagged unions written by hand (`struct` + `union` + tag) | [enums with payloads](#enums-with-payloads), the same layout, with exhaustive `match` |
| arrays decay to pointers | arrays are values; `&arr` converts to `*T` and to the slice `[]T` |
| no array bounds checks | arrays and slices are bounds-checked (unless `--unchecked`); raw pointers are not |
| `typedef` | `type Name = T;` |
| `const` pointers | none; `let` only fixes the binding |
| `#include`, headers, declarations before use | `import`, no headers, any order |
| `static` functions, separate namespaces per file | one shared namespace for plainly imported files; `import "x" as m;` and `priv` for [modules](#modules-import-name-as-m) |
| templates (C++), `void *` containers | [generics](#generics) with `[T]`, checked per instance, or with [bounds](#bounds-on-type-parameters) |
| tables of function pointers, C++ virtual functions and operator overloading | [traits](#traits): impls, `*dyn Trait` with a vtable, operators through std's traits |
| `int main(int argc, char **argv)` | `fn main(argc: i64, argv: **u8) i64` |
| struct layout | the same as C |
| `union`, `__attribute__((packed))`, `_Alignas`, `aligned(N)` | `union`, `packed struct`, `align(N)` on types, fields and variables: the same layouts |
| `volatile` qualifier | `volatile_load(p)`, `volatile_store(p, v)` built-ins |
| `asm("..." : "=r"(x) : "r"(y) : "memory")` | `asm x86_64 (out(reg) x, in(reg) y) { "..." }`: named operands, one block per architecture, always volatile and a memory barrier unless `nomem` |
| `NULL` | `null` |
| several results through out-parameters or a struct | [tuples](#tuples): `fn divmod(a: i64, b: i64) (i64, i64)`, `let (q, r) = divmod(7, 2);` |
| a function pointer plus a `void *` context | [closures](#closures) `\|x\| x + k` that copy what they use; `fn(...)` types stay plain function pointers |
| `goto`, labels, `do while` | none |
| `assert` from `<assert.h>`, removed by `NDEBUG` | built-in `assert`, never removed |
| `printf("%d\n", x)` | `printfln("{}", x)`: `{}` placeholders, checked when compiling; or `println` with any number of mixed arguments |
| error codes checked by hand | `try f()` returns a failure (negative, `false`, `null`) to the caller; `errdefer` cleans up |
