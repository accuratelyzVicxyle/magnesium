# mgfuzz: differential fuzzing for the Magnesium compiler

`mgfuzz.py` generates random, terminating, deterministic programs, writes each one twice, as
Magnesium and as equivalent C, and checks that every Magnesium build prints exactly what the C
program prints. It needs python3 (standard library only) and clang; Docker with `alpine:latest`
adds the Linux target.

```sh
python3 tools/fuzz/mgfuzz.py --count 200 --seed 1                  # quick check, suitable for CI (about 3 minutes)
python3 tools/fuzz/mgfuzz.py --time 3600 --seed nightly --size mix --jobs 3 --linux
python3 tools/fuzz/mgfuzz.py --print 17 --seed 1                   # show program 17 of seed 1, both languages
python3 tools/fuzz/mgfuzz.py --torture /tmp/torture --linux        # the hand-written torture programs
python3 tools/fuzz/mgfuzz.py --invalid 2000 --invalid-adversarial  # broken and adversarial input
python3 tools/fuzz/mgfuzz.py --asm-stats 200 --size mix            # which risky instructions get generated
```

The exit status is 0 when nothing failed, so the quick mode can gate a CI job. With the compiler as of
2026-11-28 the quick mode fails (16 of 200 programs hit the known constant-evaluation bugs); until those
are fixed add `--avoid const-int-to-f32,intlit-float,global-const-expr`.

## How it works

1. **One program, two languages.** The generator builds a small typed tree (structs, globals,
   functions, statements, expressions) from a seeded RNG and prints it as Magnesium and as C.
   Program *i* of seed *s* is always the same program (`--print i` shows it).
2. **No undefined behaviour on either side.** C arithmetic is done in `uint64_t` and cast back,
   compiled with `-fwrapv -ffp-contract=off`. Divisions use constant divisors that are never 0
   (nor -1 where `MIN / -1` would trap), divisors that cannot be 0 or -1 by construction
   (`(b | 1)`, `((b & -4) | 2)`), or small guard functions. Shift counts are masked, array indices
   are constants or reduced with `% N` / `& (N-1)`, float-to-int conversions go through range-checked
   helpers, every variable is initialized, pointers only point to variables that outlive them, loops
   carry their own counters, recursion depth is bounded, and a static cost estimate keeps every
   program's running time small. Floats are printed as bit patterns (NaNs canonicalized), so both
   sides print identically.
3. **Oracle.** The C version is built with `clang -O0` and `clang -O2`. If those two disagree (or
   crash, or time out) the program is not a valid test: it is discarded and counted as *invalid*
   (a generator bug, not a compiler bug). The Magnesium version is built three ways (default, `-g`
   which disables inlining, and `--no-inline`) for macOS and, with `--linux`, for Linux; the Linux
   binaries run in batches inside one `docker run --rm alpine:latest` per batch.
4. **Checks.** Every program updates a running checksum and prints `id value` lines at many points,
   so the first differing line localizes a divergence. A failure is any of: different output or exit
   code (`wrong-output`), the program crashing (`runtime-crash`) or hanging (`hang`), the compiler
   crashing, hanging or reporting an internal error, or rejecting a valid program
   (`compiler-rejects-valid`).
5. **Known bugs.** Failures that disappear when a known trigger is rewritten away (see
   `KNOWN_BUGS` in the script) are labelled `known:<name>` so new bugs stand out. `--avoid` makes the
   generator steer around them entirely (`const-int-to-f32`, `intlit-float`, `global-const-expr`).
6. **Minimization.** Each failing program is saved to `--outdir` (Magnesium, C, expected and actual
   output, `failure.json`), and up to `--max-minimize` per failure signature are reduced
   automatically: functions, globals, structs and statements are deleted, compound statements are
   replaced by their bodies, and expressions by their operands or by 0/1, as long as the C program
   stays valid and the same build still fails the same way. The result is `min.mg` / `min.c` with
   `min-expected.txt` / `min-actual.txt`.

## What the generator covers

All integer widths and signedness with wrapping arithmetic and every operator; constants from the
interesting classes (0, ±1, powers of two and their neighbours, type min/max, large 64-bit values)
especially as divisors, shift counts and comparison operands; f32/f64 arithmetic, comparisons with
NaN and infinities, `sqrt`, conversions between all scalar types (including u64 <-> float); locals,
globals with constant and constant-expression initializers, fixed arrays, nested structs (including
plain byte blobs of every copy-size class), struct literals, by-value struct parameters and return
values, pointers to locals, globals, array elements and struct fields, byte views through `*u8`,
functions with up to 14 mixed parameters (stack arguments), calls with permuted parameters, calls
through function pointers, bounded self- and mutual recursion, `for`/`while`/`loop` with `break`/`continue`,
nested loops, if/else chains, `match` (including char and enum patterns), `defer` (with early
returns, `break` and `continue`), `&&`/`||`, compound assignment, repeated subexpressions, and
blocks with 8-26 values live across a call.

`--size` picks the shape: `small`, `medium`, `large`, `deep` (deep expression trees) and `huge`
(large functions), or `mix` for all of them in rotation.

`--asm-stats N` compiles N programs with `magnesium asm` and counts, beyond the runtime library, how
many contain magic-number divisions, hardware divisions, shifts by `cl`, `rep movsb`/`rep stosb`,
16-byte block copies, spill reloads, callee-saved registers, stack argument stores, indirect calls,
float conversions, NaN-aware branches and folded loads.

## Torture programs

`--torture DIR` writes and checks hand-written programs for areas random generation reaches poorly:
`intops` (every integer type through every operator with boundary values, including division by
every interesting constant, at run time and folded), `floats`, `calls` (24 live values across calls,
up to 20 mixed parameters), `recursion` (50000 deep), `match_defer`, `copies` / `copies_all` (struct
copies of every size from 1 to 300 bytes) and `const_float`. Passing ones are kept as regression
tests `tests/cases/fuzz_*.mg`.

## Invalid input

`--invalid N` feeds the compiler truncated, token-mutated, token-soup and random-byte inputs built
from the test suite, examples, library and generated programs; `--invalid-adversarial` adds fixed
stress inputs (nesting 1000-100000 deep, 100000-term expressions, 100000 parameters/fields/match arms,
megabyte identifiers and strings, huge literals and array sizes, recursive types and constants, ...).
Each input must be accepted or rejected with an error message; a signal, a hang, or a sanitizer
report is a finding. Point `--mg` at a compiler built with `-fsanitize=address,undefined` to catch
memory errors that do not crash.

## Options worth knowing

| Option | Meaning |
| --- | --- |
| `--seed S` | campaign seed (any string); program *i* is generated from `S:i:size` |
| `--count N` / `--time SEC` | budget; `--start I` begins at program I |
| `--jobs N` | parallel workers (default 2) |
| `--linux` | also build for Linux and run in Docker, `--linux-batch` binaries per container |
| `--mg PATH`, `--cc PATH` | compiler under test, reference C compiler |
| `--workdir`, `--outdir` | scratch space; where failures are saved |
| `--no-minimize`, `--min-time`, `--max-minimize`, `--minimize-known` | minimization control |
| `--avoid LIST` | steer around known bugs |
| `--retriage OUTDIR` | re-check saved failures against the current known-bug list |
| `--fresh-exec` | run every binary from its own file (see below) |
| `--keep`, `--stats-json FILE`, `-q` | keep passing cases, write the summary as JSON, quiet |

On some macOS machines the first launch of every new executable is held for several seconds by the
malware scanner, while a file that has run before starts at once even after its contents are replaced
in place. By default each worker therefore copies every binary into one reusable file before running
it; `--fresh-exec` turns that off.

## What it does not cover

- Programs read no input and take no arguments; `read_byte`/`read_line`, the file and memory
  library functions, `syscall`, `alloc`/`free` and `mem_copy`/`mem_fill` are not generated.
- No pointer arithmetic beyond `&a[i]`, no pointer comparisons, no pointer casts other than `*u8`
  byte views, no `*void`, no pointers stored in globals or struct fields, no function pointers as
  parameters or locals (only global ones).
- Recursion depth is at most 8 in generated programs (the `recursion` torture program goes to 50000).
- Arrays are never passed by value or returned (structs are); no arrays of arrays.
- Out-of-range float-to-int conversions, division by zero and `MIN / -1` traps, oversized shift
  counts and out-of-bounds indexing are excluded on purpose: they are undefined in C.
- Calls with side effects only appear as whole statements, so the order of evaluation inside
  expressions is never tested.
- Compile errors are only checked for the inputs `--invalid` produces; the error messages
  themselves are not compared.

## vecfuzz: the vectorizer against itself

`tools/fuzz/vecfuzz.py` tests one pass, the loop vectorizer (`src/vectorize.c`), by building
each generated program twice, normally and with `--no-vectorize`, and requiring the same output
and exit status. The programs are made of the loops the pass is meant to handle and their near
misses: element-wise maps over every integer and float type (random expression trees with
`+ - * & | ^ ~`, shifts and negation), fills, copies, min/max written with `if`, clamps with
parameter bounds (also `i64` bounds against narrow elements, which only fit sometimes),
reductions (`+= -= ^= |= &=`, min/max, float sums), for-each, `while` and `a..=b` loops; through
raw pointers into two shared buffers at random offsets (half of the calls make two arguments
overlap at a distance from -17 to 16 elements) and through slices of random lengths, where the
last call sometimes runs past the end and must panic at the same index. Lengths include 0, 1
and the values around the lane counts. Floats are kept finite and NaN-free, so results can be
compared bit for bit.

```sh
python3 tools/fuzz/vecfuzz.py --count 300 --seed 1             # macOS (or Linux) natively
python3 tools/fuzz/vecfuzz.py --count 50 --docker --arch aarch64 # Linux/AArch64 under qemu
```

It prints how many loops were vectorized (from `MAGNESIUM_VEC_LOG`), so a change that makes the
pass refuse everything does not pass silently. `--keep DIR` saves failing programs.

## asmfuzz: inline assembly under register pressure

`tools/fuzz/asmfuzz.py` tests the register constraints of `asm` blocks (`gen_asm()` in `src/gen.c`,
`asm_prepare()` in `src/back.c`, the `OP_ASM` case of `allocate()` in `src/regalloc.c` and `gen_asm()` in
both targets). Each program has functions that keep up to 18 values alive across a block with up to
seven operands, a random mix of `in`, `out` and `inout`, in registers the compiler chooses or in
fixed registers (scratch registers included), and up to six clobbers that the block really
overwrites. The block computes its outputs with moves and additions, so the generator knows the
result; every program is built normally, with `-g` and with `--no-inline`, and must print exactly
what Python computed. Dropping any one of the allocator's asm constraints makes it fail at once.

```sh
python3 tools/fuzz/asmfuzz.py --count 300 --seed 1              # x86-64, natively
python3 tools/fuzz/asmfuzz.py --count 100 --seed 1 --aarch64    # AArch64 blocks, run under Docker
```
