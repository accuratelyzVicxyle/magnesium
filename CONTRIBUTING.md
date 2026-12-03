# Contributing to Magnesium

Thank you for your interest. This page explains how to build the compiler, run the tests, and write code that fits the rest of the project. [docs/internals.md](docs/internals.md) explains how the compiler works.

## Building

You need a C11 compiler (`cc`: clang or gcc) and `make`, on x86-64 macOS or x86-64 Linux.

```sh
make            # builds ./magnesium (objects go to build/)
make clean      # removes build/ and ./magnesium
```

The Makefile builds with `-O2 -g -std=c11 -Wall -Wextra` (plus a few warning adjustments for clang and gcc). The build must stay free of warnings with both compilers. Choose another compiler with `make CC=gcc`. To change the optimization and debug flags, set `CFLAGS` in the environment rather than on the `make` command line (a command-line `CFLAGS=` would also replace the required `-std=c11` and feature macros): `make clean && CFLAGS="-O0 -g -fsanitize=address,undefined" make` gives a sanitizer build, which is a good idea when you work on the backend.

`make install PREFIX=/usr/local` installs `bin/magnesium` and `lib/magnesium/std/*.mg`; the installed compiler finds its library there.

## Testing

| Command | Needs | What it checks |
| --- | --- | --- |
| `make test` | nothing | `tests/run.sh`: every program in `tests/cases/` built twice (normally and with `-g`, which disables inlining and tail calls) must print exactly its `.out` file; every program in `tests/errors/` must be rejected with the error in its first line |
| `LINUX=1 make test` | Docker | the same, plus every case cross-compiled for Linux and run in an `alpine:latest` container |
| `ARCH=aarch64 ./tests/run.sh` | Docker with `linux/arm64` | every case built for Linux on AArch64 (normally and with `-g`) and run in one emulated `arm64v8/alpine` container ([docs/aarch64.md](docs/aarch64.md)) |
| `tests/check_encoder.sh` | NASM | the `--strict-asm` listing of every test, example and benchmark, for both targets, reassembles to exactly the bytes the compiler emitted |
| `tests/check_tools.sh` | whatever is installed | nm, otool, objdump, radare2, dwarfdump and lldb find functions, globals, sections, strings and source lines in built executables (`LINUX=1` adds readelf, GNU objdump and gdb in a Docker image; set `TOOLS_IMAGE` to an image that has them) |
| `tests/check_bounds.sh` | nothing (`LINUX=1`: Docker) | bounds checks under the flags `tests/run.sh` does not use: `--unchecked` removes them (and `assert` still runs), `--no-std` reports a failure with a raw system call |
| `sh tests/check_docs.sh` | python3 | every complete program in `docs/` and the README compiles and prints what the documentation says, and links between documents resolve (`LINKS_ONLY=1` for just the links) |
| `sh tests/check_mgdis.sh` | (llvm-objdump for the second opinion) | `apps/mgdis` disassembles every test, example, benchmark and app, for both targets, exactly as the compiler's own listing says |
| `sh tests/check_mgfmt.sh` | python3 | `apps/mgfmt` accepts every `.mg` file in the repository, is stable, keeps every token and comment, and the formatted programs compile to byte-identical executables |
| `sh tests/check_lsp.sh` | python3 | `apps/mglsp`: scripted LSP sessions with exact answers, parser agreement with mgfmt, recovery from half-typed code, UTF-16 positions, memory use, random edits; repeated under `MG_HEAP=strict` |
| `sh tests/check_heap_pages.sh` | Docker for `LINUX=1` / `ARCH=aarch64` | every heap test with simulated 16 KiB and 64 KiB kernel pages (`MG_HEAP_PAGE`): the same output as with 4 KiB pages and no request to the kernel that is not whole pages; `MG_HEAP_PAGE` parsing; the `AT_PAGESZ` reader |
| `tests/check_a64_encoder.sh` | clang with the AArch64 target | the AArch64 encoder over about 350,000 instructions (every function, all registers, every logical-immediate pattern, branch-range edges) reassembles with clang to the same bytes |
| `tests/check_a64_listing.sh` | clang with the AArch64 target | the `--arch aarch64` listing of every test, example and benchmark reassembles to the bytes the compiler emitted |
| `sh tests/check_asm_forms.sh` | NASM, clang with the AArch64 target | every instruction form of the inline assemblers (about 11,800 x86-64 and 3,000 AArch64 instructions): NASM and clang turn both the listing and the text as written into exactly the compiler's bytes |
| `sh tests/check_layout.sh` | clang | unions, packed structs and `align(N)`: `tests/cases/layout.mg` prints exactly what the same types in C (`tests/ref/layout.c`) print |
| `sh tests/check_volatile.sh` | nothing | volatile accesses and asm blocks survive the optimizer (checked in the final IR, on both targets) |
| `tests/check_a64_fuzz.sh [N [SEED]]` | Docker with `linux/arm64`, python3 | random programs from mgfuzz give the same output on x86-64 and on AArch64 (not part of `make check`) |
| `make check` | | `make test`, then all the scripts above except the Docker ones, in the Makefile's order (several minutes) |
| `tests/check_refactor_identity.sh REF` | a reference build `REF` of the compiler | every test, example, benchmark and app, for both systems, with and without `-g` (`FLAGS_EXTRA=1`: also `--no-inline`, `--unchecked`, `--strip`, `--no-std` and `asm` listings), compiles to exactly the same bytes as with `REF`; for changes to the back end that must not change the code |
| `make fuzz` | python3, clang | a short run of the differential fuzzer `tools/fuzz/mgfuzz.py` (200 random programs, compared with the same programs in C); see [tools/fuzz/README.md](tools/fuzz/README.md) for longer runs |
| `make bench` | clang, python3 | performance against C at `-O0`, `-O1` and `-O2` on the 20 programs in `bench/` (`bench/run.py`); not a pass/fail test |

Before sending a change, run `make check` (or at least `make test`). If you restructured the back end without meaning to change the code it generates, build the compiler from before your change and run `tests/check_refactor_identity.sh` against it. If you changed code generation, also run `LINUX=1 make test` if you have Docker (the two targets share almost everything, but not quite), and a fuzzing run (`make fuzz`, or longer). If you changed the instruction encoder, `tests/check_encoder.sh` and `tests/check_mgdis.sh` are the ones that matter; for the inline assemblers (`src/asm.c`, `src/x64asm.c`, `src/a64asm.c`), `tests/check_asm_forms.sh`. For the AArch64 back end, run `ARCH=aarch64 ./tests/run.sh` and `tests/check_a64_fuzz.sh` (Docker with linux/arm64), and after changing its encoder `tests/check_a64_encoder.sh` and `tests/check_a64_listing.sh`.

### Adding a test

- **A program that must work**: add `tests/cases/<name>.mg` and `tests/cases/<name>.out`. The `.out` file is the program's standard output and standard error together, followed by one line `exit code: N`. Run `UPDATE=1 ./tests/run.sh` to record outputs, then **read the diff**: the recorded output is only correct if you checked it. Tests must be deterministic (no addresses, times or process IDs in the output) and must pass on both macOS and Linux.
- **A program that must be rejected**: add `tests/errors/<name>.mg` whose first line is `// error: <part of the expected message>`.
- **A code-generation corner case**: prefer checking results against an equivalent C program, as was done for `backend.mg`, `calls.mg`, `constdiv.mg` and the `opt_*.mg` cases, whose C versions are kept in `tests/ref/` (`tests/run.sh` ignores that folder).
- **A run-time failure** (a bounds check or `assert` that must fire): a program can only fail once, so each failure is its own case, like `tests/cases/bounds_fail_*.mg`; the `.out` file holds the panic message and `exit code: 1`.

### Documentation examples

Code blocks in `docs/` and in the README are tested by `tests/check_docs.sh`. A code block tagged `rust` that contains `fn main` is compiled and run from the repository root; if the next code block (skipping blocks tagged `sh`) is tagged `text`, it is the exact expected output. Blocks without `main` are fragments and are not compiled. An HTML comment on the line before a block adjusts this: `<!-- check: skip -->`, `<!-- check: args="a b" stdin="x\n" exit=1 -->`, `<!-- check: error="message" -->` for a program that must fail to compile, `<!-- check: name=util.mg -->` to save a block so later examples can import it. The full list is at the top of `tests/check_docs.py`.

## Code conventions

These are the conventions the existing code follows; please keep to them.

### C (the compiler, `src/`)

- C11 plus a little POSIX; no other dependencies. The compiler must build with clang and gcc on macOS and Linux.
- Four-space indentation, no tabs, braces on the same line, `} else {`. Lines up to about 120 characters. Short `if` bodies may share the line (`if (!p) return NULL;`).
- `snake_case` for functions and variables, `CamelCase` for types (`Token`, `Expr`, `Func`), `UPPER_CASE` for enum constants with a prefix naming the enum (`T_` tokens, `E_` expressions, `S_` statements, `D_` declarations, `TY_` types, `OP_` IR opcodes, `CC_` condition codes, `VK_` value kinds). Globals shared between files start with `g_` (`g_mod`, `g_code`); encoder functions with `x_`.
- Everything that is not used by another file is `static`. Shared declarations go in `magnesium.h`; inside the back end, `target.h` is the interface between the machine-independent core and a target, `backend.h` what the core files share, and `x64.h` the x86-64 encoder.

### Where things live in the back end

| You want to change | Look in |
| --- | --- |
| an optimization, inlining, the IR helpers (`is_pure()`, `ins_uses()`, ...) | `src/opt.c` (machine-independent; asks the target only which IR forms it accepts, `T->forms`) |
| the loop vectorizer (which loops, the run-time checks, the vector IR it emits) | `src/vectorize.c`; what each target can do is its `vec_ok()` (`src/x86_64.c`, `src/aarch64.c`) |
| liveness or the register allocator | `src/regalloc.c` (registers and constraints come from the target) |
| the per-function pipeline, frames and shrink-wrapping, tail calls, the order of blocks, reachability | `src/back.c` |
| x86-64 registers, calling convention, instruction selection, prologue/epilogue, unwind notes, the entry stub | `src/x86_64.c` |
| x86-64 instruction encodings and the listing | `src/x64.c` |
| the code buffer, listing text, line rows, unwind notes shared by all encoders | `src/code.c` |
| the interface a target implements (`struct Target`) | `src/target.h`, explained in [docs/internals.md](docs/internals.md#targets-targeth) |
| AArch64 registers, convention, instruction selection, frames; its encodings; Apple-silicon Mach-O files | `src/aarch64.c`; `src/a64.c`; `src/macho_dyld.c` ([docs/aarch64.md](docs/aarch64.md)) |
| Mach-O / ELF layout, DWARF | `src/exe.c`, `src/dwarf.c` (machine data from the target) |

A back-end change that should not change any generated code (a refactor, a new target) must keep `tests/check_refactor_identity.sh` green against a build from before the change.
- Memory comes from `xalloc()`, which zeroes and never fails, and is never freed: the compiler is a short-lived process. Growable arrays use the `PUSH(array, count, item)` macro. Strings are built with `sfmt()` or a `StrBuf`.
- Errors in the user's program go through `error_at(loc, ...)`, which prints `file:line:col: error: message` and the source line with a caret, then continues at the innermost recovery point (the next statement, declaration or function; see "Several errors per run" in docs/internals.md). Code after `error_at` does not run, as before. An error that only follows from an earlier one should call `error_silent()` instead, and `error_help("did you mean ...")` adds a hint line. Make messages say what is wrong in the user's terms and, when there is an obvious fix, what to do (`use \`as\` to convert`). Internal errors use `fatal("internal error: ...")`.
- Comments explain why, or what a block is for, in full sentences; the header comment of each file says what the file does. Name the paper or document a non-obvious algorithm comes from (as `const_divide()` does).
- Every instruction the encoder can emit must also produce its listing line, so `magnesium asm`, `tests/check_encoder.sh` and `tests/check_mgdis.sh` keep working.
- The back end has debugging aids read from the environment (not command-line options): `MAGNESIUM_DUMP_IR=<function>` (or `*`) prints a function's IR after each stage, `MAGNESIUM_NO=licm,ifconv,...` switches individual optimizations off, and `MAGNESIUM_INLINE_LOG=1` lists inlining decisions. The names are listed in [docs/internals.md](docs/internals.md#debugging-the-back-end).

### Magnesium (the library, `lib/std/`, examples and tests)

- Four-space indentation, `{` on the same line, one statement per line except for very short `if` bodies.
- Every module starts with a comment saying what it is (`// std/fs - reading and writing whole files.`), and every public function with a comment saying what it does, what it returns on failure, and who frees what.
- **Library modules are imported plainly, into one global namespace.** Prefix every public function, global, constant and type in a module with the module's name (`sort_i64`, `Rng.new`, `read_file`), and check that the name is free before using it (helpers no program needs can be `priv` instead; a generic struct may reuse the name of a non-generic one, as `Vec[T]` does):

  ```sh
  grep -rn "^fn \|^const \|^var \|^struct \|^enum " lib/std
  ```

  The names defined by `std/core` are taken in every program; see [docs/std/core.md](docs/std/core.md#reserved-names). Names starting with `rt_` are reserved for the functions and variables that compiler-generated code calls.
- Prefer slices (`[]T`, `[]u8` for text) to a pointer and a separate length in new interfaces: indexing them is bounds-checked. Run `sh tests/check_mgfmt.sh` (or `mgfmt --check`) to keep the formatting consistent.
- Errors are reported by return values (null, `false`, a negative number), documented per function; `panic` only for programming errors and out-of-memory.
- Code that differs between the systems tests `OS_MACOS`/`OS_LINUX` (constant, so it costs nothing).
- A new module gets a page in `docs/std/` and a line in the table in `docs/README.md`.

### Commits and changes

- Keep a change to one topic, with a commit message saying what changed and why.
- Update the documentation in the same change as the behaviour: `docs/language.md` for the language, `docs/internals.md` for the compiler's structure, `docs/std/` for the library, and an entry under "Unreleased" in `CHANGELOG.md`.
- Do not commit build products (`build/`, `./magnesium`, `bench/bin/`, executables built from examples); `.gitignore` covers the usual ones.

## Reporting bugs

A good report has the smallest program that shows the problem, the command you ran, what happened, and what you expected. For wrong code, `magnesium asm` output of the small program helps a lot. For crashes of the compiler itself, the output of a sanitizer build (see [Building](#building)) is even better.

## License

Magnesium is released under the [MIT License](LICENSE). By contributing, you agree that your contributions are licensed under the same terms.

## Releases

`scripts/package.sh PLATFORM` builds the compiler, runs the tests and writes `dist/magnesium-PLATFORM.tar.gz` with the compiler, the standard library, the examples and the docs. Pushing a tag such as `v0.4.0` runs `.github/workflows/release.yml`, which builds `linux-x86_64` (a static binary, built on Alpine) and `macos-universal` (Intel and Apple Silicon) and publishes them as a GitHub release.
