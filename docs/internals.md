# How the compiler works

This document is for people who want to read or change the compiler. It follows a program through `src/` from source text to executable file and names the functions that do each step, so you can open the file next to it. Everything here describes the code as it is in version 0.2.0; when they disagree, the code wins (and this page has a bug).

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
- [Instruction selection](#instruction-selection)
- [The calling convention](#the-calling-convention)
- [Instruction encoding](#instruction-encoding-x64c)
- [Writing the executable](#writing-the-executable-exec)
- [Symbols](#symbols)
- [Debug information](#debug-information-dwarfc)
- [How a program starts, and why there is no libc](#how-a-program-starts-and-why-there-is-no-libc)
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
                            if-conversion, x86 forms, graph-colouring register
                            allocation, layout, instruction selection straight into
                            machine code (x64.c) and unwind notes
          ──write_executable()──> layout, relocation, Mach-O or ELF file with symbols,
                            unwind tables and (with -g) line tables
```

| File | Lines | Job |
| --- | ---: | --- |
| `magnesium.h` | ~450 | Every shared data structure: tokens, AST, IR, module, debug rows, unwind notes |
| `util.c` | ~170 | Diagnostics (`error_at` prints the source line with a caret), allocation, `StrBuf`, a string hash map |
| `lex.c` | ~260 | Source text to tokens |
| `parse.c` | ~650 | Recursive-descent parser, `import` resolution, the nesting limit |
| `gen.c` | ~3320 | Type checking, constant evaluation, slices, bounds checks and their elimination, lowering to IR |
| `back.c` | ~4890 | Whole-program analysis, inlining, the optimizer, register allocation, instruction selection, the entry stub |
| `x64.c`, `x64.h` | ~890 | x86-64 instruction encoder and the assembly listing |
| `dwarf.c` | ~220 | DWARF 4 line tables and function entries for `-g`, unwind tables for every executable |
| `exe.c` | ~410 | Mach-O and ELF writer, symbol tables |
| `main.c` | ~200 | Command line, library lookup, `run` |

About 11,500 lines in all. The compiler is a single pass per stage with global state: each stage reads the previous stage's output from globals (`g_mod`, `g_code`, ...) and nothing is freed (`xalloc` never frees; the process is short-lived). It needs only the C11 standard library and POSIX.

## The driver (`main.c`)

`main()` parses the command line, then:

1. `find_lib_dir()` locates the standard library: `$MAGNESIUM_LIB`, or the first of `lib/`, `../lib/magnesium/`, `../lib/` next to the real path of the compiler executable that has a `std/` subdirectory.
2. `parse_file()` reads `std/core.mg` (unless `--no-std`), then the input file; imports are followed recursively.
3. `gen_module()` type-checks and builds the IR.
4. `backend_run()` produces machine code (and, for `asm`, the listing in `g_asm`).
5. `write_executable()` writes the file. For `run`, the executable goes to a fresh directory under `$TMPDIR`, is started with `fork`/`execv` with the remaining arguments, and is deleted afterwards; the compiler exits with the program's status, or 128 + signal number if it was killed.

`--unchecked` sets `g_unchecked`, which makes `gen.c` emit no run-time bounds checks. Besides the documented options there are two for testing: `--no-inline` (keep every call; `-g` implies it) and `--strict-asm` (an `asm` listing that NASM can reassemble; see [Testing](#testing)). The environment variable `MAGNESIUM_DUMP_TEXT=file` makes `write_executable` also dump the raw code bytes; the back end reads a few more ([Debugging the back end](#debugging-the-back-end)).

## Lexer and parser (`lex.c`, `parse.c`)

`lex()` turns a whole file into an array of `Token`s in one go. Keywords are recognized after an identifier is scanned; punctuation is matched longest-first from a table. Literal values are decoded here: `Token.ival` for integers and characters, `fval` for floats, and `str`/`slen` for the decoded bytes of strings.

The parser is recursive descent over that array with one token of lookahead (two or three in the few places that need it, through `peek2()`). It builds the AST types declared in `magnesium.h`: `Decl` (functions, structs, enums, constants, globals), `Stmt` and `Expr`, plus `TypeExpr` for types as written. Binary operators use precedence climbing (`parse_binary()` with `binprec()`); `as` sits between unary and binary operators (`parse_cast()`).

Details:

- **Slices, ranges and aliases.** `[]T` is a `TE_SLICE` type. In `a[...]`, a `..` turns the index expression into an `E_SLICE` with optional ends (`a[lo..hi]`, `a[lo..]`, `a[..hi]`, `a[..]`). A `for` header is a range when `..` or `..=` (the token `T_DOTDOTEQ`, `Stmt.incl`) follows the first expression, and a for-each otherwise. `type Name = T;` becomes a `D_ALIAS` declaration; `type` is recognized only at the start of a top-level declaration followed by a name, so it stays usable as an identifier.
- **Nesting limit.** The later stages walk the tree recursively, so `enter()` counts the parser's own recursion and `fin()` records each expression's height; beyond `MAX_NESTING` (1500) levels the parser stops with "code is nested too deeply" or "expression is too deep or too long" instead of letting a later stage overflow the C stack.
- **Struct literals and blocks.** `Name {` could start a struct literal or a block. The parser treats it as a struct literal only when it is followed by `}` or by `ident :`, and never while the flag `no_struct_lit` is set, which `parse_header_expr()` sets for the conditions of `if`, `while`, `match` and `for`. Parentheses, brackets and call arguments clear the flag again. A struct literal written in a header anyway gets a specific error that suggests the parentheses.
- **Imports** are handled during parsing: `parse_file()` resolves the path (`resolve_import()`), skips files already seen (keyed by `realpath`), and parses the imported file into the same `Program`, so all declarations end up in one flat list.

## Type checking and IR generation (`gen.c`)

`gen_module()` works in phases over the flat declaration list, which is why declarations can appear in any order:

1. register struct, enum, alias and constant names (`check_free_name()` enforces the single namespace), then resolve the aliases (`resolve_alias()`, which rejects cycles);
2. assign enum member values;
3. lay out structs (`type_size()`, which also detects a struct containing itself, a layout that depends on its own size, and objects of 2 GiB or more);
4. build function signatures (`declare_fn()`, which also checks `main`'s signature and that a method's receiver is a struct);
5. lay out global variables and evaluate their initializers into bytes (`const_init()`, with the same typed constant folding as code), recording pointers stored in data as `DataReloc`s;
6. compile every function body (`gen_fn()`).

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

String literals become read-only data symbols (`str_sym()`, which shares identical strings); float constants are pooled the same way in the backend (`fconst()`).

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

Vregs have a class (`CLS_GP` or `CLS_XMM`) and carry the register allocator's fields (`start`/`end` interval, `reg`, `spill_slot`, hints, forbidden registers, spill weight). Stack `Slot`s have a size and alignment; their offsets from `rsp` are assigned when the frame is laid out.

`MAGNESIUM_DUMP_IR=<function>` prints a function's IR after each stage of the back end (see [Debugging the back end](#debugging-the-back-end)); `magnesium asm` shows the final result.

The back end also adds two condition codes, `CC_TZ` and `CC_TNZ` (`(a & b) == 0` and `!= 0`, for `test`), a `cold` flag on blocks, and per-function fields for inlining (`inline_size`, `inline_leaf`), the never-returns analysis (`noreturn`) and the unwind notes (`cfi_first`, `cfi_count`). The front end leaves all of them zero.

## Optimizations

`backend_run()` in `back.c` works on the whole program first, then on each function (`optimize()`, `gen_func()`).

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
6. **x86 forms**, which only the code generator understands: read-modify-write instructions (`form_rmw()`: `add [m], r` at any width), `test` for `x & m == 0` (`form_tests()`), loads folded into the instruction that uses them even when not adjacent, and narrow memory operands compared with constants directly (`fold_loads()`, `narrow_compare()`); **jump tables** (`form_switches()`: a chain of four or more `== constant` tests on one value in a compact range, which is what `match` lowers to, becomes one range check and `jmp [table + i*8]`, the table in read-only data as absolute addresses); **constant sinking** (`sink_constants()`: a constant used once after a call is computed there, not kept across it).
7. **Cold code** (`mark_cold()`): a block from which every path ends in a call to a never-returning function, such as the tail of a bounds check, is marked cold.
8. **Parameter splitting** (`split_params()`): parameters get separate vregs in the call-free blocks at the start of a function, so an early `return` needs no callee-saved register.

**Alias analysis** (`may_alias()`, used by forwarding, dead stores and LICM) describes an address as root + offset + k × stride. Two accesses do not overlap when they are different globals or different locals, when one is a local whose address never leaves the function (`find_escapes()`) and the other goes through a pointer, or when they have the same root and offsets that cannot meet modulo the stride (`a[i].x` and `a[j].y`). This relies on two rules of the language, stated in the [reference](language.md#undefined-behaviour-and-traps): **an index or pointer offset stays inside the object it starts from, and address arithmetic does not wrap**; and reading a scalar declared `= undefined` before writing it gives an arbitrary value. Code that walks from one global into the next through an out-of-range index can therefore read a stale value. Memory forwarding has a work budget per function (`FM_BUDGET`) and stops when it is used up, which keeps very large functions fast.

Done earlier, in `gen.c`, while the IR is built: constant folding, folding of branches on constant conditions (so `if OS_MACOS` costs nothing), strength reduction of multiplication, division and remainder by constants, compare-and-branch fusion and rotated loops, bounds-check elimination, inline expansion of small struct copies into plain loads and stores.

What the optimizer does not do: no vectorization, no loop unrolling, no live-range splitting (other than for parameters), no `cmov` for float values, no binary search for sparse `match`, no interprocedural analysis beyond inlining and the never-returns analysis.

## Register allocation

`allocate()` is a graph-colouring allocator in the style of Chaitin and Briggs, run on the code after a final liveness analysis and dead-code pass (`liveness()`, `dead_code()`; the dead-code pass also removes values whose only reader is their own update).

- **Interference** comes from exact liveness: two vregs of the same class interfere when one is defined while the other is live (a copy does not make its destination interfere with its source). Instructions that destroy registers (calls and system calls destroy every caller-saved register and every XMM register; division destroys `rax` and `rdx`; variable shifts `rcx`; large block copies `rsi rdi rcx` or `rax rdi rcx`) add those registers to the forbidden set of every value live across them. Since liveness is exact, a call in a cold block that never returns clobbers only what is live there.
- **Coalescing.** Copies and two-address operands record affinities; conservative (Briggs) coalescing merges a pair when that cannot make the graph harder to colour, never ties a value that wants a particular register to one that can never have it, and never ties a value that could stay in a caller-saved register to one that has to survive a call.
- **Simplify and select.** Nodes certain to get a colour are removed first; when none is left, the one with the lowest spill cost is removed optimistically. The cost is the number of definitions and uses, each weighted by 8 to the power of its loop depth (1/64 in a cold block), divided by the node's degree plus one, and lower for a value that can simply be recomputed. Colours are then chosen in reverse order, preferring the register a value has been hinted to (arguments, results, `rax` for dividends, `rcx` for shift counts, the register of an affinity partner), then caller-saved registers, and among those one that no neighbour still to be coloured is waiting for. Callee-saved registers (`rbx rbp r12 r13 r14 r15`) are used only by values that really live across a call.
- **Spilling and rematerialization.** A value without a colour gets an 8-byte stack slot and is loaded into a scratch register at each use. Constants and fixed addresses without a colour are not spilled: they are recomputed at each use, and the allocation is repeated (`allow_remat`, at most twice).
- **Scratch registers.** `r10`, `r11`, `xmm14` and `xmm15` are never allocated; instruction selection uses them for spilled operands and temporary values. `rsp` is the stack pointer; `rbp` is an ordinary register (there is no frame pointer).

Afterwards `remove_noop_moves()` deletes copies between two vregs that ended up in the same place.

## Frames, tail calls and code layout

`gen_func()`, after allocation:

- **Block layout** (`layout_blocks()`): cold blocks go behind all other blocks of the function; blocks lying between the blocks of a loop without belonging to it move behind the loop; the head of each innermost loop is aligned to 16 bytes with multi-byte `nop`s.
- **Frame layout**: the callee-saved registers the function uses are pushed, then `rsp` is lowered by the frame size. The frame holds, from `rsp` up, the outgoing stack arguments of the largest call, then every stack slot at its alignment (capped at 16), padded so that `rsp` is 16-byte aligned at every call. Everything is addressed from `rsp`.
- **Shrink-wrapping**: the prologue is emitted where control first enters a block that needs the frame (`block_needs_frame()`: a call, a stack slot, or a callee-saved register), not necessarily at the function's entry. An early `return` before that point leaves without ever touching the stack (`fib` returns for `n < 2` frameless), and a cold block entered from frameless code sets up the frame itself.
- **Tail calls**: `return f(...)`, where the result is passed on untouched, all arguments are in registers and no local's address exists, tears down the frame and leaves with `jmp f`. Off with `-g`, since the caller's frame disappears from backtraces.
- **Unwind notes**: every push, pop and change of `rsp` is recorded (`cfi()`), for the `.debug_frame` tables (see [Debug information](#debug-information-dwarfc)).

## Instruction selection

`gen_ins()` translates one IR instruction at a time directly into machine code by calling the encoder. There is no separate machine IR. `OP_SELECT` becomes `cmp` and `cmov`, `OP_SWITCH` a range check and an indirect `jmp`, `OP_RMW` an ALU instruction with a memory destination. It knows the x86 two-operand forms: if the destination register is the same as the second operand, it swaps operands of commutative operations or computes in a scratch register; `add` of three distinct registers or of a register and an immediate becomes `lea`; multiplication by an immediate uses the three-operand `imul`; comparisons against 0 use `test`. Notable cases:

- **Branches** (`OP_BR`, `OP_FBR`) use `branch_to()`, which inverts the condition when the true target is the next block, so the common path falls through.
- **Float comparisons** use `ucomisd`/`ucomiss` with the operands ordered so only "above" conditions are needed, and check the parity flag for `==` and `!=` so NaN compares unequal.
- **Division** moves the dividend to `rax`, sign-extends with `cqo`/`cdq` (or clears `rdx`) and uses `idiv`/`div` of the right width.
- **Conversions** from `u64` to float and from float to `u64`, which x86 lacks, are expanded into short sequences (halving with rounding to odd, or subtracting 2^63).
- **Calls** store stack arguments first, then move register arguments into place as a parallel move (`parallel_move()` resolves cycles through `r11`/`xmm15`), then call. `OP_ENTRY` does the reverse at the start of a function.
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

There is no red zone use and no frame pointer chain. Backtraces come from the unwind tables (`.debug_frame`) that every non-stripped executable carries; there is no `.eh_frame`, since nothing unwinds the stack at run time.

System calls follow the kernel convention: number in `rax`, arguments in `rdi rsi rdx r10 r8 r9`, result in `rax`; `rcx` and `r11` are destroyed. On macOS, the kernel reports an error by setting the carry flag and returning a positive errno, so the compiler emits `jae` over a `neg rax` after every `syscall` to give `-errno` like Linux.

## Instruction encoding (`x64.c`)

Each `x_*` function appends one instruction's bytes to `g_code` and, when the listing is wanted (`x_listing`), one line of NASM-syntax assembly to `g_asm`. Because the listing is produced by the same call that produces the bytes, it cannot disagree with them.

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

Every compiled function and every global variable gets a symbol with its address; on ELF also its size and type (`STT_FUNC` or `STT_OBJECT`), all global, preceded by an `STT_FILE` symbol naming the source file. The entry stub is `_start` on ELF and `start` on Mach-O. On Mach-O every other name gets the platform's leading underscore (`_main`, `_Vec3.dot`). Methods keep their source name, `Type.method`, with the dot. String literals and float constants have no symbols. Inlined functions that no longer exist as functions have no symbol either; `-g` or `--no-inline` keeps them all.

## Debug information (`dwarf.c`)

Unless `--strip`, every executable carries **unwind tables**: `dwarf_frame_build()` writes a `.debug_frame` section (`__DWARF,__debug_frame` on Mach-O) with one CIE (on entry, the CFA is `rsp + 8` and the return address is at CFA - 8) and one FDE per function, built from the notes `gen_func()` recorded at every push, pop and `rsp` adjustment, including the shrink-wrapped paths. The entry stub's FDE marks the return address as undefined, the end of the stack. gdb and lldb use the tables to walk through frameless and shrink-wrapped functions, with or without `-g`.

With `-g`, `dwarf_build()` adds DWARF version 4 line information:

- `.debug_abbrev`: two abbreviations, compile unit and subprogram.
- `.debug_info`: one compile unit (producer `Magnesium 0.2.0`, language `DW_LANG_C99` because that is the closest language debuggers know, the main source file name, the working directory, the code range) with one `DW_TAG_subprogram` per compiled function: name, declaring file and line, address range.
- `.debug_line`: a line-number program built from the rows `note_line()` recorded during code generation, using only `set_address`, `set_file`, `advance_line`, `advance_pc`, `copy` and `end_sequence`. File names carry their own paths (no include directories).

Not described: variables, parameters and types. So debuggers can set breakpoints by line and function, step through lines and show backtraces, but cannot print variables by name. `-g` also implies `--no-inline` and turns tail calls off, so that every function in the source is a function in the binary and every caller appears in a backtrace.

## How a program starts, and why there is no libc

`backend_run()` emits a seven-instruction entry stub before all functions:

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

One instruction is optional. If reachable code uses the runtime's global `rt_entry_sp: *i64`, the stub begins with `mov [rip + rt_entry_sp], rsp`, so that the runtime can find the environment (`rt_entry_sp + argc + 2`); the heap reads its mode from `MG_HEAP` that way. `gen_module()` records the global's symbol (`Module.entry_sp_sym`, or -1 when there is no such global of that type), and `backend_run()` looks for a load or store of that symbol in the reachable functions after inlining. A program that never allocates does not use it, so its stub, and its executable, are exactly as before.

Nothing else is needed to run `main`: no dynamic loader resolves symbols, no C runtime initializes `stdio` or `malloc`, no thread-local storage is set up, no constructors run.

Everything a C program would get from libc, a Magnesium program gets from `lib/std/core.mg`, written in Magnesium on top of the `syscall` built-in: buffered output in an 8 KB array flushed with `write`, buffered input, the heap allocator ([Ribbon](heap.md): slabs, page runs in 4 MiB chunks and individually mapped huge blocks, all metadata out of line, with canaries, a quarantine and twelve kinds of bin), `exit`, `panic`, a few string functions, number formatting, and the handlers for failed bounds checks and assertions. The compiler itself only provides operations that are single instructions or need type information (`print` dispatches on argument types to the runtime's `print_*` functions). Because unreachable functions are not compiled, a program that does not print carries no printing code.

The price is that Magnesium programs cannot call C libraries, and on macOS they use the kernel's system-call interface directly, which Apple considers private and may change between releases (it is stable in practice; tested on macOS 12).

## Debugging the back end

`back.c` reads three environment variables. They are tools for working on the compiler, not part of the language, and are not listed by `--help`:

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
| `tests/check_docs.sh` | Compiles and runs every complete program in `docs/` and compares its output with the documentation; checks links between documents. |
| `tests/check_mgdis.sh` | The disassembler `apps/mgdis`, written in Magnesium, must decode every program's code exactly as the compiler's listing says (and agree with llvm-objdump). |
| `tests/check_mgfmt.sh` | The formatter `apps/mgfmt` must accept every `.mg` file, be stable, keep tokens and comments, and the formatted programs must compile to byte-identical executables. |
| `make check` | `make test`, then all of the scripts above. |
| `make fuzz` (`tools/fuzz/mgfuzz.py`) | Generates random programs in Magnesium and in equivalent C and checks that every Magnesium build (default, `-g`, `--no-inline`) prints what the C program compiled by clang prints. |
| `make bench` (`bench/run.py`) | Builds each of the 14 benchmarks in `bench/` from Magnesium and from equivalent C at `-O0`, `-O1` and `-O2`, checks the outputs agree, and reports the best of five CPU times. |

The code-generator tests (`backend.mg`, `calls.mg`, `constdiv.mg` and the four `opt_*.mg`, whose C versions are in `tests/ref/`) were checked value by value against equivalent C programs; they target register pressure, calling-convention corners, division by constants, memory forwarding and aliasing, loop transformations, if-conversion and jump tables, and frames and tail calls. The `bounds_fail_*.mg` cases each make one check fail, including several written to catch the check elimination applying where it must not. Running every case with and without `-g` doubles as a test of the inliner and of tail calls.

## Where to start when changing things

- **A new operator or statement**: the token in `lex.c` and `magnesium.h`, syntax in `parse.c`, meaning in `gen.c`; add a case in `tests/cases/` and the errors it can produce in `tests/errors/`; document it in `docs/language.md`.
- **A new built-in function**: `gen_builtin()` in `gen.c`. If it needs a new IR opcode, add it to `enum Op`, to `is_pure()`, `ins_uses()`, `writes_memory()`, `can_hoist()` and `clobbers()` in `back.c` as appropriate, and to `gen_ins()`.
- **A new optimization**: add it to `optimize()` with an `opt_off("name")` switch, so it can be bisected with `MAGNESIUM_NO`, and a stress case with a C reference in `tests/ref/`; run `make fuzz` for a while.
- **A new instruction**: an `x_*` function in `x64.c` that emits both the bytes and the listing line; `tests/check_encoder.sh` will tell you if they disagree, and `apps/mgdis` must learn to decode it (`tests/check_mgdis.sh`).
- **A runtime or library function**: Magnesium code in `lib/std/`; remember the [single namespace](language.md#one-global-namespace).
- **Another output format or architecture**: `exe.c` is self-contained; a new architecture would need a new `x64.c`/instruction selection, while `gen.c` and the IR passes are machine-independent apart from the register conventions in `back.c`.

See also [CONTRIBUTING.md](../CONTRIBUTING.md) for the build, the test workflow and code style.
