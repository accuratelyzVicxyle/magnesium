# How the compiler works

This document is for people who want to read or change the compiler. It follows a program through `src/` from source text to executable file and names the functions that do each step, so you can open the file next to it. Everything here describes the code as it is in version 0.4.0; when they disagree, the code wins (and this page has a bug).

**Contents**

- [Overview](#overview)
- [The driver](#the-driver-mainc)
- [Lexer and parser](#lexer-and-parser-lexc-parsec)
- [Type checking and IR generation](#type-checking-and-ir-generation-genc)
- [The IR](#the-ir)
- [Slices and bounds checks](#slices-and-bounds-checks)
- [Optimizations](#optimizations)
- [Register allocation](#register-allocation)
- [Frames, tail calls and code layout](#frames-tail-calls-and-code-layout)
- [Targets](#targets-targeth)
- [Instruction selection](#instruction-selection)
- [The calling convention](#the-calling-convention)
- [Instruction encoding](#instruction-encoding-x64c)
- [Writing the executable](#writing-the-executable-exec)
- [Symbols](#symbols)
- [Debug information](#debug-information-dwarfc)
- [How a program starts, and why there is no libc](#how-a-program-starts-and-why-there-is-no-libc)
- [Inline assembly](#inline-assembly)
- [Debugging the back end](#debugging-the-back-end)
- [Testing](#testing)
- [Where to start when changing things](#where-to-start-when-changing-things)

## Overview

```text
source.mg ──lex()──> tokens ──parse_file()──> AST (Program of Decls)
          ──gen_module()──> IR: one Func per function, basic blocks of three-address
                            instructions over virtual registers, plus data symbols;
                            bounds checks are already in it as compares and branches
          ──backend_run()──> never-returns analysis, inlining (callees first, each one
                            cleaned up before its callers copy it), then per function:
                            clean-up, memory forwarding, loop optimizations,
                            if-conversion, target forms, graph-colouring register
                            allocation, layout, then the target (T): instruction
                            selection straight into machine code (x86_64.c with the
                            encoder x64.c) and unwind notes
          ──write_executable()──> layout, relocation, Mach-O or ELF file with symbols,
                            unwind tables and (with -g) line tables
```

| File | Lines | Job |
| --- | ---: | --- |
| `magnesium.h` | ~530 | Every shared data structure: tokens, AST, IR, module, debug rows, unwind notes |
| `util.c` | ~250 | Diagnostics (`error_at` prints the source line with a caret and goes on to the next recovery point), allocation, `StrBuf`, a string hash map |
| `lex.c` | ~290 | Source text to tokens |
| `parse.c` | ~980 | Recursive-descent parser, `import` resolution, the nesting limit |
| `gen.c` | ~5,340 | Type checking, constant evaluation, slices, bounds checks and their elimination, lowering to IR (also of `asm` statements, unions, packed and aligned types, volatile accesses) |
| `asm.c`, `asm.h` | ~400 | Inline assembly shared by both architectures: template tokenizer with `{operand}` references, labels, error columns, `asm_check()` and `asm_emit()` ([Inline assembly](#inline-assembly)) |
| `x64asm.c` | ~1,130 | The x86-64 inline assembler: NASM-syntax text to machine code through `x64.c`, choosing NASM's forms |
| `a64asm.c` | ~1,470 | The AArch64 inline assembler: GNU-syntax text to machine code through `a64.c`, choosing clang's forms |
| `back.c` | ~300 | Back-end driver: reachability, the per-function pipeline, frames and shrink-wrapping, the loop that hands instructions to the target |
| `opt.c` | ~3170 | IR helpers, CFG analyses, every optimization, inlining (target-independent) |
| `vectorize.c` | ~1440 | The loop vectorizer: innermost loops over arrays to 128-bit SIMD code, with the run-time checks that choose it (target-independent; [The vectorizer](#the-vectorizer-vectorizec)) |
| `regalloc.c` | ~560 | Liveness and the graph-colouring register allocator (target-independent) |
| `code.c` | ~110 | The machine-code buffer, relocations, listing, line rows and unwind notes shared by all encoders |
| `target.h`, `backend.h` | ~180 | The target interface (`struct Target`); declarations shared inside the core |
| `x86_64.c` | ~1250 | The x86-64 target: registers, calling convention, allocation constraints, instruction selection (also SSE2 vectors), frames, entry stub |
| `x64.c`, `x64.h` | ~910 | x86-64 instruction encoder and the assembly listing |
| `aarch64.c` | ~1360 | The AArch64 target: registers, calling convention, instruction selection (also NEON vectors), frames, the entry stub and the `SIGFPE` routine ([AArch64](aarch64.md)) |
| `a64.c`, `a64.h` | ~1390 | AArch64 instruction encoder and the assembly listing |
| `macho_dyld.c` | ~480 | Mach-O executables for Apple silicon: dyld-loaded, position-independent, ad-hoc signed (SHA-256 included) |
| `dwarf.c` | ~220 | DWARF 4 line tables and function entries for `-g`, unwind tables for every executable |
| `exe.c` | ~430 | Mach-O and ELF writer, symbol tables |
| `main.c` | ~220 | Command line, library lookup, `run` |

About 23,000 lines in all. The compiler is a single pass per stage with global state: each stage reads the previous stage's output from globals (`g_mod`, `g_code`, ...) and nothing is freed (`xalloc` never frees; the process is short-lived). It needs only the C11 standard library and POSIX.

## The driver (`main.c`)

`main()` parses the command line, then:

1. `find_lib_dir()` locates the standard library: `$MAGNESIUM_LIB`, or the first of `lib/`, `../lib/magnesium/`, `../lib/` next to the real path of the compiler executable that has a `std/` subdirectory.
2. `parse_file()` reads `std/core.mg` (unless `--no-std`), then the input file; imports are followed recursively.
3. `gen_module()` type-checks and builds the IR. (`check` stops here, with no `main` required; `--stdin` gives `parse_file()` the text of the input file through `g_stdin_name`/`g_stdin_text`.)
4. `backend_run()` produces machine code (and, for `asm`, the listing in `g_asm`).
5. `write_executable()` writes the file. For `run`, the executable goes to a fresh directory under `$TMPDIR`, is started with `fork`/`execv` with the remaining arguments, and is deleted afterwards; the compiler exits with the program's status, or 128 + signal number if it was killed.

`--unchecked` sets `g_unchecked`, which makes `gen.c` emit no run-time bounds checks. `--arch x86_64|aarch64` sets `g_target_arch`, which picks the back end's target (see [Targets](#targets-targeth)); `aarch64` selects the AArch64 back end ([AArch64](aarch64.md)), and `run` refuses a program built for another architecture. Besides the documented options there are two for testing: `--no-inline` (keep every call; `-g` implies it) and `--strict-asm` (an `asm` listing that NASM can reassemble; see [Testing](#testing)). The environment variable `MAGNESIUM_DUMP_TEXT=file` makes `write_executable` also dump the raw code bytes; the back end reads a few more ([Debugging the back end](#debugging-the-back-end)).

## Lexer and parser (`lex.c`, `parse.c`)

`lex()` turns a whole file into an array of `Token`s in one go. Keywords are recognized after an identifier is scanned; punctuation is matched longest-first from a table. Literal values are decoded here: `Token.ival` for integers and characters, `fval` for floats, and `str`/`slen` for the decoded bytes of strings.

The parser is recursive descent over that array with one token of lookahead (two or three in the few places that need it, through `peek2()`). It builds the AST types declared in `magnesium.h`: `Decl` (functions, structs, enums, constants, globals), `Stmt` and `Expr`, plus `TypeExpr` for types as written. Binary operators use precedence climbing (`parse_binary()` with `binprec()`); `as` sits between unary and binary operators (`parse_cast()`).

Details:

- **Slices, ranges and aliases.** `[]T` is a `TE_SLICE` type. In `a[...]`, a `..` turns the index expression into an `E_SLICE` with optional ends (`a[lo..hi]`, `a[lo..]`, `a[..hi]`, `a[..]`). A `for` header is a range when `..` or `..=` (the token `T_DOTDOTEQ`, `Stmt.incl`) follows the first expression, and a for-each otherwise. `type Name = T;` becomes a `D_ALIAS` declaration; `type` is recognized only at the start of a top-level declaration followed by a name, so it stays usable as an identifier.
- **Nesting limit.** The later stages walk the tree recursively, so `enter()` counts the parser's own recursion and `fin()` records each expression's height; beyond `MAX_NESTING` (1500) levels the parser stops with "code is nested too deeply" or "expression is too deep or too long" instead of letting a later stage overflow the C stack.
- **Struct literals and blocks.** `Name {` could start a struct literal or a block. The parser treats it as a struct literal only when it is followed by `}` or by `ident :`, and never while the flag `no_struct_lit` is set, which `parse_header_expr()` sets for the conditions of `if`, `while`, `match` and `for`. Parentheses, brackets and call arguments clear the flag again. A struct literal written in a header anyway gets a specific error that suggests the parentheses.
- **Imports** are handled during parsing: `parse_file()` resolves the path (`resolve_import()`), skips files already seen (keyed by `realpath`), and parses the imported file into the same `Program`, so all declarations end up in one flat list.
- **`try`** is parsed in `parse_unary()` into an `E_TRY` (`a` the operand, `b` the optional `else` value); `errdefer` is an `S_DEFER` with `on_error` set.
- **Enums with payloads.** An enum with type parameters or a variant with a payload sets `Decl.sum`; each member has a `VariantDecl` (form `VF_UNIT`, `VF_TUPLE` or `VF_STRUCT`, its payload fields as `Param`s; tuple fields are named `0`, `1`, ...). Variants are built with ordinary syntax: `E.V` is an `E_FIELD`, `E.V(...)` an `E_CALL`, `E.V { ... }` an `E_STRUCT_LIT` (read like `mod.Name { ... }`; after `E[A].V` or `m.E.V` the literal's `a` is the enum part and `str` the variant).
- **Tuples and closures.** `(A, B)` is a `TE_TUPLE` and `|A, B| R` a `TE_CLOSURE` type (`params`, `ret`, like `TE_FN`); `type_start()` takes `(`, `|` and `||`, except that while the parameters of a closure are read (`in_closure_params`) a `|` ends them. `(a, b)` is an `E_TUPLE`; `t.0` is an `E_FIELD` whose name is the number (the lexer reads a number after a `.` as decimal digits only, so `t.0.1` is two accesses). `|x| e`, `|x| { ... }` and `fn(x: T) R { ... }` are an `E_CLOSURE` with a `ClosureLit` (parameters with optional types, written result type, block or expression body; `|x| a += b` gets a block holding the assignment); a local `fn name(...)` statement is an `S_LET` of such a literal whose `ClosureLit.name` is set. `let (a, b) = e;` and `for (a, b) in e` are an `S_LET` and an `S_FOR` without a name whose `pats[0]` is the `E_TUPLE` pattern (names, `_`, nested tuples); `(a, b) = e;` is an ordinary `S_ASSIGN` whose target is an `E_TUPLE`.
- **Patterns** are `Expr`s too, read by `parse_pattern()` in *pattern mode* (`in_pattern`): call arguments are patterns, and `{` after a variant starts an `E_PATFIELDS` (`a` the variant, `names`/`args` the fields and their sub-patterns) when `field_pattern_ahead()`. `_` is just the identifier. A `match` arm's patterns are in `pats` and its guard in `e`; `x is P` is an `E_IS` (`a` the value, `b` the pattern) parsed at comparison precedence in `parse_binary()`, where `is` is recognized as an identifier after a complete operand. The checker decides what a pattern means from the matched type (a name is a binding or a variant, a call a tuple variant, and so on).

## Several errors per run

`error_at()` (`util.c`) prints a diagnostic and then, instead of exiting, `longjmp`s to the innermost **recovery point**, `*g_recover`, a `setjmp` made by the parser or the checker; without one it exits as before. `error_report()` prints and returns (the lexer goes on by itself: an unterminated string ends at its line, a bad character is dropped), and `error_silent()` jumps without printing, for errors that only follow from an earlier one. `error_help()` attaches a `= help:` line to the next error. A message repeated at the same position is printed once, at most `g_max_errors` (20, `--max-errors`) are printed, and `errors_finish()` exits with the count.

- **Parser.** `parse_block()` makes a recovery point per statement and `parse_file()` one per declaration. After an error, `skip_statement()` skips to the statement's `;` (or past its balanced `{ ... }`, counting the braces the failed statement had already opened, `open_braces()`), stopping early at the enclosing `}` or at a statement keyword that starts a line; `skip_declaration()` skips to the next declaration keyword at the start of a line outside braces. `g_err_same_line` drops a second syntax error on the same line, and `eof_guard()` a second error at the end of the file. A file whose lexer reported errors is not parsed, and `gen_module()` does not start when there were syntax errors.
- **Checker.** `gen_stmt()` is a recovery point (macro `GUARDED`), so is each declaration in each phase of `gen_module()` and each function. After an error `reset_after_error()` clears flags an abandoned walk left set (constants and aliases being evaluated; a struct whose layout was in progress becomes `broken`). Follow-up errors are avoided by poisoning: a `let` that failed is declared anyway with `Var.poisoned`, and a global declaration that failed puts its name in `poisoned`; `find_var()`, `resolve()`, `ensure_fields()` and `type_size()` abandon anything that uses such a name or a broken struct silently. `unknown_name()` reports an undefined name once per function. A function with an error (`fn_failed`) skips its end-of-function checks; its IR is never used, since the back end only runs when there were no errors.
- **Suggestions.** `unknown_name()` and `unknown_member()` look for the nearest candidate (locals first, then functions, built-ins, globals and constants; or types; or fields, methods and enum members) with `edit_distance()`, an optimal-string-alignment distance that ignores case, accepting at most a third of the name's length (at most 3).

## Type checking and IR generation (`gen.c`)

`gen_module()` works in phases over the flat declaration list, which is why declarations can appear in any order:

1. register struct, enum, alias and constant names, and generic templates (`check_free_name()` enforces the shared namespace), then resolve the aliases (`resolve_alias()`, which rejects cycles);
2. assign enum member values;
3. lay out structs (`type_size()`, which also detects a struct containing itself, a layout that depends on its own size, and objects of 2 GiB or more). A `union` (`Decl.is_union`) puts every field at offset 0; `packed` gives every field alignment 1; `align(N)` (`Decl.align_e`, `Param.align_e`, evaluated by `align_value()`) raises a field's or the struct's alignment. `new_slot()` refuses an alignment above 16, the stack's; a global's `align(N)` becomes its symbol's alignment, and `exe.c`/`macho_dyld.c` align the data and bss sections to the largest one;
4. build function signatures (`declare_fn()`, which also checks `main`'s signature and that a method's receiver is a struct);
5. lay out global variables and evaluate their initializers into bytes (`const_init()`, with the same typed constant folding as code), recording pointers stored in data as `DataReloc`s;
6. compile every function body (`gen_fn()`).

Two newer constructs are lowered entirely here. **Formatted output** (`gen_format()`): the literal format string is split by `parse_format()` into text pieces and placeholders (with the column of each, `str_loc()`, for errors), checked against the arguments (`check_spec()`), and turned into calls: `print_bytes` and println's `print_*` for `printf` without specs, otherwise `rt_fmt_bytes` and `rt_fmt_int/uint/float/str/bool(out, value, spec)` from `lib/std/fmt.mg` on a `FmtOut` built in a stack slot, the spec packed into one immediate (`pack_spec()`). **`try`** (`gen_try()`): one compare-and-branch; the failure block evaluates the `else` value or passes the operand on, then `gen_return()` runs the defers and errdefers (`run_defers_ex(..., failing)`) and returns, exactly like `return`. The bounds checks known to have passed before the `try` are kept for the code after it.

**Modules.** The parser makes a `Unit` per file (`parse_unit()`): its path (the `file` of every `Loc` in it), whether a plain `import` made it open, and its `import "x" as m;` aliases. Every declaration records its unit and `priv`. Step 0 of `gen_module()` gives each declaration a *key*: its plain name if it is public in an open file (so a program without modules uses exactly the old keys), else `name@N` with N the unit's id; methods are keyed by their struct's key, `Point@3.len`. `lookup(map, name, loc)` tries the scoped key of the file `loc` is in, then the plain one; `qual_decl()` answers `m.name` from the target unit's `exports`. Private and closed-module functions and globals get `Func.local`/`Sym.local`, so their symbols are local ones.

**Enums with payloads** (sum types) are `TY_STRUCT` types with `sum` set and a `Variant` table instead of fields (`sum_variants()`, `sum_layout()`), so everything aggregates have comes for free: memory values, the struct ABI, methods (keyed like a struct's), generics (a generic enum is a template in `generics` like a generic struct, instantiated by `instantiate_struct()`), symbols and `priv`. Each payload field's `offset` is from the start of the whole value. `gen_variant()` builds a value (`variant_target()` finds the enum and variant an expression names, inferring a generic enum's type arguments from the expected type or the payload); `const_variant()` does the same for global initializers. Patterns are checked into `CPat` trees (`resolve_pat()`: wildcards, bindings, variants with sub-patterns, integer and `bool` constants), compiled into tag tests (`gen_pat_test()`) and bindings (`gen_pat_bind()`, copies, or pointers when the matched value is a pointer). `gen_match_sum()` checks exhaustiveness and unreachable arms with the usual pattern-matrix algorithm (`pat_useful()`, `pat_missing()`, which also produces the example of a missing value for the error message), loads the tag once, and tests the arms in order, a failing guard going on with the next arm; the last pattern of an exhaustive match is not tested. `x is P` is compiled by `gen_is_branch()` as a condition; `is_bind_ok` says whether it may bind names (in an `if` or `while` condition, through `&&`: `has_is()` makes those statements open a scope for the bindings, and a `while` with bindings tests at the top). `try` on an Option-like or Result-like enum is `gen_try_sum()` (`sum_kind()` recognizes the shapes). No IR or back-end change was needed.

**Tuples** are `TY_TUPLE` types: structural, one `Type` per list of element types (`tuple_type()` interns them by the keys of the elements), with the elements as `fields` named `0`, `1`, ..., laid out like a struct's (`tuple_layout()`), so they are aggregates with the struct ABI. They are not `TY_STRUCT`s: struct and method code never sees them, and they have no `decl`. `gen_tuple()` builds a literal (elements typed by the expected tuple type when there is one); `t.N` is `tuple_elem_place()` from `gen_field()`; destructuring (`gen_let_tuple()`, `bind_for_tuple()`) and tuple assignment (`gen_assign_tuple()`, the right side copied first, targets typed by `target_type()` without generating code) are in the same block. Tuple patterns are a `CP_TUPLE` in the pattern machinery of enums with payloads: for the pattern-matrix algorithm a tuple type is a type with one constructor whose fields are the elements (`ctor_count()`, `ctor_arity()`, `ctor_field_ty()`), so `gen_match_sum()`, exhaustiveness and `is` work on them unchanged. `==` and `!=` on tuples (`tuple_compare()`, `tuple_cmp_branch()`) compare element by element through `gen_binop()`, the general `==`. Closures (`TY_CLOSURE`) are described in [Closures](#closures).

**Generics** are resolved here, by monomorphization: the back end only ever sees ordinary functions and structs. A generic declaration is a template (`generics` for structs and aliases, keyed `Name[]`; `gfns`; `gmethods`, keyed `<struct key>.<method>`). `instantiate_struct()` and `instantiate_fn()` make one instance per template and list of type arguments (`targs_key()`), cached in the template's `insts`. An instance carries a `TEnv` (parameter names to types), which `resolve()` consults first while its fields, signature or body are being checked; a struct instance's fields are resolved lazily like any struct's. Instance bodies are appended to the function list, so they are compiled after everything else and no existing function id changes. Calls infer the type arguments in `infer_call()`, matching parameter type expressions against argument types (`unify()`), with literal arguments evaluated last. Each instance has an `Inst` record (its name and where it was requested, chained to the instance whose code requested it); `inst_notes()` turns the chain into the `= note:` lines after an error (through `g_error_notes` in util.c), and a chain deeper than 64 is an error.

Type checking and code generation are the same walk. `gen_expr(e, hint)` returns a `Val`: a type plus where the value is. A value is an immediate (`VK_IMM`, `VK_FIMM`), a virtual register (`VK_REG`), or, for structs and arrays, a memory operand (`VK_MEM`). The `hint` is the type the context expects; it is how [literals adapt](language.md#literal-typing) (`int_literal()`, `is_literalish()`). `gen_place()` returns a `Place` for anything that can be assigned or have its address taken.

Conventions that shape the IR:

- **Scalars in registers.** A scalar local lives in one virtual register for its whole life, unless its address is taken anywhere in the function (`scan_stmt()` collects those names into `addr_taken`, by name, before the body is compiled), in which case it gets a stack slot.
- **Aggregates in memory.** Structs, arrays and slices always live in stack slots or global data (a slice is a 16-byte `{ptr, len}` aggregate), except that a local slice whose address is never taken keeps its pointer and length in two vregs. They are passed as a pointer to a private copy (`agg_arg()`) and returned through a hidden pointer, the `sret_reg`.
- **Canonical integers.** An integer vreg always holds the sign- or zero-extension of its value to 64 bits. Widening casts are therefore free; operations that can overflow a narrow type (`+ - * <<`, negation, narrowing casts) are followed by an `OP_EXT` (`normalize()`).
- **Folding while building.** Operations on two immediates are computed on the spot (`fold_int()`, `fold_float()`); multiplication and division by constants are strength-reduced in `int_arith()` (shifts, masks, and the reciprocal multiplication of `const_divide()`, after Granlund and Montgomery).
- **Conditions as control flow.** `gen_branch()` compiles a condition directly into compare-and-branch instructions, with `&&`, `||` and `!` turned into jumps. A `bool` value is only materialized when one is needed as a value.
- **Rotated loops.** `while` and `for` put the test at the bottom of the loop and jump to it once on entry, so each iteration runs one conditional branch. `for x in collection` becomes a counted loop over the elements (an array is walked in place, a slice is captured once); `a..=b` is compiled so that it terminates when `b` is the largest value of its type. Each loop is still bracketed by `loop_begin()`/`loop_end()`, which record a `LoopInfo`; the back end now finds loops itself and only keeps these records consistent.
- **`defer`.** Deferred statements are kept per scope (`DeferRec`) and compiled again at every exit that leaves the scope (`run_defers()`): end of block, `break`/`continue` up to the loop's scope, `return` up to the function. Each copy is compiled with the variables that were visible at the `defer`.
- **Unreachable code** after a `return` is still compiled into a fresh, unreachable block, so it is type-checked; the backend drops it.

Each instruction records the source line of the statement it came from (`cur_loc`), for `-g`.

String literals become read-only data symbols (`str_sym()`, which shares identical strings); float constants are pooled the same way in the backend (`fconst_sym()`).

## Traits and dynamic dispatch

Traits are lowered entirely in `gen.c` (the section "traits", plus small hooks), to ordinary methods, calls and data: there is no IR or back-end support for them.

- **Registry.** Traits live in their own namespace: a trait `Shape` is registered under the key `Shape:trait` (scoped like every other name, `Shape:trait@N` for a private or closed file), so it never collides with a type or a function. `declare_trait()` (after step 1) numbers the functions that `*dyn` can call (`slot[]`: receiver `self: *Self`, no other `Self`). `declare_impl()` (after step 3) resolves the trait and the type, checks coherence (one impl per trait and type, in the trait's or the type's file) and records an `Impl`: for a non-generic type under `TRAITKEY|TYPEKEY`, for a generic struct or enum under the generic's key, with the impl's bounds. `impl_of()` answers "does this type implement that trait": the compiler's own implementations for built-in types (`builtin_impl()`), an `Impl`, a generic impl whose bounds the instance's arguments meet, or, for a type parameter in a definition check, its bounds.
- **Methods.** The parser turns every function written in an impl into an ordinary method declaration (`Type.m`, with `Self` in its signature replaced by the type as written, and the impl's type parameters for a generic type), so step 4 declares it like any method (`declare_impl_fn()` checks its signature against the trait). After step 4, `complete_impl()` gives each impl the functions it leaves out: the type's existing method, an instance of the trait's default (the default's body compiled with `Self` bound to the type, `default_instance()`), or for std's `Eq`, `Ord`, `Hash` and `Display` a **derived** method (`derived_instance()`). For instances of generic types these are made on first use (`trait_find_method()`, reached from `find_method()`). `Self` is one more entry of the instance's `TEnv`.
- **Methods the compiler writes** (derived ones, and the methods of built-in types such as `i64.less`, `builtin_method()`) are written as syntax trees and compiled by `gen_fn()` like any function: a derived `eq` is a list of `if self.f != other.f { return false; }`, field by field (arrays in a loop), and for an enum `#tag(self) != #tag(other)` and then a `match` on `self` with a nested `match` on `other` binding both payloads. Names starting with `#` (`#format`, `#hash`, `#combine`, `#tag`, and the bindings `#a0`, `#b0`, ...) cannot be written in source: they are handled by `trait_builtin()`, so no program name can shadow them. Errors are not expected in this code: `derived_instance()` first checks that every field's type implements the trait and reports the field otherwise.
- **Operators.** `gen_binop()` (and the comparison case of `gen_branch_inner()`, and unary minus) send any operand of a `TY_STRUCT` type to `gen_op_trait()`: it finds std's trait for the operator, checks the impl (or reports which one to write) and calls the method: `Eq.eq`/`Ord.less` with the operands' addresses (`<=`, `>`, `>=` swap the operands and/or negate the result), `Add.add` & co. with copies, returning through the usual hidden result pointer. Compound assignment goes through `gen_binop()` too. `print_val()`, `check_spec()` and `fmt_value()` send struct-like values to `Display`: a `FmtOut` on the stack whose `write` is `rt_fmt_to_stdout` for `print`, the current one for `format`.
- **Bounds** are checked by `check_bounds()` at the start of `instantiate_fn()` and `instantiate_struct()` (and for generic aliases), so every way of instantiating a generic checks them where it happens, with the usual instantiation notes.
- **Definition checks** (`def_checks()`, before step 6): every generic with bounds is compiled once by `gen_fn()` into a throw-away `Func` (a function id of -1), with each type parameter bound to an opaque type: a `TY_STRUCT` with `param` set, eight bytes, no fields, whose `impl_of()` is exactly its bounds. Operators, method calls (`param_method()`: a signature-only `Fn` from the trait) and `Display` on it go through the trait code above; anything else fails the ordinary way (a struct without fields, no casts to and from aggregates, no literals of its type). While `def_checking` is set, `instantiate_fn()` returns signature-only instances (`def_instance()`, bounds still checked) and no vtable or method is registered, so the check leaves nothing behind. `if T: Trait` checks both branches there, the first with the trait added to the parameter's bounds. Trait defaults are checked the same way with `Self` an opaque type that implements the trait. A generic whose check failed is poisoned, so its instances report nothing more.

**Trait objects.** `*dyn Trait` is a `TY_STRUCT` without a declaration (`dyn_type()`, one per trait): 16 bytes, alignment 8, an aggregate like a slice. `coerce()` turns a `*T` (with `T` implementing the trait) into one (`coerce_dyn()`): a stack slot holding the data pointer and the address of the **vtable** for `T` and the trait, a data symbol made on first use (`vtable_sym()`):

```text
TYPE.vtable.TRAIT:            (a local data symbol, 8 bytes per slot, alignment 8)
    +0   address of the type's method for the trait's first dispatchable function
    +8   ... the second one, in the order the trait declares them
```

The words are filled by `DataReloc`s to the methods (defaults, derived and built-in methods included), so the back end keeps those methods alive like any function stored in data, and on arm64 macOS dyld slides them like other data pointers. A trait without dispatchable functions still gets one zero word. A call `d.m(args)` (`trait_method_recv()`) loads the data pointer (word 0) and the vtable (word 1), loads the function pointer at `8 * slot`, and emits an `OP_CALLI` with the data pointer as the first argument and the rest as usual: the same IR on x86-64 and AArch64. Printing a `*dyn Display` calls its `fmt` slot the same way. `==` on two `*dyn` values compares both words; with `null`, only the data pointer.

## Slices and bounds checks

Bounds checks are generated by the front end as ordinary IR; there is no check opcode, and the back end knows nothing about them except that the functions they call never return.

- **A check** (`index_check()`, `guard()` in `gen.c`) is one compare and one conditional branch, unsigned, so a negative index fails like a huge one: `idx < len` for an index, `idx <= len` for `&a[len]` (an end pointer is allowed), `0 <= lo <= hi <= len` for a slice. A constant index or slice that cannot be in range for a fixed array is rejected at compile time, also with `--unchecked`.
- **The failure path** (`fail_stub()`): the branch goes to a small **stub** block that stores the values to report (index, length, line) into the globals `rt_fail_a`, `rt_fail_b`, `rt_fail_c`, `rt_fail_line` and jumps to a per-function **tail** that calls `rt_index_fail(file)`, `rt_slice_fail(file)` or `rt_assert_fail(file)` in `std/core`. Stubs contain no call. Inside a loop the stub is placed just outside the loop, so a passing check falls through; tails go at the end of the function. With `--no-std` the tail writes a fixed message with a raw `write` system call and exits, unless the program defines the `rt_*` functions itself.
- **Elimination.** A check is not emitted when the front end can see it always passes. The rules are patterns, not a range analysis: `for i in a..b` (or `..=`) with `a >= 0` and `b` a constant that fits, or `xs.len` of a slice variable the body does not assign (also for an inner loop starting at the outer variable or that plus one); `while i < bound` where `i` is a local only set to literals and incremented, until the body changes `i`; a check made by a `while` condition (`while i < n && s[i] != ' '`) is not repeated in the body; the same variable indexing the same slice (or an array of the same length) again in straight-line code is checked once (`note_check()`, `cond_checks()`, `forget_checks()`). `for x in xs` needs no checks at all.
- **`--unchecked`** leaves out the run-time checks; the code is then what it would be without bounds checking. `assert` (`gen_builtin()`) uses the same stub and tail machinery and is never removed.

The cost: one compare and a not-taken branch per check that remains, and, because the tail calls a handler, a function with a remaining check is no longer a leaf for the purpose of stack alignment.

## The IR

Declared in `magnesium.h`. A `Module` (`g_mod`) holds every `Func`, every data `Sym` (string literals, float constants, globals) and the data relocations.

A `Func` is a list of `Block`s plus a layout order (`order`); each block is a list of `Ins` ending in a jump, branch or return. Vregs are **not** in SSA form: a vreg may be assigned in several places (a variable assigned in a loop is one vreg), which keeps the front end simple. Many passes work on "SSA-like" vregs, those with one definition that dominates all their uses, which the back end identifies itself (`analyze_defs()`).

An instruction (`Ins`) has an opcode, a destination vreg `dst`, operands `a` and `b` (vregs) or an immediate (`imm`/`fimm` with `b_imm` set), up to two memory operands `m` and `m2`, branch targets `t1`/`t2`, an operand size and signedness where they matter, and an argument list for calls. `-1` means "none" everywhere.

A memory operand (`Mem`) is one of

```text
[vreg base + vreg index * scale + disp]
[stack slot + vreg index * scale + disp]
[data symbol + disp]                      (RIP-relative)
```

Opcodes (`enum Op`):

| Group | Opcodes |
| --- | --- |
| constants, moves | `OP_IMM`, `OP_FIMM`, `OP_MOV` |
| integer arithmetic | `OP_ADD OP_SUB OP_MUL OP_AND OP_OR OP_XOR OP_SHL OP_SHR OP_SAR` (register or immediate second operand), `OP_SDIV OP_UDIV OP_SREM OP_UREM`, `OP_SMULHI OP_UMULHI` (high half of a 128-bit product, for division by constants), `OP_NEG OP_NOT` |
| extension | `OP_EXT`: truncate to `size` bytes and sign- or zero-extend |
| comparisons | `OP_SETCC` (integer), `OP_FSETCC` (float), with a condition code `CC_EQ ... CC_AE` |
| float arithmetic | `OP_FADD OP_FSUB OP_FMUL OP_FDIV OP_FNEG OP_FSQRT` |
| conversions | `OP_SI2F OP_UI2F OP_F2SI OP_F2UI OP_F2F` |
| memory | `OP_LOAD OP_STORE OP_LEA`, `OP_MEMCPY`/`OP_MEMZERO` (fixed size), `OP_REPMOVS`/`OP_REPSTOS` (the `mem_copy`/`mem_fill` built-ins) |
| calls | `OP_CALL` (direct), `OP_CALLI` (through a vreg), `OP_FNADDR`, `OP_SYSCALL` |
| control | `OP_ENTRY` (defines the incoming parameters), `OP_JMP`, `OP_BR`, `OP_FBR` (compare and branch), `OP_RET` |
| created by the back end only | `OP_SELECT` (`dst = (a cc b) ? args[0] : args[1]`, a conditional move), `OP_SWITCH` (a jump table: `goto args[a - imm]` when in range, else `t1`; `args` are block ids), `OP_RMW` (`[m] = [m] op (a \| imm)`, with the operation in `cc`) |
| inline assembly | `OP_ASM` (the block `g_mod.asms[imm]`; `args` are its inputs), `OP_ASMOUT` (`dst` = output number `imm` of the `OP_ASM` just before it); see [Inline assembly](#inline-assembly) |
| volatile accesses | `OP_LOADV`, `OP_STOREV`: `OP_LOAD`/`OP_STORE` that no pass may remove, merge, forward, hoist, fold or vectorize |
| vectors, created by the vectorizer only | `OP_VLOAD OP_VSTORE` (16 bytes, any alignment), `OP_VSPLAT` (a scalar in every lane), `OP_VADD OP_VSUB OP_VMUL`, `OP_VAND OP_VOR OP_VXOR`, `OP_VSHL OP_VSHR OP_VSAR` (by an immediate), `OP_VMIN OP_VMAX` (`sign`: signed lanes), `OP_VFADD OP_VFSUB OP_VFMUL OP_VFDIV OP_VFSQRT`, `OP_VREDUCE` (all lanes combined with the operation in `cc`, extended to 64 bits); `size` is the lane size; see [The vectorizer](#the-vectorizer-vectorizec) |

Vregs have a class (`CLS_GP` or `CLS_FP`, also called `CLS_XMM`; a 128-bit vector is a `CLS_FP` vreg with `vec` set) and carry the register allocator's fields (`start`/`end` interval, `reg`, `spill_slot`, hints, forbidden registers, spill weight). Stack `Slot`s have a size and alignment; their offsets from `rsp` are assigned when the frame is laid out.

`MAGNESIUM_DUMP_IR=<function>` prints a function's IR after each stage of the back end (see [Debugging the back end](#debugging-the-back-end)); `magnesium asm` shows the final result.

The back end also adds two condition codes, `CC_TZ` and `CC_TNZ` (`(a & b) == 0` and `!= 0`, for `test`), a `cold` flag on blocks, and per-function fields for inlining (`inline_size`, `inline_leaf`), the never-returns analysis (`noreturn`) and the unwind notes (`cfi_first`, `cfi_count`). The front end leaves all of them zero.

## Optimizations

`backend_run()` in `back.c` works on the whole program first, then on each function (`optimize()` in `opt.c`, then `gen_func()`). Nothing in `opt.c` and `regalloc.c` knows the machine: they ask the target (`T`) which IR forms it accepts and which registers it has.

**Whole program.**

1. **Reachability.** Starting from `main`, `exit` (which the entry stub calls) and every function whose address is stored in global data, it follows each function's `refs`. Only reachable functions are compiled, so a program carries only the runtime functions it uses. Global variables are always kept (the heap keeps its state in a mapping it makes on first use, so its globals are only three words).
2. **Functions that never return.** A fixed point over the call graph marks every function whose entry cannot reach a `return` when a call to a never-returning function ends its block (`func_can_return()`). `exit`, `panic` and the `rt_*_fail` handlers are found this way, with no annotation. Calls to such functions end their block, and they are never inlined.
3. **Inlining** (`inline_into()`, `inline_call()`), callees first. Each function is cleaned up (the per-function simplification below) before its callers look at it, so the size test sees real code. A call is replaced by a copy of the callee when the callee is not recursive and does not end the program, and its cleaned-up size is at most `INLINE_MAX_INS` (14) IR instructions, or `INLINE_MAX_LOOP` (48) when the call is in a loop and the callee makes no calls of its own, or `INLINE_MAX_SINGLE` (300) when it is the function's only call site; the caller must stay under `INLINE_MAX_CALLER` (6000). Calls through a constant function pointer become direct calls during clean-up and get a second chance. Reachability is computed again afterwards, so fully inlined functions disappear. `--no-inline` and `-g` turn inlining off.

**Per function** (`optimize()`), in this order:

1. **Clean-up to a fixed point** (`simplify_loop()`, up to 8 rounds): block merging; constant and copy propagation with folding (`simplify()`, `fold_ins()`: copies replaced by their source, constants turned into immediates, `x*8` into `x<<3`, redundant sign and zero extensions dropped, branches on a just-computed flag turned into branches on the comparison); dead code; jump threading through blocks that only test a value the predecessor has just set (`thread_known_branches()`); CFG clean-up; global common-subexpression elimination over the dominator tree (`global_cse()`); and, in the first two rounds, **memory value forwarding** (`forward_memory()`): a load from a location whose content is already known, from an earlier load or the value just stored, becomes a register copy.
2. **Dead stores** (`dead_stores()`): a store that is overwritten in the same block before anything can read it is dropped.
3. **Loops** (natural loops from the dominator tree, `build_loops()`, with their own preheaders): **rotation** (`rotate_loops()`: the test is copied in front of the loop, so the body is entered only when it runs, which is what makes hoisting loads and divisions legal), **loop-invariant code motion** (`licm()`: arithmetic, addresses of globals, constants that need a register, loads when nothing in the loop can write the location and the load cannot newly fault, divisions from the loop's first block), and **strength reduction** (`strength_reduce()`: `i*K` becomes a second counter, `base + (inv + i)*scale` is re-associated, and a counter used only as `fixed + i` becomes a running pointer).
4. **If-conversion** (`if_convert()`): a branch around one to three cheap register operations becomes `OP_SELECT` (a `cmov`): min, max, abs, clamp, conditional counters. Selects of 1 and 0 become `setcc`. It is not applied in loops to values that feed addresses, where a well-predicted branch is better.
5. **Block-local CSE** (`local_cse()`).
6. **Vectorization** (`vectorize()` in `vectorize.c`, for targets with `T->vec_ok`; `--no-vectorize` or `MAGNESIUM_NO=vec` turn it off): innermost loops over arrays become 128-bit SIMD loops, described [below](#the-vectorizer-vectorizec).
7. **Target forms**, which only the code generator understands, each produced only when the target asks for it in `Target.forms` (x86-64 asks for all of them): read-modify-write instructions (`form_rmw()`: `add [m], r` at any width), `test` for `x & m == 0` (`form_tests()`), loads folded into the instruction that uses them even when not adjacent, and narrow memory operands compared with constants directly (`fold_loads()`, `narrow_compare()`); **jump tables** (`form_switches()`: a chain of four or more `== constant` tests on one value in a compact range, which is what `match` lowers to, becomes one range check and `jmp [table + i*8]`, the table in read-only data as absolute addresses); **constant sinking** (`sink_constants()`: a constant used once after a call is computed there, not kept across it).
8. **Cold code** (`mark_cold()`): a block from which every path ends in a call to a never-returning function, such as the tail of a bounds check, is marked cold.
9. **Parameter splitting** (`split_params()`): parameters get separate vregs in the call-free blocks at the start of a function, so an early `return` needs no callee-saved register.

**Alias analysis** (`may_alias()`, used by forwarding, dead stores and LICM) describes an address as root + offset + k × stride. Two accesses do not overlap when they are different globals or different locals, when one is a local whose address never leaves the function (`find_escapes()`) and the other goes through a pointer, or when they have the same root and offsets that cannot meet modulo the stride (`a[i].x` and `a[j].y`). This relies on two rules of the language, stated in the [reference](language.md#undefined-behaviour-and-traps): **an index or pointer offset stays inside the object it starts from, and address arithmetic does not wrap**; and reading a scalar declared `= undefined` before writing it gives an arbitrary value. Code that walks from one global into the next through an out-of-range index can therefore read a stale value. Memory forwarding has a work budget per function (`FM_BUDGET`) and stops when it is used up, which keeps very large functions fast.

Done earlier, in `gen.c`, while the IR is built: constant folding, folding of branches on constant conditions (so `if OS_MACOS` costs nothing), strength reduction of multiplication, division and remainder by constants, compare-and-branch fusion and rotated loops, bounds-check elimination, inline expansion of small struct copies into plain loads and stores.

What the optimizer does not do: no loop unrolling (except the vector loops, two vectors per iteration), no vectorization of floating-point reductions or of loops that mix element sizes, no live-range splitting (other than for parameters), no `cmov` for float values, no binary search for sparse `match`, no interprocedural analysis beyond inlining and the never-returns analysis.

## The vectorizer (`vectorize.c`)

The pass looks at every innermost loop and turns it into a loop that processes 16 bytes of every array per step, when it can prove that this changes nothing the program can observe. It runs after if-conversion and local CSE, before the target forms, on clean IR: loads and stores still separate, conditional moves already formed (so `if x > m { m = x; }` is a `select`).

**What qualifies.** The loop's blocks must form one cycle through the header, joined by jumps or by bounds checks; exactly one exit (to a block that is not cold) is the loop's test, the others must be bounds checks, and the blocks after the test may hold nothing but checks. The pass then walks the body once, symbolically, giving each value one of these descriptions:

- **affine**: `root + Σ c·v + off + k·step`, where `k` counts iterations, `v` are values fixed for the whole loop and the root is a global or a stack slot. Induction variables (`i = i + c`, their only change in the loop), indexes and addresses are affine. Invariants are expanded through their definition outside the loop when it is their only one and dominates every use (so the value cannot have changed in between), so two hoisted row addresses `m[0]` and `m[1]` are seen to share one base.
- **a lane value**: loaded from memory whose address advances by the element size every iteration, or computed from lane values and invariants (which are splatted into every lane) by an operation with a lane-wise equivalent: `+ - * & | ^ ~`, negation, shifts by a constant, integer min/max (a `select` on a comparison of its own two operands), float `+ - * /`, negation, `sqrt`.
- **a reduction**: an accumulator read once per iteration, by its own update `s = s op x`, with `op` one of `+ - & | ^` or integer min/max, possibly followed by the extension that wraps it to its type.

Every access must have the same element size W (1, 2, 4 or 8 bytes): there are 16 / W lanes. Anything else (a call, a division, a conversion, an access with another stride, a value computed in the loop and read after it, a loop-carried value that is not a reduction) leaves the loop alone. `MAGNESIUM_VEC_LOG=1` prints, for every innermost loop, `vectorized` or the reason it was not.

**Exactness.** Integer lanes keep only the low W bytes of the 64-bit values the scalar code computes. That is exact for `+ - * & | ^ <<` and for stores of W bytes. Operations that look at the high bits (right shifts, comparisons, reductions whose result is not truncated to W) need the scalar value to be the sign or zero extension of its lane; the pass tracks that for each value (loads and extensions establish it, additions lose it). An invariant used in a min/max whose extension is not known is checked at run time to fit the lanes. Float lanes compute exactly what the scalar instructions compute. **Floating-point reductions are never vectorized**: adding the lanes separately reorders the additions and changes the rounding, and doing them in order would gain nothing.

**The transformed loop.** The original loop is kept unchanged as the scalar version; the vector code is put in front of it:

```text
preheader -> checks --(any fails)--------------------------------> scalar loop -> exit
               |                                                       ^
             vector loop: two vectors per step, then one if odd        |
               |                                                       |
             reductions combined, induction variables advanced --------+ (iterations left)
               `--(all done)--> exit
```

The checks compute the trip count N from the exit test (`<`, `<=`, unsigned, or `!=`, the counter stepping up by a power of two; counters that are not simple `i + 1` loops must stay below 2^62) and require N to be at least the lane count (and below 2^56, so that byte counts cannot overflow). **Bounds checks**: a check `idx < len` with `idx` advancing by one passes on every iteration exactly when its first and last values are below `len` without wrapping; the vector loop then needs no checks. When any check could fail, the scalar loop runs from the start, so the panic reports the same index after the same stores. **Overlap**: two accesses through the same base are a known distance apart and are decided at compile time; accesses through different pointers get one run-time test per store and other base. Doing 16 bytes at a time is wrong only when a load reads bytes that a store of an earlier iteration of the same 16-byte step would have written first (distance between -16 and 0 for a load before the store, between -16 and 16 otherwise); so `a[i] = a[i + 1]` is vectorized, `a[i + 1] = a[i]` is not, and `c[i] = a[i] + b[i]` with `c == a` still is. The remaining iterations, fewer than one vector, run in the scalar loop, which is entered with the induction variables and accumulators advanced.

**Targets.** The pass creates a vector instruction only when `T->vec_ok()` accepts it (op, lane size, signedness). x86-64 uses SSE2 only (no SSE4 or AVX, which not every x86-64 has): it has no 64-bit multiply, 64-bit min/max or 64-bit arithmetic right shift, and no byte shifts; a 32-bit multiply is two `pmuludq`, signed byte and dword min/max a compare and a blend. AArch64 uses NEON (`ldr q`, `add`/`mul`/`smin`/... on `.16b .8h .4s .2d`, `addv`, `umaxv`, `dup`). Vectors live in the float registers; a spilled vector gets a 16-byte slot; on AArch64 a vector never lives in `v8`-`v15`, whose upper halves are not saved across calls.

**Tests.** `tests/cases/vec_*.mg` (each checked against the C program in `tests/ref/`) cover every element type and operation, every length from 0 to 40, unaligned starts, overlapping arguments at every distance from -20 to 20 elements, failing bounds checks, register pressure and reductions. `tools/fuzz/vecfuzz.py` generates random loops of these kinds and requires the same output with and without `--no-vectorize` (with `--docker --arch aarch64`, under qemu).

## Register allocation

`allocate()` is a graph-colouring allocator in the style of Chaitin and Briggs, run on the code after a final liveness analysis and dead-code pass (`liveness()`, `dead_code()`; the dead-code pass also removes values whose only reader is their own update).

- **Interference** comes from exact liveness: two vregs of the same class interfere when one is defined while the other is live (a copy does not make its destination interfere with its source). Instructions that destroy registers (calls and system calls destroy every caller-saved register and every XMM register; division destroys `rax` and `rdx`; variable shifts `rcx`; large block copies `rsi rdi rcx` or `rax rdi rcx`) add those registers to the forbidden set of every value live across them. Since liveness is exact, a call in a cold block that never returns clobbers only what is live there.
- **Coalescing.** Copies and two-address operands record affinities; conservative (Briggs) coalescing merges a pair when that cannot make the graph harder to colour, never ties a value that wants a particular register to one that can never have it, and never ties a value that could stay in a caller-saved register to one that has to survive a call.
- **Simplify and select.** Nodes certain to get a colour are removed first; when none is left, the one with the lowest spill cost is removed optimistically. The cost is the number of definitions and uses, each weighted by 8 to the power of its loop depth (1/64 in a cold block), divided by the node's degree plus one, and lower for a value that can simply be recomputed. Colours are then chosen in reverse order, preferring the register a value has been hinted to (arguments, results, `rax` for dividends, `rcx` for shift counts, the register of an affinity partner), then caller-saved registers, and among those one that no neighbour still to be coloured is waiting for. Callee-saved registers (`rbx rbp r12 r13 r14 r15`) are used only by values that really live across a call.
- **Spilling and rematerialization.** A value without a colour gets an 8-byte stack slot (16 bytes, aligned, for a vector) and is loaded into a scratch register at each use. Constants and fixed addresses without a colour are not spilled: they are recomputed at each use, and the allocation is repeated (`allow_remat`, at most twice).
- **The target's part.** The allocator itself is machine-independent: the registers come from `T->allocatable`, `callee_saved` and `gp_order`, what each instruction destroys from `T->clobbers()`, argument and result registers from `T->classify_args()` and `ret_reg`, and the remaining wishes (fixed registers of division and shifts, two-address forms) from `T->ra_def()` and `T->ra_hints()`, which call back `ra_hint()`, `ra_affinity()`, `ra_interfere()` and `ra_forbid()`.
- **Scratch registers.** On x86-64, `r10`, `r11`, `xmm14` and `xmm15` are never allocated; instruction selection uses them for spilled operands and temporary values. `rsp` is the stack pointer; `rbp` is an ordinary register (there is no frame pointer).

Afterwards `remove_noop_moves()` deletes copies between two vregs that ended up in the same place.

## Frames, tail calls and code layout

`gen_func()` in `back.c`, after allocation (the frame itself is laid out by the target, `T->frame_layout()`; below for x86-64):

- **Block layout** (`layout_blocks()`): cold blocks go behind all other blocks of the function; blocks lying between the blocks of a loop without belonging to it move behind the loop; the head of each innermost loop is aligned to 16 bytes with multi-byte `nop`s.
- **Frame layout**: the callee-saved registers the function uses are pushed, then `rsp` is lowered by the frame size. The frame holds, from `rsp` up, the outgoing stack arguments of the largest call, then every stack slot at its alignment (capped at 16), padded so that `rsp` is 16-byte aligned at every call. Everything is addressed from `rsp`.
- **Shrink-wrapping**: the prologue is emitted where control first enters a block that needs the frame (`block_needs_frame()`: a call, a stack slot, or a callee-saved register), not necessarily at the function's entry. An early `return` before that point leaves without ever touching the stack (`fib` returns for `n < 2` frameless), and a cold block entered from frameless code sets up the frame itself.
- **Tail calls**: `return f(...)`, where the result is passed on untouched, all arguments are in registers and no local's address exists, tears down the frame and leaves with `jmp f`. Off with `-g`, since the caller's frame disappears from backtraces.
- **Unwind notes**: every push, pop and change of `rsp` is recorded (`cfi_note()` in `code.c`, with DWARF register numbers), for the `.debug_frame` tables (see [Debug information](#debug-information-dwarfc)).

## Targets (`target.h`)

Everything that depends on the processor is behind one pointer, `const Target *T`, chosen by `target_select()` from `g_target_arch` (`--arch`). A target is a `struct Target` (see the comments in `target.h`) made of data and hooks:

| | |
| --- | --- |
| registers and calling convention | register counts per class, the allocatable, callee-saved and scratch sets, the allocation order, result registers, `classify_args()` |
| IR forms | `forms`: `TF_SELECT`, `TF_SELECT_FEQ`, `TF_TEST_CC`, `TF_LOAD_OPERAND`, `TF_RMW`, `TF_SWITCH`; the optimizer creates `OP_SELECT`, test conditions, folded loads, `OP_RMW` and `OP_SWITCH` only for targets that accept them |
| register allocation | `clobbers()`, `ra_def()`, `ra_hints()` |
| code generation | `frame_layout()`, `prologue()`, `cfi_switch()`, `gen_ins()`, `gen_tail_call()`, `entry_stub()`; the encoder's labels (`new_label()`, `bind_label()`, `align_code()`, ...) and loop alignment |
| object files | `apply_reloc()` (how a code reference is patched), ELF `e_machine`, Mach-O CPU type and initial thread state, page size per OS, `macho_dyld` (macOS executables loaded by dyld, for arm64: `write_macho_dyld()`) |
| unwind tables | DWARF numbers of the stack pointer and return-address column, the CFA at entry |

The core gives targets a few services: the shared state of the function being compiled (`F`, `block_label`, `in_frame`, `stack_arg_bytes`, `has_calls`), the code buffer and listing (`code.c`), `cfi_note()`, `note_line()`, `add_table_ref()` for jump tables and `fconst_sym()` for float constants. Every pass in `opt.c` and `regalloc.c` runs for every target.

`x86_64.c` is the x86-64 target and `aarch64.c` the AArch64 one, with its encoder in `a64.c` ([AArch64](aarch64.md) describes its conventions, how it differs and how it is tested). The interface is versioned with the AArch64 work; `tests/check_refactor_identity.sh REF_COMPILER` checks that a change to the core leaves every x86-64 executable byte for byte as a reference compiler writes it.

## Instruction selection

On x86-64 (`x86_64.c`), `gen_ins()` translates one IR instruction at a time directly into machine code by calling the encoder. There is no separate machine IR. `OP_SELECT` becomes `cmp` and `cmov`, `OP_SWITCH` a range check and an indirect `jmp`, `OP_RMW` an ALU instruction with a memory destination. It knows the x86 two-operand forms: if the destination register is the same as the second operand, it swaps operands of commutative operations or computes in a scratch register; `add` of three distinct registers or of a register and an immediate becomes `lea`; multiplication by an immediate uses the three-operand `imul`; comparisons against 0 use `test`. Notable cases:

- **Branches** (`OP_BR`, `OP_FBR`) use `branch_to()`, which inverts the condition when the true target is the next block, so the common path falls through.
- **Float comparisons** use `ucomisd`/`ucomiss` with the operands ordered so only "above" conditions are needed, and check the parity flag for `==` and `!=` so NaN compares unequal.
- **Division** moves the dividend to `rax`, sign-extends with `cqo`/`cdq` (or clears `rdx`) and uses `idiv`/`div` of the right width.
- **Conversions** from `u64` to float and from float to `u64`, which x86 lacks, are expanded into short sequences (halving with rounding to odd, or subtracting 2^63).
- **Calls** store stack arguments first, then move register arguments into place as a parallel move (`parallel_move()` resolves cycles through `r11`/`xmm15`), then call. `OP_ENTRY` does the reverse at the start of a function.
- **Vectors** (`gen_vec()`): SSE2 packed instructions (`movups`, `paddd`, `pminub`, `mulpd`, ...) with the same two-operand handling; a spilled operand is read straight from its 16-byte-aligned slot. A 32-bit multiply uses `pmuludq` on the even and odd lanes and shuffles the halves together; signed byte and dword min/max use `pcmpgt` and a blend; a splat is `movq`/`movd` plus shuffles; a horizontal reduction folds the halves with `pshufd` and shifts.
- **Block copies and clears** of up to 128 bytes are unrolled into 16-byte `movups` (or 8-byte) moves with an overlapping tail; larger ones use `rep movsb`/`rep stosb`.

For `-g`, `note_line()` records a row (code offset, file, line) whenever the source line changes.

## The calling convention

Magnesium functions only call each other, so the convention is private, but it is chosen to look like System V AMD64, so analysis tools' default assumptions hold:

| | |
| --- | --- |
| integer and pointer arguments | `rdi rsi rdx rcx r8 r9`, then the stack |
| float arguments | `xmm0` to `xmm7`, then the stack |
| stack arguments | 8 bytes each, in argument order, starting at `[rsp + 8]` on entry (just above the return address) |
| struct, array and slice arguments | a pointer to a copy the callee may modify, as an integer argument |
| integer and pointer results | `rax` |
| float results | `xmm0` |
| struct, array and slice results | written through a hidden pointer passed as the first integer argument (unlike System V, it is not returned in `rax`) |
| callee-saved | `rbx rbp r12 r13 r14 r15` |
| caller-saved | everything else, including every XMM register |
| stack alignment | `rsp` is a multiple of 16 at each `call` |
| calls through a closure | the closure value's address as a hidden **last** integer argument (see [Closures](#closures)) |

There is no red zone use and no frame pointer chain. Backtraces come from the unwind tables (`.debug_frame`) that every non-stripped executable carries; there is no `.eh_frame`, since nothing unwinds the stack at run time.

System calls follow the kernel convention: number in `rax`, arguments in `rdi rsi rdx r10 r8 r9`, result in `rax`; `rcx` and `r11` are destroyed. On macOS, the kernel reports an error by setting the carry flag and returning a positive errno, so the compiler emits `jae` over a `neg rax` after every `syscall` to give `-errno` like Linux.

## Closures

A **closure value** (`TY_CLOSURE`, `|A| R`) is a 64-byte aggregate: the address of the code at offset 0, then `CLOSURE_ENV_BYTES` (56) bytes holding copies of the captured variables, each at its natural alignment in the order the body first uses them. Like a struct, it lives in memory, is passed as a pointer to a private copy and returned through the hidden result pointer. Its `elem` is the `TY_FN` of the same signature.

**Calling convention.** The code of a closure that captures something is an ordinary function with one extra parameter, the **last** one: the address of the closure value. A call `f(a, b)` loads the code address from the closure and makes an ordinary indirect call `code(a, b, &f)` (`OP_CALLI`; the hidden result pointer, if any, still comes first). A closure that captures nothing compiles to a plain function without that parameter: it is a valid `fn(...)` value, and a closure value made from any plain function (the implicit `fn` -> closure conversion, `closure_of_fn()`) is called exactly the same way: the plain function simply ignores the trailing argument. That is sound because on both targets arguments are assigned to registers and stack slots strictly from left to right and stack arguments are removed by the caller, so an extra last argument changes nothing for a callee that does not expect it. No thunks, no second kind of call. The optimizer may turn such a call into a direct `OP_CALL` when it sees which function is stored (memory forwarding of the closure value) and then inline it; `inline_call()` maps only as many arguments as the callee has parameters, dropping the extra one.

**Compiling a literal** (`gen_closure_fn()`). A closure's body is compiled where its literal is reached, as a `Func` of its own, nested inside the compilation of the enclosing function: the per-function state of `gen.c` (current function and block, scopes, loops, result type, defers' and checks' bookkeeping, `addr_taken`, ...) is saved in an `FnState` and restored afterwards, and `clos_cur` points at the closure's `ClosCtx`. The closure's scope chain ends at its own root scope, so `return`, `defer`, `break`, `try` and `addr_taken` are the closure's own. When `local_var()` does not find a name in the closure's scopes it calls `clos_capture()`, which looks in the scopes that were visible where the literal is (`ClosCtx.outer`) and, for a closure inside a closure, recursively in the enclosing closure (which then captures it too). A captured variable becomes a read-only `Var` (`captured`) at `[env + 8 + offset]` in the closure's root scope; `env` is a vreg that is added to the closure's `OP_ENTRY` as its last parameter once the body is done and turned out to capture something. Captures are thus discovered exactly, by name resolution itself, and an inferred result type (`fn_ret == ty_infer` until the first `return`, `clos_return_infer()`, which also inserts the hidden result pointer into `OP_ENTRY` for an aggregate) falls out of the same walk. Back in the enclosing function `gen_closure()` builds the value: `OP_FNADDR` and a copy of each captured variable into a 64-byte temporary, or just the function's address when nothing is captured. The closure's `Fn` is marked (`mark_clos_fn()`) so step 6 of `gen_module()` does not compile it again.

**Local functions** are closures with a name (`ClosureLit.name`). A call of that name in its own body (`clos_special_call()`) is a direct `OP_CALL` of the closure's own function that passes its own `env` as the last argument; if the function turns out to capture nothing, those calls lose that argument again (the call sites are recorded in `ClosCtx.self_calls`).

**Typing.** The parameter types of `|x| ...` come from the expected type (`hint`); in a generic call `infer_call()` hands a closure argument a partial hint (`clos_partial_hint()`: the parameter types, and `ty_infer` for a result that mentions unknown type parameters), and closure arguments wait for a third pass so that literal arguments can fix the type parameters first. `coerce()` converts `fn` values and `null` to closure types (`clos_coerce()`); `prep_cmp()` reduces `f == null` to a comparison of the code address (`clos_null_cmp()`). The checks that keep captures read-only are `clos_check_assign()`, `clos_check_addr()` and `clos_check_method()`.

**Symbols.** The function of a closure is named `outer.closureN` (N counts the closures compiled in `outer`, in source order) and a local function `outer.name` (`clos_symbol()`); it is local exactly when the enclosing function is.

## Instruction encoding (`x64.c`)

Each `x_*` function appends one instruction's bytes to `g_code` (the buffer in `code.c`, shared with other encoders) and, when the listing is wanted (`g_listing`), one line of NASM-syntax assembly to `g_asm`. Because the listing is produced by the same call that produces the bytes, it cannot disagree with them.

- **Operands.** `op_rr()` encodes register-register forms and `op_rm()` register-memory forms: optional prefix (`0x66`, `0xF2`, `0xF3`), REX (emitted only when needed: 64-bit operand size, a register above 7, or byte access to `sil`/`dil`/`spl`/`bpl`), opcode, ModRM, SIB when there is an index or the base is `rsp`/`r12`, and an 8- or 32-bit displacement (forced for `rbp`/`r13` bases). `norm()` swaps base and index the way NASM does, to save a byte.
- **RIP-relative operands.** A memory operand whose base is a data symbol or function is encoded as `[rip + disp32]` with a zero displacement and a `CodeReloc` (offset, target, addend); the addend accounts for immediate bytes that follow the displacement.
- **Short forms.** The encoder picks the forms an assembler would: `xor r32, r32` for zero, `mov r32, imm32` for small positive constants, sign-extended `imm8` for ALU operations, the `rax` short forms, `cdqe` when applicable.
- **Labels.** Each function has its own labels. A backward jump within reach uses the 2-byte short form; a forward jump always uses the 32-bit form, patched when the label is bound (`x_bind()`). Labels nothing jumps to are dropped from the listing (`x_prune_labels()`).
- **New forms in 0.2.0**: `cmovcc`, `test` with an immediate or memory operand, ALU operations with a memory destination at 1, 2, 4 and 8 bytes (including `cmp m, imm`), `jmp [m]` and `jmp r` for jump tables, `jmp` to a function for tail calls, `xorps x, m`, a flag-preserving `mov r, 0`, and multi-byte `nop`s for alignment.
- **Strict listing.** With `--strict-asm`, the listing writes `short`/`near` on every jump, prefixes function names with `F_` and data with `D_` so they cannot collide with NASM keywords, and `main.c` adds the `org` address and data labels at their final addresses, so `nasm -f bin` reproduces the code section byte for byte.

## Writing the executable (`exe.c`)

`write_executable()` lays out the file, resolves every reference to an absolute address, and writes either format. The layout is the same idea for both:

```text
file offset 0    headers | code | string literals | other constants     (mapped read + execute)
next page        initialized globals | zero-filled globals (bss)         (mapped read + write)
after that       [debug sections] symbol table, string table, section headers   (not loaded)
```

Code starts right after the headers (16-byte aligned); string literals follow the code, then 16-byte-aligned constants (floats). The writable part starts on the next page boundary in the file; bss takes no file space. Read-only data symbols that the code never referenced are left out. Code references are resolved as RIP-relative 32-bit offsets (`CodeReloc`); pointers stored in global data (`DataReloc`), and the entries of jump tables, become absolute 64-bit addresses, which is fine because the executables are not position-independent: they load at a fixed address.

### Mach-O (macOS)

Base address `0x100000000`. The header is followed by these load commands:

| Command | Contents |
| --- | --- |
| `LC_SEGMENT_64 __PAGEZERO` | 4 GB of inaccessible memory at address 0 (makes null dereferences fault) |
| `LC_SEGMENT_64 __TEXT` (r-x) | sections `__text`, `__cstring` (string literals), `__const` (other constants) |
| `LC_SEGMENT_64 __DATA` (rw-) | `__data`, `__bss` (zero fill), when there are globals |
| `LC_SEGMENT_64 __DWARF` | `__debug_frame` (unwind tables) unless `--strip`; with `-g` also `__debug_abbrev`, `__debug_info`, `__debug_line` |
| `LC_SEGMENT_64 __LINKEDIT` | function starts, symbol table and string table |
| `LC_SYMTAB` | the symbol table (`nlist_64` entries) |
| `LC_FUNCTION_STARTS` | ULEB128 deltas between function addresses, which lldb and other tools use to find functions |
| `LC_UNIXTHREAD` | the initial thread state, with only `rip` set, to the entry stub |

There is no `LC_MAIN`, no `LC_LOAD_DYLINKER` and no `LC_LOAD_DYLIB`: the kernel maps the segments and jumps to `rip` directly, with no dynamic loader. The file is flagged `MH_NOUNDEFS`. Putting the DWARF sections in the executable itself, in their own segment, is what Go does; it means no separate `.dSYM` bundle is needed.

### ELF (Linux)

Base address `0x400000`. An ELF64 header (`ET_EXEC`, machine x86-64) and two or three program headers:

| Program header | Contents |
| --- | --- |
| `PT_LOAD` r-x | file offset 0 up to the end of the read-only data: headers, code, constants |
| `PT_LOAD` rw- | initialized globals; its memory size is larger than its file size by the bss |
| `PT_GNU_STACK` | marks the stack non-executable |

There is no `PT_INTERP` and no `PT_DYNAMIC`: it is a static executable. Unless `--strip`, section headers follow at the end of the file: `.text`, `.rodata`, `.data`, `.bss`, `.debug_abbrev`, `.debug_info` and `.debug_line` with `-g`, `.debug_frame`, `.symtab`, `.strtab`, `.shstrtab`.

`--strip` leaves out the symbol table, the line tables, the unwind tables and, on ELF, the section headers. With `--no-std --strip`, `examples/tiny.mg` becomes a 248-byte Linux executable: a 64-byte ELF header, two program headers, and the code.

## Symbols

Every compiled function and every global variable gets a symbol with its address; on ELF also its size and type (`STT_FUNC` or `STT_OBJECT`), all global, preceded by an `STT_FILE` symbol naming the source file. The entry stub is `_start` on ELF and `start` on Mach-O. On Mach-O every other name gets the platform's leading underscore (`_main`, `_Vec3.dot`). Methods keep their source name, `Type.method`, with the dot. Instances of generics are named with their type arguments, without spaces: `max[i64]`, `Pair[i64,f64].swap`. String literals and float constants have no symbols. Inlined functions that no longer exist as functions have no symbol either; `-g` or `--no-inline` keeps them all.

## Debug information (`dwarf.c`)

Unless `--strip`, every executable carries **unwind tables**: `dwarf_frame_build()` writes a `.debug_frame` section (`__DWARF,__debug_frame` on Mach-O) with one CIE (on entry, the CFA is `rsp + 8` and the return address is at CFA - 8; the target supplies these: `dwarf_sp`, `dwarf_ra`, `entry_cfa_offset`, `ra_on_stack`) and one FDE per function, built from the notes the target recorded (`cfi_note()`) at every push, pop and `rsp` adjustment, including the shrink-wrapped paths. The entry stub's FDE marks the return address as undefined, the end of the stack. gdb and lldb use the tables to walk through frameless and shrink-wrapped functions, with or without `-g`.

With `-g`, `dwarf_build()` adds DWARF version 4 line information:

- `.debug_abbrev`: two abbreviations, compile unit and subprogram.
- `.debug_info`: one compile unit (producer `Magnesium 0.4.0`, language `DW_LANG_C99` because that is the closest language debuggers know, the main source file name, the working directory, the code range) with one `DW_TAG_subprogram` per compiled function: name, declaring file and line, address range.
- `.debug_line`: a line-number program built from the rows `note_line()` recorded during code generation, using only `set_address`, `set_file`, `advance_line`, `advance_pc`, `copy` and `end_sequence`. File names carry their own paths (no include directories).

Not described: variables, parameters and types. So debuggers can set breakpoints by line and function, step through lines and show backtraces, but cannot print variables by name. `-g` also implies `--no-inline` and turns tail calls off, so that every function in the source is a function in the binary and every caller appears in a backtrace.

## How a program starts, and why there is no libc

`backend_run()` has the target emit the entry stub before all functions (`T->entry_stub()`; on x86-64 seven instructions):

```asm
_start:
    mov rdi, [rsp]        ; argc, put on the stack by the kernel
    lea rsi, [rsp+8]      ; argv, the array right above it
    and rsp, -16          ; align the stack for calls
    call main
    mov rdi, rax          ; main's result (xor edi, edi if main returns nothing)
    call exit             ; std/core: flush, then the exit system call
    ud2                   ; never reached
```

Both kernels start a static executable with the same stack layout: `argc`, the `argv` pointers, a null pointer, the environment pointers, a null pointer, and then (on Linux) the auxiliary vector.

One instruction is optional. If reachable code uses the runtime's global `rt_entry_sp: *i64`, the stub begins with `mov [rip + rt_entry_sp], rsp`, so that the runtime can find the environment (`rt_entry_sp + argc + 2`); the heap reads its mode from `MG_HEAP` that way, and on Linux the kernel's page size from the auxiliary vector after the environment (`AT_PAGESZ`). `gen_module()` records the global's symbol (`Module.entry_sp_sym`, or -1 when there is no such global of that type), and `backend_run()` looks for a load or store of that symbol in the reachable functions after inlining. A program that never allocates does not use it, so its stub, and its executable, are exactly as before.

Nothing else is needed to run `main`: no dynamic loader resolves symbols, no C runtime initializes `stdio` or `malloc`, no thread-local storage is set up, no constructors run.

Everything a C program would get from libc, a Magnesium program gets from `lib/std/core.mg`, written in Magnesium on top of the `syscall` built-in: buffered output in an 8 KB array flushed with `write`, buffered input, the heap allocator ([Ribbon](heap.md): slabs, page runs in 4 MiB chunks and individually mapped huge blocks, all metadata out of line, with canaries, a quarantine and twelve kinds of bin), `exit`, `panic`, a few string functions, number formatting, and the handlers for failed bounds checks and assertions. The compiler itself only provides operations that are single instructions or need type information (`print` dispatches on argument types to the runtime's `print_*` functions). Because unreachable functions are not compiled, a program that does not print carries no printing code.

The price is that Magnesium programs cannot call C libraries, and on macOS they use the kernel's system-call interface directly, which Apple considers private and may change between releases (it is stable in practice; tested on macOS 12).

## Inline assembly

An `asm x86_64 (...) { "..." }` statement goes through every stage, and each keeps it opaque where it must.

**Parsing** (`parse_asm()` in `parse.c`): `asm` followed by an identifier starts the statement (two identifiers in a row are never an expression, so the word stays usable as a name). The result is an `S_ASM` statement with an `AsmStmt`: the architecture name, the operands as written (`AsmOpnd`: direction, `reg`/`freg` or a register name, the expression, clobbers) and the string literals.

**Checking and lowering** (`gen_asm()` at the end of `gen.c`). Operands are checked (types, assignable places, register names through `asm_register()`, registers that cannot be used through `asm_reg_reserved()`, two inputs or outputs in one register), inputs are evaluated in order and outputs' places computed before the block. The result is an `AsmBlock` (`magnesium.h`): for each operand its direction, class, fixed register or `AK_CLASS`, size and signedness, index among the inputs (`in_idx`) and outputs (`out_idx`); the template split into `AsmLine`s, each remembering its string literal so that errors can point at a column inside it (`asm_loc()`); `nomem`; and `fixed_mask`, every fixed operand register and clobber as a packed mask (GP registers in bits 0-31, FP in 32-63). `asm_check()` then assembles the text once with stand-in registers (distinct, and none of the fixed ones) into the code buffer and throws the bytes away: every mistake in the text is reported now, at its column, for either architecture. A block for the target's architecture becomes

```text
OP_ASM #k (v1, v2)        args: the input vregs, in AsmBlock order
v7 = OP_ASMOUT #0         one per output, directly after it
v8 = OP_ASMOUT #1
```

followed by the stores of the outputs into their places (narrow integers re-extended with `OP_EXT`, a `bool` reduced to its low byte); a block for the other architecture is generated into an unreachable block, so its operands are type-checked but nothing runs. The bounds-check eliminations treat an output like an assignment (`asm_assigns()`, `scan_nonneg()`).

**Optimizer.** `OP_ASM` and `OP_ASMOUT` are not pure, so nothing removes, hoists, sinks or merges them; `OP_ASMOUT` has no inputs, so no pass inserts code between it and its `OP_ASM` (the passes that insert instructions put them in front of a use, or in preheaders). For memory, `writes_memory()` and `reads_memory()` are true for `OP_ASM` (dead stores, load folding and read-modify-write formation stop at a block), and `write_effect()` gives "anything" unless the block is `nomem`, so memory forwarding and LICM treat it like a call; LICM also does not move a division across one. The output vregs are ordinary single definitions, so constant and copy propagation, CSE and LICM work around them unchanged; the vectorizer rejects loops containing either opcode ("unsupported operation"). Inlining copies a block like any instruction (the `AsmBlock` is shared: it holds no vregs).

**Register allocation.** Just before allocation, `asm_prepare()` (`back.c`) gives every `reg`/`freg` operand a vreg of its own, copied from the input right before the block and to the output right after it (an `inout` operand uses one vreg for both). `allocate()` (`regalloc.c`) then applies the block's constraints itself, for every target: values live across the block may not use `fixed_mask` (it is the block's clobber set); fixed operands are hinted to their registers; the copies may not use `fixed_mask` either, get a very high spill weight (so they are almost never spilled), and interfere with every output of the block, outputs also with every register input: so all operands of a block are in different registers, as the rules promise. `gen_func()` adds the callee-saved registers in `fixed_mask` to the registers the frame saves, makes the frame save the link register when an AArch64 block clobbers `x30`, and `block_needs_frame()` sets the frame up before such a block (shrink-wrapping).

**Code generation** (`gen_asm()` in `x86_64.c` and `aarch64.c`): (1) the register of each operand, or for one that was spilled after all, a free scratch register (`r10 r11 xmm14 xmm15`; `x16 x17 x8 v31 v30`) not named by the block; (2) fixed inputs moved into place as a parallel move, cycles broken through a free scratch register or, when the block uses all of them, by exchanging (`xchg`, or three `eor`/`xorps`); spilled fixed inputs loaded straight into their registers; (3) `asm_emit()`; (4) outputs stored or moved to where their `OP_ASMOUT` vregs live, again in parallel. `OP_ASMOUT` itself emits nothing.

**Encoding** (`asm.c`, `x64asm.c`, `a64asm.c`). `asm_emit()` tokenizes each line (`asm_tokenize()`: identifiers, numbers, punctuation, and `{name:mod}` resolved to the operand's register, or to a number for a `const` operand), binds the block's labels to fresh target labels (`T->new_label()`, `T->bind_label()`, so jumps are encoded and patched like the compiler's own), records a `-g` line row per instruction (`note_line()` with the string's line), and hands the rest of the line to the architecture: `x64asm.c` parses NASM operands (sizes, `[base+index*scale+disp]` as NASM normalizes it), picks the encoding NASM would (shortest immediate, the accumulator short forms, `mov r64, imm` as `mov r32, imm` when it zero-extends, NASM's prefix order) and emits it through `x_generic()` in `x64.c`, which writes the bytes and the listing line; `a64asm.c` parses GNU operands and calls the same `a_*` encoder functions the code generator uses, plus `a_raw()` for the instructions the code generator never needs (exclusive and atomic accesses, barriers, system registers, CRC32), choosing aliases as clang does (`mov x0, #imm` is the `movz`, `movn` or `orr` clang would pick). The listing line is always the canonical spelling of what was encoded, so `--strict-asm` listings still reassemble with NASM and AArch64 listings with clang (`tests/check_encoder.sh`, `tests/check_a64_listing.sh`, which now assembles with `-march=armv8.1-a` for the atomics), and mgdis decodes every x86-64 form (`tests/check_mgdis.sh`; `apps/mgdis/check/compare.py` knows that `xchg` operands commute and that `rep` before `scas` is `repe`). `tests/check_asm_forms.sh` checks every form both ways, from the listing and from the text as written: `tests/asm_forms.py` generates ~11,800 x86-64 and ~3,000 AArch64 instructions, `tests/asm_forms_drv.c` assembles them outside the compiler, and NASM and clang must produce the same bytes.

**Volatile accesses** are `OP_LOADV`/`OP_STOREV`, which the targets compile exactly like `OP_LOAD`/`OP_STORE` (one instruction of the access size). Because they are different opcodes, every pattern that looks for `OP_LOAD`/`OP_STORE` (forwarding, dead stores, LICM, load folding, RMW, the vectorizer) ignores them; `writes_memory()` is true for both and `reads_memory()` for the load, so they also stay ordered with stores, calls and asm blocks; `write_effect()` of a volatile store kills what is known about its bytes. `tests/check_volatile.sh` looks at the final IR of small functions, with the plain versions next to them to show that the optimizations would otherwise apply.

## Debugging the back end

The back end (`opt.c`) reads three environment variables. They are tools for working on the compiler, not part of the language, and are not listed by `--help`:

| Variable | Effect |
| --- | --- |
| `MAGNESIUM_DUMP_IR=<function>` (or `*`) | prints the IR of that function (or of all) to stderr after each stage: input, simplified, after LICM, optimized, allocated |
| `MAGNESIUM_NO=<name>,<name>,...` | switches optimizations off: `fwd` (memory forwarding), `dse`, `gcse`, `lcse`, `thread`, `rotate`, `licm`, `sr0` and `sr1` (strength reduction), `addr`, `ifconv`, `rmw`, `tests`, `fold`, `switch`, `sink`, `split`, `wrap` (shrink-wrapping), `tail`, `dupret`, `layout`, `align`, `cold`, `early` (clean-up before inlining) |
| `MAGNESIUM_INLINE_LOG=1` | lists every function's size after clean-up and its number of call sites |

When a program behaves differently with and without optimization, bisecting with `MAGNESIUM_NO` usually names the guilty pass in a few runs; `--no-inline` and `-g` take inlining out of the picture.

## Testing

| Command | What it checks |
| --- | --- |
| `make test` (`tests/run.sh`) | Every `tests/cases/*.mg` is built normally and with `-g` (no inlining, no tail calls); both must print exactly `tests/cases/<name>.out` (stdout and stderr, then a line `exit code: N`). Every `tests/errors/*.mg` must be rejected with the message in its first line (`// error: text`). `LINUX=1` also cross-compiles the cases and runs them in an `alpine` Docker container. `UPDATE=1` re-records the expected outputs (check the diff before committing it). |
| `tests/check_encoder.sh` | For every test case, example and benchmark, for both targets: the `--strict-asm` listing, assembled by NASM, must give exactly the bytes the compiler produced (`MAGNESIUM_DUMP_TEXT`). This checks every instruction encoding against an independent assembler. Skipped if `nasm` is not installed. |
| `tests/check_tools.sh` | Builds a test program in several ways and checks that nm, otool, objdump, radare2, dwarfdump and lldb find functions, globals, sections, strings, cross-references and source lines; `LINUX=1` adds readelf, GNU objdump and gdb in Docker. Tools that are not installed are skipped. |
| `tests/check_bounds.sh` | `--unchecked` and `--no-std` behaviour of bounds checks and `assert`, which `run.sh` cannot express (`LINUX=1` for Linux too). |
| `tests/check_docs.sh` | Compiles and runs every complete program in `docs/` and the README and compares its output with the documentation; checks links between documents. |
| `tests/check_mgdis.sh` | The disassembler `apps/mgdis`, written in Magnesium, must decode every program's code exactly as the compiler's listing says (and agree with llvm-objdump). |
| `tests/check_asm_forms.sh` | Every instruction form the inline assemblers accept, with many operand combinations: NASM (x86-64) and clang (AArch64) must turn both the listing and the text as written into exactly the compiler's bytes. |
| `tests/check_layout.sh` | `tests/cases/layout.mg` (unions, packed structs, `align(N)`) must print exactly what `tests/ref/layout.c`, the same types in C, prints when compiled by clang. |
| `tests/check_volatile.sh` | In the optimized IR of small functions, volatile accesses and asm blocks are neither removed, merged, forwarded nor moved out of loops (and plain accesses are, as a control), on both targets. |
| `tests/check_mgfmt.sh` | The formatter `apps/mgfmt` must accept every `.mg` file, be stable, keep tokens and comments, and the formatted programs must compile to byte-identical executables. |
| `make check` | `make test`, then all of the scripts above. |
| `tests/check_refactor_identity.sh REF` | For changes to the back end that must not change the generated code: every test case, example, benchmark and app, for both systems, with and without `-g` (`FLAGS_EXTRA=1` adds `--no-inline`, `--unchecked`, `--strip`, `--no-std` and the `asm` listings), must give exactly the bytes that the reference compiler `REF` gives. |
| `make fuzz` (`tools/fuzz/mgfuzz.py`) | Generates random programs in Magnesium and in equivalent C and checks that every Magnesium build (default, `-g`, `--no-inline`) prints what the C program compiled by clang prints. |
| `tools/fuzz/vecfuzz.py` | Random loops of the kinds the vectorizer handles (and near misses), with random lengths, starts and overlapping arguments; each program must print the same with and without `--no-vectorize`. `--docker --arch aarch64` runs the pair under qemu. |
| `make bench` (`bench/run.py`) | Builds each of the 20 benchmarks in `bench/` from Magnesium and from equivalent C at `-O0`, `-O1` and `-O2`, checks the outputs agree, and reports the best of five CPU times. `MGCOMPARE=--no-vectorize` adds a column for a second Magnesium build, timed in alternation with the first; `MGFLAGS` and `ONLY` pass options and pick benchmarks. |

The code-generator tests (`backend.mg`, `calls.mg`, `constdiv.mg`, the four `opt_*.mg` and the five `vec_*.mg`, whose C versions are in `tests/ref/`) were checked value by value against equivalent C programs; they target register pressure, calling-convention corners, division by constants, memory forwarding and aliasing, loop transformations, if-conversion and jump tables, and frames and tail calls. The `bounds_fail_*.mg` cases each make one check fail, including several written to catch the check elimination applying where it must not. Running every case with and without `-g` doubles as a test of the inliner and of tail calls.

## Where to start when changing things

- **A new operator or statement**: the token in `lex.c` and `magnesium.h`, syntax in `parse.c`, meaning in `gen.c`; add a case in `tests/cases/` and the errors it can produce in `tests/errors/`; document it in `docs/language.md`.
- **A new built-in function**: `gen_builtin()` in `gen.c`. If it needs a new IR opcode, add it to `enum Op`, to `is_pure()`, `ins_uses()`, `writes_memory()` and `can_hoist()` in `opt.c` as appropriate, and to `clobbers()` and `gen_ins()` of every target (`x86_64.c`, `aarch64.c`); an opcode a target cannot handle needs a `TF_*` bit so the optimizer never creates it for that target.
- **A new optimization**: add it to `optimize()` with an `opt_off("name")` switch, so it can be bisected with `MAGNESIUM_NO`, and a stress case with a C reference in `tests/ref/`; run `make fuzz` for a while.
- **A new instruction**: an `x_*` function in `x64.c` that emits both the bytes and the listing line; `tests/check_encoder.sh` will tell you if they disagree, and `apps/mgdis` must learn to decode it (`tests/check_mgdis.sh`).
- **A new inline-assembly instruction**: an entry in the mnemonic table of `x64asm.c` or `a64asm.c` (with NASM's or clang's choice of form), its forms in `tests/asm_forms.py` (then `tests/check_asm_forms.sh` compares them with the reference assembler), and `python3 tests/asm_forms.py program tests/cases/asm_forms.mg` to put it in the test program that the listing and mgdis checks go over; document it in `docs/language.md`.
- **A runtime or library function**: Magnesium code in `lib/std/`; remember the [single namespace](language.md#one-global-namespace).
- **Another architecture**: a new `struct Target` (like `x86_64.c`) with its own encoder (like `x64.c`), registered in `target_select()` and `--arch`; see [Targets](#targets-targeth). `gen.c`, `opt.c`, `regalloc.c`, `exe.c` and `dwarf.c` take everything machine-specific from the target. Check with `tests/check_refactor_identity.sh` that x86-64 output did not change.
- **Another output format**: `exe.c` is self-contained.

See also [CONTRIBUTING.md](../CONTRIBUTING.md) for the build, the test workflow and code style.
