# mgfmt

`mgfmt` formats Magnesium source code. It is written in Magnesium (`apps/mgfmt/`), and the lexer
and parser it is built on are the first pieces of a Magnesium toolchain that does not need C.

```sh
./magnesium build apps/mgfmt/mgfmt.mg -o mgfmt

./mgfmt file.mg              # print the formatted source
./mgfmt -w a.mg b.mg         # rewrite files in place (files already in style are not touched)
./mgfmt --check lib/std/*.mg # list files that are not in style; exit status 1 if there are any
./mgfmt < in.mg > out.mg     # no file (or `-`): standard input to standard output
```

Exit status: 0 = fine, 1 = `--check` found unformatted files, 2 = error (syntax error, unreadable
file). A syntax error is reported exactly as the compiler reports it:

```
prog.mg:3:14: error: expected `;`, found `}`
    3 |     let x = 1 }
      |               ^
```

There are no options to configure: one style, the same everywhere.

## What mgfmt promises

- **The program does not change.** mgfmt changes white space, the commas the grammar makes optional,
  and nothing else. Every token keeps its spelling (`0xff_ff`, `1.0e3`, `'\x41'`), parentheses stay
  where they are, declarations stay in order. Before any output leaves, mgfmt reads its own result
  back and checks that it has the same tokens as the input; if it does not, it reports an internal
  error and writes nothing.
- **No comment is lost or edited** (only blanks at the end of a `//` comment are dropped). This is
  checked in the same way.
- **Formatting is stable.** Formatting formatted code changes nothing.

`tests/check_mgfmt.sh` verifies all three on every `.mg` file in the repository; see
[How it is tested](#how-it-is-tested).

## The style

The style is the one `lib/std` and `examples` were already written in. mgfmt normalizes spacing and
indentation completely. Where a line breaks is, within limits, the author's decision: mgfmt keeps the
shape a construct was written in, and steps in only when a line is longer than 120 columns.

### Lines and spacing

- Four spaces per level, no tabs, no blanks at line ends, `\n` line endings, one `\n` at the end.
- At most 120 columns per line (comments and string literals that are longer stay as they are).
- One statement per line, one declaration per line.
- Empty lines are the author's, with two limits: never more than one in a row, and none right after
  `{` or right before `}`. mgfmt never adds an empty line.
- One space around binary operators, `=`, `+=` and friends, `as` and `=>`; after `,` and after the
  `:` of `name: Type` and `field: value`. None inside `( )` and `[ ]`, none before `,` `;` `:`,
  none around `.` and `..`.
- Unary operators touch their operand: `-x`, `!ok`, `~mask`, `&v`, `*p`. (Two exceptions keep the
  code readable and the tokens intact: `- -x` and `& &x`.)
- Braces have a space inside: `Point { x: 1, y: 2 }`, `{ return 0; }`, and empty ones are `{ }`.

```rust
fn Vec2.scale(self: *Vec2, k: f64) Vec2 { return Vec2 { x: self.x * k, y: self.y * k }; }

var table: [4]fn(i64, i64) i64 = [add, sub, mul, div];
let low = (x >> 8 & 0xff) as u8;
for i in 0..n { total += xs[i]; }
```

### Blocks

`{` ends the line that opens the block, and `}` has a line of its own. A block that was written on
one line stays on one line, as long as it fits together with the statement it belongs to:

```rust
fn twice(x: i64) i64 { return x * 2; }
while s[n] != 0 { n += 1; }
if depth == 0 { free(jump); return null; }
```

If the line would be too long, or the block was written over several lines, it is opened up, one
statement per line.

An `if`/`else` chain has three shapes. mgfmt keeps the one it finds, and falls back to the next one
when lines get too long:

```rust
if x < 0 { return -1; } else { return 1; }      // written on one line, and fits

if c == '+' { kind = Kind.Plus; }               // every block written on one line:
else if c == '-' { kind = Kind.Minus; }         // one arm per line
else { kind = Kind.Other; }

if got < 0 {                                    // anything else
    free(buf);
    return null;
} else {
    n += got;
}
```

`match` always has one arm per line. An arm's block follows the rule for blocks; the comma some
people write after an arm is dropped. Patterns are written like the expressions they look like
(`Shape.Circle(r)`, `Some(Shape.Rect { w, h: _ })`), with a space around `is` and around the
`if` of a guard: `Some(x) if x > 0 => { ... }`.

The text of an `asm` block is treated like a block whose statements are its strings: written on
one line, it stays on one line if it fits; otherwise every string gets a line of its own. The
operand list in parentheses is a list like any other (see below). `align(N)` and `packed` stay in
front of what they apply to, on the same line:

```rust
asm x86_64 (out(rax) lo, out(rdx) hi) { "rdtsc" }
asm aarch64 (inout(reg) r, in(reg) b) {
    "add {r}, {r}, {b}"
    "lsl {r}, {r}, #1"
}
align(16) packed struct Header { tag: u8, align(4) len: u32 }
```

Tuples are lists in parentheses (`(a, b)`, `(i64, *u8)`, `let (q, r) = ...`). A closure keeps its
parameter list on one line (`|a, b|` is never broken into a block list, so it never gets a trailing
comma) and its body where it was written: an expression on the same line stays there, one started on
the next line is indented, and a block body is laid out like any block, its lines starting where the
statement's lines start (so `v.sort(|a, b| {` ends with `});` under the `v`). `fn(...) R { ... }`
literals and local `fn` declarations are laid out like top-level functions.

A trait or an impl is laid out like a block of functions: on one line if it was written on one
line and fits (`trait Eq { fn eq(self: *Self, other: *Self) bool; }`), otherwise one function per
line, indented, with the author's blank lines between them; an empty one is `impl Eq for Point { }`.
Bounds are written `T: Eq + Hash`, the type test `if T: Display { ... }`, a trait object `*dyn Shape`.

### Lists

Arguments, parameters, array and struct literals, struct fields, enum members and the payloads of
enum variants (`Circle(f64)`, `Rect { w: f64, h: f64 }`), field patterns, tuples and tuple types are all lists, and
a list has two shapes. Which one is used is decided by where the first item was written:

```rust
// hanging: the first item follows the bracket; more lines line up with it; no trailing comma
println(config.name, " ", config.size.area(), " ", config.weights[0], " ", config.weights[1], " ",
        config.weights[2], " ", config.on);

// block: the first item starts a new line; items are indented, the closing bracket stands alone,
// and the last item always has a trailing comma
var primes: [8]i64 = [
    2, 3, 5, 7,
    11, 13, 17, 19,
];
```

In both shapes the rows are the author's: a line break between two items is kept, so tables stay
tables. Only if a row does not fit in 120 columns is the whole list filled again, as many items per
line as fit. A `;` between struct fields is written as `,`.

### Long expressions

A chain of binary operators that does not fit breaks after an operator, and the next line starts
under the first operand of the expression. As with lists, line breaks the author put into a chain are
kept (an operator written at the start of a line moves to the end of the previous one), and the chain
is refilled only if a line is too long.

```rust
if ix > 0x7ff00000 || (ix == 0x7ff00000 && lx != 0) || iy > 0x7ff00000 ||
   (iy == 0x7ff00000 && ly != 0) {
    return x + y;
}
```

### Comments

- A comment on a line of its own is indented like the code after it.
- A comment after code stays on that line. If it was written with one space in front, it keeps one
  space. If it was written further out, the author chose a column and mgfmt leaves it there, so
  aligned comments stay aligned; comments that shared a column move together if code grows into it.
- A block comment that spans lines is copied as it is.
- A comment in a place where the line cannot end (say, between a condition and its `{`) is moved to
  the end of that line rather than allowed to swallow code.

```rust
struct DateTime {
    month: i64,    // 1..12
    day: i64,      // 1..31
    weekday: i64,  // 0 = Sunday .. 6 = Saturday
}
```

## How it works

| File | Lines | Job |
| --- | ---: | --- |
| `support.mg` | 204 | Arena allocator, byte buffer, compiler-style diagnostics |
| `lexer.mg` | 503 | Source text to tokens; comments are tokens too, and each token knows the line breaks before it |
| `ast.mg` | 150 | The syntax tree: one node type, documented per node kind |
| `parser.mg` | 860 | Recursive descent, function for function the same as `src/parse.c` |
| `doc.mg` | 676 | Layout documents and the printer that fits them into the line width |
| `format.mg` | 1011 | Tree and tokens to a layout document; the self-check |
| `mgfmt.mg` | 169 | Command line |

The lexer and parser accept exactly the language of the C compiler and report the same errors at the
same positions with the same words. They differ from `src/lex.c` and `src/parse.c` in what they keep:
comments, blank lines, parentheses, and for every tree node the range of tokens it covers. A
compiler, a linter or a documentation tool written in Magnesium can import them as they are:

```rust
import "lexer";    // Lexer, Token, TK.*: lex_source(file, text)
import "parser";   // Ast, AK.*: parse_file(lexer) returns the File node, or null after printing the error
```

That includes the newer parts of the language (slice types `[]T`, slicing `a[lo..hi]`, `for x in
collection`, inclusive ranges `a..=b`, `type Name = T;`) and the compiler's limit on nesting: code
nested more than 1500 levels deep, or an expression more than 1500 operations tall, is refused with
the compiler's message. A tool that walks the tree recursively can therefore rely on its depth.

The formatter walks the tree and the token array side by side. The tree gives the structure; the
tokens are taken from the array strictly in order, and each request names the token it expects, so a
token cannot be dropped, repeated or moved without the formatter stopping with an internal error.
Comments sit in the same array and are picked up on the way.

The result is not text but a layout document: text, places where a line may break, groups that are
either all on one line or all broken, indentation. The printer (the algorithm of Wadler's "A prettier
printer", in the worklist form Prettier made popular) turns that into lines of at most 120 columns.

## How it is tested

```sh
tests/check_mgfmt.sh           # a few minutes
LINUX=1 tests/check_mgfmt.sh   # also runs the Linux build of mgfmt in Docker
```

The script copies every `.mg` file under `lib/std`, `examples`, `bench`, `tests/cases` and `apps`
(mgfmt's own source included) to a scratch directory and formats it there. For every file:

- mgfmt accepts it;
- formatting the result again changes nothing, and one pass was enough;
- an independent tokenizer (a few lines of Python inside the script) finds the same tokens before
  and after, and the same comments;
- three scrambled copies (one token per line; everything on one line; random line breaks, blanks and
  extra comments between the tokens) are accepted, come back as the same tokens and comments, and
  are stable.

For every program among them, built for macOS and for Linux:

- the formatted program compiles to a **byte-identical executable**. The library modules are covered
  through the programs that import them: the compiler is pointed at the formatted copy of `lib/std`.
  (One thing in an executable does follow the layout: the source line that a failed bounds check or
  `assert` reports. Both builds are made with `MAGNESIUM_FIXED_LINES=1`, which makes the compiler
  put line 0 there. Without it the executables differ in exactly those line numbers.)
- the output of `mgfmt --parens`, which wraps every unary, binary and cast expression in parentheses
  the way mgfmt's parser grouped it, also compiles to the same executable. So the two parsers agree
  on precedence and associativity.

For errors:

- each file in `tests/errors` that the compiler rejects for its syntax is rejected by mgfmt with the
  same diagnostic; the others, which fail in later stages, are accepted;
- 146 malformed snippets, at least one for every error the C lexer and parser can report, produce
  byte-identical diagnostics from the compiler and from mgfmt;
- for 29 ways of nesting code (blocks, `else if` chains, parentheses, operator chains, calls, types,
  ...) the script searches for the depth at which the compiler starts to refuse. mgfmt must format
  everything below that depth, stably, and refuse from there on with the same diagnostic.

## Limits

- mgfmt does not follow `import`: a file is formatted on its own, and a missing module is not its
  business.
- Like the compiler, mgfmt refuses code nested more than 1500 levels deep.
- Line breaking is deliberately simple. A line with nothing to break at (a long string, a long
  comment) stays long, and deeply nested expressions that are far too long for a line may still not
  look the way a person would lay them out.
- A comment in a very unusual place (between an operand and its operator, on a line of its own) may
  need a second formatting pass to settle. mgfmt runs that pass itself and prints only a result that
  is stable.
- `-w` writes the file in place, not through a temporary file.
- Float literals are kept as text; the lexer checks them but does not compute their value. A compiler
  built on it has to add that.
