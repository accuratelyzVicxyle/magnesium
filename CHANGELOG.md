# Changelog

All notable changes to Magnesium are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/) (before 1.0, minor versions may change the language).

## 0.4.0

Enums with payloads and pattern matching, tuples and closures, traits with operator overloading and trait objects, and inline assembly with unions, packed structs and volatile accesses. Every program that uses none of them compiles to the same bytes as with 0.3.0, except for small changes in callers of the six std functions that now take closures.

### Language

- Enums with payloads (sum types, tagged unions): `enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }`, generic ones too (`enum Option[T] { None, Some(T) }`). Values are built through the type: `Shape.Circle(2.0)`, `Shape.Rect { w: 1.0, h: 2.0 }`, `Shape.Empty`; a generic enum takes its type arguments from the expected type or infers them from the payload (`Option.Some(3)`). They have methods and static functions like structs, work with modules and aliases, and are laid out exactly like C's `struct { uint8_t tag; union { ... } }` (the tag is the variant's index), passed and returned like structs. Enums without payloads are unchanged. ([Enums with payloads](docs/language.md#enums-with-payloads))
- `match` on them with patterns: variants with bindings (`Shape.Circle(r)`, `Rect { w, h: height }`, the variant alone `Some(x)`), nested patterns to any depth (`Some(Shape.Circle(r))`), constants inside payloads (`Token.Op('+')`), `_`, several patterns per arm, and guards (`Some(x) if x > 0 =>`). Such a match must be exhaustive: the error lists what is missing, down into the payloads, and unreachable patterns are errors. Matching through a pointer binds pointers into the payload, to change it in place. ([match](docs/language.md#match), [Patterns](docs/language.md#patterns))
- `x is Pattern` tests a value (`if shape is Shape.Circle(r) && r > 1.0 { ... }`, `while it.next() is Some(x) { ... }`); in an `if` or `while` condition its names are bound for the body. `is` is contextual: it stays usable as a name. ([is](docs/language.md#is-testing-a-pattern))
- `try` on Option-like and Result-like enums returns `None` or the same `Err` at once; in a function returning one of them, `try` on a negative code, `false` or `null` returns `None`, and a negative code `Err(code)`. ([try](docs/language.md#try-passing-failures-on))
- Integer and `bool` matches accept guards and `_` (a synonym of `else`).
- Inline assembly: `asm x86_64 (...) { "..." }` and `asm aarch64 (...) { "..." }` statements, assembled by the compiler's own encoders (NASM syntax on x86-64, GNU syntax on AArch64; every accepted form is cross-checked with NASM and clang). Operands `in`/`out`/`inout` with `reg`, `freg` or a register name, named (`name =`) or by position, `const` operands, `clobber(registers, memory, flags)` and `nomem`; labels and jumps inside a block. A block for the other architecture is checked but compiles to nothing, so both can sit side by side. Blocks are volatile and memory barriers unless `nomem`; errors point at the column inside the text; inline instructions appear in `magnesium asm` and in `-g` line tables. ([Inline assembly](docs/language.md#inline-assembly-asm))
- `union` (untagged, laid out like C), `packed struct` / `packed union` (no padding; unaligned fields work on both targets) and `align(N)` on structs, unions, fields, globals (up to 4096) and locals (up to 16); `alignof(T)` and `offsetof(T, field)` are compile-time constants. Layouts are checked against clang. ([Unions](docs/language.md#unions), [Packed structs and explicit alignment](docs/language.md#packed-structs-and-explicit-alignment))
- `volatile_load(p)` and `volatile_store(p, v)`: exactly one access each, never removed, merged, forwarded, hoisted or vectorized. ([Volatile accesses](docs/language.md#volatile-accesses))
- `asm`, `union`, `packed`, `align` and `is` are contextual: no new reserved words, and every existing program keeps its meaning.
- Tuples: `(A, B, ...)` types of two or more elements, literals `(a, b)`, elements `t.0`, `t.1.0` (places), and several results from one function (`fn divmod(a: i64, b: i64) (i64, i64)`). Tuple types are structural, laid out exactly like the C struct of their elements and passed like structs; they work in structs, arrays, enum payloads, globals and constants and as type arguments (`Vec[(i64, *u8)]`, `Option[(A, B)]`). `==` and `!=` compare element by element; tuples cannot be ordered or printed. See [Tuples](docs/language.md#tuples).
- Destructuring: `let (q, r) = divmod(17, 5);`, `var (a, _) = t;`, nested patterns, `for (k, v) in pairs`, and tuple assignment `(a, b) = (b, a)` (the right side is complete before any target is written).
- Tuple patterns in `match` and `is`, nested with enum patterns, constants and guards, with the exhaustiveness and unreachable-pattern checks.
- Closures ([Closures](docs/language.md#closures)): `|x, y| x + y`, `|x| { ... }`, `|x| total += x`, `|| expr` and function literals `fn(x: i64) bool { ... }`; closure types `|A, B| R`. Parameter types come from the expected type or are written (`|x: i64|`); in a call of a generic function a closure's result type can fix a type parameter (`opt.map(|x| x * 2)`).
- A closure captures copies of the local variables it uses when it is created; they are read-only inside it (capture a pointer to share state). A closure value is 64 bytes, the code address and up to 56 bytes of captured values: nothing is allocated, so closures can be returned and stored in structs, arrays, `Vec`s and globals, and never dangle. A closure that would need more is an error that lists its captures with their sizes.
- `fn(A) R` is still the plain function pointer, unchanged. A function, or a closure literal that captures nothing, converts implicitly to a closure type of the same signature; a closure never converts to `fn`. Closures compare only with `null`.
- Local functions: `fn name(x: T) R { ... }` inside a function body captures like a closure and can call itself.
- Traits: `trait Shape { fn area(self: *Self) f64; fn describe(self: *Self) { ... } }` declares functions that types provide; `impl Shape for Circle { fn area(self: *Circle) f64 { ... } }` provides them (they become ordinary methods of the type), takes the type's existing methods (`impl Shape for Square {}`) and the trait's defaults. Impls exist for structs, enums with payloads, built-in scalar types and every instance of a generic type (`impl Eq for Pair[A: Eq, B: Eq]`); one impl per trait and type, in the file of the trait or of the type. Traits have a namespace of their own, so `trait`, `impl`, `dyn` and `Self` are contextual and std's trait names take nothing from programs. ([Traits](docs/language.md#traits))
- Bounds on type parameters: `fn max[T: Ord](a: T, b: T) T`, `[K: Eq + Hash, V]`, on functions, structs, enums, aliases, impls and methods (`fn Vec[T: Ord].sort_ord`). They are checked where a generic is used, with an error that says which impl to write, and a generic with bounds is also checked once at its definition: only what its bounds provide may be used on a value of its type parameters. ([Bounds](docs/language.md#bounds-on-type-parameters))
- `if T: Trait { ... } else { ... }` tests at compile time whether a type implements traits; only the chosen branch is compiled.
- Trait objects: `*dyn Shape` holds a pointer to any type that implements `Shape` (16 bytes: data pointer and vtable); `*T` converts to it implicitly, calls go through the vtable (`Circle.vtable.Shape` in the executable), on x86-64 and AArch64. ([Trait objects](docs/language.md#trait-objects-dyn-trait))
- Operators on structs and enums with payloads: `+ - * / %`, unary `-`, `== !=`, `< <= > >=` and the compound assignments call std's traits `Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`, `Eq`, `Ord`. `print`, `println` and `{}` print any type that implements `Display`. `impl Eq for T {}` (also `Ord`, `Hash`, `Display`) derives the function from the fields, so `==` and printing now work on enums with payloads. ([Operators](docs/language.md#operators-on-structs-and-enums))

### Standard library

- `std/option`: `Option[T]` and `Result[T, E]` with `is_some`/`is_none`, `unwrap` (with a clear panic), `expect`, `unwrap_or`, `map`, `and_then`, `or`, `ok_or`, `get`, `take`; `is_ok`/`is_err`, `unwrap_err`, `map_err`, `ok`, `err`. Not part of std/core, so existing names stay free. ([std/option](docs/std/option.md))
- `Option[T].map`, `Option[T].and_then`, `Result[T, E].map`, `Result[T, E].map_err`, `sort_slice[T]` and `Vec[T].sort` take closures (`f: |T| U`, `less: |T, T| bool`), so callbacks can use local state: `v.sort(|a, b| a.dist(o) < b.dist(o))`. Calls with plain functions keep working. `sort_by`, the untyped `Vec.sort` and `FmtOut.write` are unchanged.
- std/core declares the traits `Eq`, `Ord`, `Hash`, `Display`, `Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg` and `Scalar`; the built-in types implement them as their operators do. ([std's traits](docs/std/traits.md))
- `Map[K, V]` takes keys of any type that implements `Eq` and `Hash`; `sort_ord(xs)` and `Vec[T].sort_ord()` sort by `Ord`; `Vec[T]` prints as `[1, 2, 3]`; `Option` and `Result` compare, hash and print when their payloads do.

### Compiler

- New IR operations `OP_ASM`/`OP_ASMOUT` (inline assembly, with register-allocator constraints: fixed registers, clobbers, distinct operand registers, callee-saved registers saved automatically) and `OP_LOADV`/`OP_STOREV` (volatile accesses); the inline assemblers are `src/asm.c`, `src/x64asm.c` and `src/a64asm.c`.
- Enums with payloads, `match` patterns and the low-level declarations need no other change to the IR or the back ends. Programs that use none of the new features compile to the same bytes as with 0.3.0, on both architectures, normally and with `-g`; programs that call `sort_slice`, `Vec[T].sort` or the `map`/`and_then`/`map_err` of `Option` and `Result` get slightly different code for those calls (the function is passed as a closure value), with the same behaviour.
- Tuples and closures need no change to the IR or the back ends: a closure's code is an ordinary function that receives the closure's address as a hidden last argument, which a plain function in a closure value ignores, so converting `fn` to a closure needs no wrapper code ([internals](docs/internals.md#closures)). A closure created and called in the same function is inlined like a direct call.
- Closure code is named after the function it is written in (`main.closure1`, `max[i64].closure1`, local functions `main.walk`) in nm, objdump, mgdis and DWARF.
- Errors for the new features say what to do (tuple pattern sizes, out-of-range `t.N`, assigning / taking the address of / calling a self:*T method on a captured variable, a closure where a plain `fn` is required, captures over 56 bytes, a `try` before a closure's result type is known).
- Derived methods, default methods and the methods of built-in types are compiled from syntax trees the compiler writes.

### Tools

- mgfmt and mglsp read and format the new syntax (payloads, generic enums, patterns, guards, `is`); mglsp knows pattern bindings for definition, hover and completion. Vim and VS Code highlight `is` and `_`.
- mgfmt and mglsp read and format inline assembly, unions, packed structs and `align(N)`; mglsp's rename refuses a variable that an asm block names implicitly (`{x}`); mgdis decodes every inline-assembly form; Vim and VS Code highlight asm blocks (with the assembly inside the strings) and the new declarations.
- mgfmt formats tuples, tuple types and patterns, closures, closure types, function literals and local functions; mglsp reads them, and its definition, hover and completion know closure and local-function parameters, local functions and destructured names. Vim and VS Code highlight closure parameter lists and tuple elements (`t.0`).
- mgfmt and mglsp read and format traits, impls, bounds, `*dyn` and `if T:`; mglsp files the functions of impls as methods of their type. Vim and VS Code highlight `trait`, `impl`, `dyn` and `Self`.

### Tests

- `tests/check_asm_forms.sh` assembles every accepted inline-assembly form with the compiler and with NASM or clang (11,821 x86-64 and 3,059 AArch64 instructions, through the listing and through the input text) and compares the bytes; `tests/check_layout.sh` compares struct, union, packed and aligned layouts with clang; `tests/check_volatile.sh` checks the final IR of volatile accesses on both targets; `tools/fuzz/asmfuzz.py` fuzzes inline assembly under register pressure.
- New test programs for enums with payloads (`sum_*`: layouts against C, by-value ABI through many calls, in-place mutation through pointer patterns, recursive types) and for the low-level features (`asm_*`, `layout`, `volatile`, `lowlevel_syntax`), and about 80 new error tests, including multi-error reports for non-exhaustive matches.
- tests/cases/tuple_{basic,layout,match,abi} (layout vs clang) and closure_{basic,abi,std,generic,more,globals,fnlit} (closure_abi: 17 arguments with floats, aggregate parameters/results, calls through fields, Vecs, returned closures, register pressure, both architectures); 46 error tests (tuple_*, closure_*); mgfmt snippets and nesting generators; an LSP probe group.
- `tests/cases/trait_{basic,ops,derive,dyn,generic,std,edge}.mg` (dynamic dispatch on both architectures, derived traits, operators, bounds and definition checks, std traits) and 60 error tests (`trait_*`, three with complete multi-error reports).
- `tests/cases/round4_mix.mg` uses the new features together (a closure inside a bounded generic, tuples of structs compared through `Eq`, a trait object captured by a closure, inline assembly behind a closure, struct keys in `Map`), with the same output on x86-64 and AArch64, normally and with `-g`.

## 0.3.0

An ARM64 back end, automatic vectorization, generics and modules, formatted output and `try`, several errors per compile, a language server, a browser playground and a new heap allocator. Magnesium is now released under the MIT License.

### Language

- Generics: functions, structs, methods and type aliases take type parameters in square brackets (`fn max[T](a: T, b: T) T`, `struct Pair[A, B] { ... }`, `fn Pair[A, B].swap(...)`, `type Grid[T] = [8][8]T;`). Type arguments are inferred from a call's arguments (literals take the type another argument fixed: `max(x_u8, 1)` is `max[u8]`) or written out (`max[i64]`, `Vec[i64].new()`, `Pair[i64, f64] { ... }`). Each instance is compiled separately (monomorphization: no run-time cost, no change to the back end) and named with its arguments in the executable (`max[i64]`, `Pair[i64,f64].swap`). There are no constraints: an instance is type-checked when it is used, and an error inside it is followed by notes showing the chain of instantiations; chains deeper than 64 are refused. ([Generics](docs/language.md#generics))
- Modules: `import "x" as m;` reaches the file's names as `m.f`, `m.Point`, `m.Vec[T]`, `m.Color.Red`, `m.count`; a file that no file imports plainly keeps its names out of the shared namespace. `priv` before a declaration makes it private to its file (and a local symbol in the executable). A plain `import` works exactly as before. `priv` is contextual, not a reserved word. ([Modules](docs/language.md#modules-import-name-as-m))
- A generic struct may have the same name as a non-generic struct (`Vec[T]` and the older `Vec`).
- Formatted output: `printf`, `printfln`, `eprintf`, `eprintfln` and `format(dest, ...)` take a format string with `{}` placeholders and specs (`{:>8}`, `{:08.3}`, `{:#x}`, `{:+}`, `{:c}`, fill and alignment, precision for floats and text). The format string is checked when the program is compiled: the number of arguments, their types and every spec, with errors pointing at the placeholder. `format` writes into a `[]u8`/`*[N]u8` (snprintf rules), a `StrBuf`, or a `FmtOut` with a write function of your own. `print` and `println` are unchanged. ([language reference](docs/language.md#formatted-output))
- Error propagation: `try x` returns from the function when `x` is a failure (a negative signed integer, `false`, or `null`), passing the failure on, and `try x else v` returns `v` instead; deferred statements run as for `return`. `errdefer` runs only when its block is left through a failing `try`. ([`try`](docs/language.md#try-passing-failures-on), [`errdefer`](docs/language.md#errdefer))
- `try` and `errdefer` are new keywords (no program in the repository used them as names).
- `ARCH_X86_64` and `ARCH_AARCH64`, compile-time `bool` constants like `OS_MACOS`.

### Compiler

- An AArch64 (ARM64) back end: `--arch aarch64` with `--target linux` (static ELF; the whole test suite passes under QEMU) or `--target macos` (a dyld-loaded, ad-hoc signed Mach-O for Apple silicon; its structure and signature are checked with `codesign`, but it is untested on Apple silicon hardware). Its own instruction encoder (`src/a64.c`), instruction selection, frames with unwind tables, `-g` line tables, and the same results as x86-64 for integer division traps (`SIGFPE`) and out-of-range float conversions. See [docs/aarch64.md](docs/aarch64.md).
- Automatic vectorization (`src/vectorize.c`): innermost loops over arrays and pointers that map, fill or copy elements, or that sum, and, or, xor, or take the minimum or maximum of integers, run 16 bytes at a time with SSE2 on x86-64 and NEON on AArch64, for every integer and float element type (one element size per loop). The loop is versioned: run-time checks (trip count, every bounds check of the loop proven for all iterations at once, overlap of pointers whose distance is not known) choose the vector loop or the unchanged scalar one, which also runs the last iterations. Program output never changes: integer wraparound, panics of failed bounds checks and float results are exactly those of the scalar loop, and floating-point reductions are not vectorized because reordering them would change the rounding. `--no-vectorize` turns it off (its output is byte-identical to the compiler without the pass); `MAGNESIUM_VEC_LOG=1` says which loops were vectorized and why the others were not. The IR gains 128-bit vector vregs (`VReg.vec`, 16-byte spill slots) and the `OP_V*` instructions; targets opt in with `Target.vec_ok`. See [docs/internals.md](docs/internals.md#the-vectorizer-vectorizec).
- The back end is split into a machine-independent core (`back.c`, `opt.c`, `regalloc.c`, `code.c`) and targets behind one interface (`struct Target` in `src/target.h`): `x86_64.c` holds everything x86-64-specific (registers, calling convention, register-allocation constraints, instruction selection, frames and unwind notes, the entry stub, relocations), and `exe.c`/`dwarf.c` take the machine numbers, thread state, page size and unwind conventions from the target. The option `--arch x86_64|aarch64` (default `x86_64`) picks the target. Generated x86-64 code is unchanged, byte for byte (checked on every test, example, benchmark and app with `tests/check_refactor_identity.sh`).
- Several errors per run (up to 20, `--max-errors N`): the parser skips to the end of the statement or declaration and goes on, the type checker goes on with the next statement or function, and declarations that failed are not reported again where they are used. The first error is the one the compiler used to stop at. A final line counts the errors. ([Error reports](docs/language.md#error-reports))
- "did you mean ...?" suggestions for misspelled names, functions, types, fields, methods, enum members and struct-literal fields.
- `magnesium check FILE.mg [--stdin]`: reports errors without generating code (no `main` needed); with `--stdin` the text comes from standard input, and with `--stdin-for PATH` it replaces an imported file, for editors.
- Error messages for generics and modules: "cannot infer the type parameter `T` of `f`", "`x` is private to `file.mg`", "module `m` has no `x`" (with suggestions), "`Square` is already defined" now says where the other declaration is when it is in another file.
- The entry stub stores its initial stack pointer in the runtime's `rt_entry_sp` when reachable code uses that global (one instruction), so the heap can read `MG_HEAP`; programs that do not allocate are unchanged.
- The new language features cost nothing when they are not used: programs that do not use generics, modules, formatted output or `try` compile to the same code as before them.

### Standard library

- A new heap allocator, Ribbon ([docs/heap.md](docs/heap.md)), behind the same `alloc`, `alloc_zeroed`, `realloc` and `free`. 272 size classes (16-byte steps to 2 KiB, then 16 per power of two to 1 MiB) instead of power-of-two blocks; slabs with no header in front of any block (the metadata, including a 2-bit state per 16-byte granule, lives in separate mappings); page runs in 4 MiB chunks with best-fit bins and coalescing; huge blocks in mappings of their own with guard pages. Twelve kinds of bin, each measured or tested: front caches, partial, full and empty slabs, a tiny-block bitmap, unsorted runs, run bins, decommitted runs, retained huge mappings, known-zero memory, a quarantine and a condemned bin. Free memory goes back to the kernel (decommitted after a decay epoch, chunks unmapped); the old allocator kept every block under 1 MB mapped for good.
- Heap errors are detected and reported with the block's size class, exiting with status 1: double free, freeing an invalid or interior pointer, overflows past a block (an 8-byte canary with a keyed hash of the size), writes into freed blocks (poison checked before reuse), and overwritten free-list pointers (encoded with a per-process secret from `getrandom`/`getentropy`). Slot order is randomized. This is allocator hardening, not memory safety.
- Modes: `MG_HEAP=fast|strict|paranoid|continue` or `heap_set_mode`. Strict checks every canary and poison byte, keeps a 4096-block quarantine and runs a full heap check every so often; paranoid checks the whole heap before every operation; continue reports and goes on, condemning damaged blocks.
- Ribbon works with the kernel's page size: 4 KiB on x86-64, 16 KiB for arm64 programs on macOS, and on Linux what the kernel says (`AT_PAGESZ`: 16 KiB on the Raspberry Pi 5 and Asahi Linux, 64 KiB on some ARM servers). Its own pages stay 4 KiB. Everything it asks of the kernel (`munmap`, `mprotect`, `madvise`, fixed `mmap`) covers whole kernel pages and is checked before it is made: a request that is not would be refused, counted in `heap_stats().misaligned` and reported in strict mode. Free pages are handed back only where a whole kernel page is free, and only those count as known to be zero. Huge blocks and their guard pages are whole kernel pages. `heap_set_page(n)` and `MG_HEAP_PAGE=16k|64k` simulate bigger pages on a machine with 4 KiB pages, for tests (`tests/check_heap_pages.sh`, `tests/cases/heap_pages_*.mg`). `heap_stats()` gains `page`, `kernel_page` and `misaligned`. With 4 KiB pages nothing changes. ([Page sizes](docs/heap.md#page-sizes))
- Introspection: `heap_stats`, `heap_class_stats`, `heap_check`, `heap_dump`, `heap_trim`, `heap_block_size`, `heap_size_class`; `examples/heapviz.mg` draws the bins filling and draining.
- `realloc` that shrinks a block now always returns the same address (as documented), and a page-run block grows in place into free pages after it.
- `std/vec`: `Vec[T]`, a typed growable array (push, pop, get, at, set, insert, remove, swap_remove, items, sort, ...). `std/map`: `Map[K, V]` for keys with `==` and `StrMap[V]` for text keys, with any value type. `std/sort`: `sort_slice[T]`, a stable merge sort of any slice. VecI64, Vec, MapU64 and MapStr are unchanged.
- `std`: system calls and structure layouts for Linux on AArch64 (the generic system-call table, `openat` and the other `*at` calls, the 128-byte `struct stat`, `O_DIRECTORY`), selected with the new compile-time constant `ARCH_AARCH64`.
- `std/dns`: host-name lookup without libc: dotted quads, `/etc/hosts`, then DNS to the `/etc/resolv.conf` servers over UDP, with a TCP retry for truncated replies, `search`/`ndots`/`timeout`/`attempts`, CNAME chains, and a hardened reply parser. It never falls back to a public resolver.
- `std/url`: URL parsing, RFC 3986 relative references, HTTP/1.1 header helpers and a streaming chunked decoder.

### Tools

- `mglsp`, a language server written in Magnesium (`apps/mglsp`, [docs/mglsp.md](docs/mglsp.md)): diagnostics from the compiler for unsaved text, go to definition, hover (signatures, inferred types, doc comments, enum values), document and workspace symbols, completion (members after `.`, enum members, names in scope, std modules in `import`), signature help, references, rename and formatting through mgfmt; UTF-16 or UTF-8 positions; a lexer and parser that recover from half-typed code. The VS Code extension starts it (after `npm install` in `editors/vscode`); setups for Neovim, Vim, Helix and Emacs are documented. `tests/check_lsp.sh` checks it with scripted sessions, recovery cases and fuzzing, also under `MG_HEAP=strict`.
- mgfmt and mglsp's parser read generics and modules (`fn f[T]`, `Vec[i64]`, `m.Point { }`, `import "x" as m;`, `priv`); mglsp's semantic features (hover, definition, completion) do not know them yet.
- The VS Code and Vim grammars highlight `try`, `errdefer`, `priv`, generic declarations (`fn max[T](`, `fn Pair[A, B].swap(`, `type Grid[T] =`) and, in VS Code, explicit generic calls (`max[i64](...)`).

### Playground

- A browser playground ([docs/playground.md](docs/playground.md)): the compiler compiled to WebAssembly (`scripts/build-playground.sh`, wasi-sdk), an editor with Magnesium highlighting and the examples, live compilation in a worker, diagnostics with clickable locations, the assembly listing grouped by source line with addresses and bytes, a hex view of the executable with every ELF/Mach-O header, section and symbol labelled, Linux/macOS targets and the compiler options, download, share links (the program compressed into the URL fragment), dark and light themes, a phone layout. Published with GitHub Pages by `.github/workflows/pages.yml`.
- `playground/wasm/driver.c` replaces `src/main.c` in that build and uses only `src/magnesium.h`: the compiler sources needed no changes.
- Node tests (`playground/test/run.mjs`): every example and test case, for both targets, normally and with `-g`, compiles in WebAssembly to the same bytes as the native compiler, and errors give the same diagnostics; plus the listing-to-code alignment (checked against `objdump`), the executable parser (against `nm`) and share links. `playground/test/browser.mjs` tests the page in headless Chrome.

### Examples

- `cat`, `ls`, `sha256sum` and `httpget` use `try` and `eprintfln` (same behaviour).
- `examples/mgcurl.mg`: a small curl for `http://` URLs (`-i`, `-I`, `-L` up to 10 redirects, `-o`, `-v`, `--dns`), with Content-Length, chunked and read-until-close bodies, and a clear refusal of HTTPS.
- `examples/wordfreq.mg` uses `StrMap` and `Vec[T]` (same output).

### Tests and benchmarks

- `ARCH=aarch64 tests/run.sh` runs the whole suite as AArch64 Linux programs under QEMU, normally and with `-g`. `tests/check_a64_encoder.sh` compares the AArch64 encoder with clang's assembler over a wide range of operands for every encoder function (348,522 instructions), and `tests/check_a64_listing.sh` reassembles the AArch64 listing of every test, example and benchmark with clang and compares the bytes.
- `tests/check_refactor_identity.sh` compares the executables of every test, example, benchmark and app built by two compilers.
- `tests/cases/fmt_print.mg`, `fmt_format.mg` and `try_defer.mg` (every `try`/`errdefer` scenario checked against a hand-written version); 65 new error tests (`fmt_*`, `try_*`, `dym_*`, `multi_*`); `tests/errors/NAME.err` holds the complete output of a multi-error test, and `tests/run.sh` checks it and checks that `magnesium check` (also with `--stdin`) reports exactly what `build` does.
- `tests/cases/generics.mg`, `modules.mg`, `modules_open.mg` and `std_generic.mg`, and 51 error tests for generics and modules (`generic_*`, `module_*`).
- 19 new heap tests in `tests/cases/heap_*.mg`: a model-checked random workload, every size-class boundary, huge blocks and guard pages, memory returned to the kernel (checked with `mincore` on both systems), realloc across tiers, one test per kind of bin, a long stress run, the modes, and failing programs for every detected error (eight of them).
- `bench/allocs.mg` and `bench/allocs.c`: an allocation benchmark against the C library's `malloc`.
- Vectorizer tests `tests/cases/vec_maps.mg`, `vec_reduce.mg`, `vec_bounds.mg`, `vec_alias.mg` and `vec_misc.mg`, each checked against a C version in `tests/ref/` (and run under QEMU for AArch64); `tools/fuzz/vecfuzz.py`, a differential fuzzer of vectorized against `--no-vectorize` builds.
- Five benchmarks a vectorizer should win: `axpy` (f64 `y += a*x`), `dot` (i32 dot product), `arraysum` (i64 sum), `image` (8-bit blends and clamping) and `mapf32` (an f32 formula).
- `LINUX=1 tests/run.sh` runs all programs in one container (minutes instead of one container per test), and the shell's notice about a program killed by a signal is no longer mistaken for its output.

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
