# AArch64 (ARM64)

Magnesium can compile for 64-bit ARM processors as well as for x86-64. The AArch64 back end turns the same optimized IR into AArch64 machine code with its own instruction encoder and writes the executable itself, like the x86-64 one: no assembler, no linker, no C library.

```sh
magnesium build --arch aarch64 --target linux prog.mg -o prog     # Linux on 64-bit ARM
magnesium build --arch aarch64 --target macos prog.mg -o prog     # Apple silicon (see below)
magnesium asm   --arch aarch64 --target linux prog.mg             # the generated assembly
```

| | Linux on AArch64 | macOS on Apple silicon |
| --- | --- | --- |
| Executable | static ELF, no dynamic loader | Mach-O loaded by dyld, linked to libSystem (nothing called from it), position-independent, ad-hoc signed |
| System calls | `svc #0`, number in x8 (the generic Linux table) | `svc #0x80`, number in x16 |
| Tested | the whole test suite, under emulation (below) | file structure and code signature only: **untested on Apple silicon hardware** |

## Running AArch64 programs on an x86-64 machine

Docker Desktop runs Linux ARM64 containers through QEMU user-mode emulation:

```sh
docker run --rm --platform linux/arm64 -v "$PWD":/w arm64v8/alpine:latest /w/prog
```

`ARCH=aarch64 ./tests/run.sh` builds every test case for Linux on AArch64, normally and with `-g`, and runs them all in one such container (`A64_IMAGE` chooses another image). Three more checks are specific to this back end:

| Command | Needs | What it checks |
| --- | --- | --- |
| `tests/check_a64_encoder.sh` | clang (any version with the AArch64 target) | every function of the encoder (`src/a64.c`) over all registers, edge immediates, all 5334 + 1302 logical-immediate patterns, every condition and the branch-range limits: the listing assembled by clang must give the same bytes (about 350,000 instructions) |
| `tests/check_a64_listing.sh` | clang | the `magnesium asm --arch aarch64` listing of every test, example and benchmark, with and without `-g`, reassembles to the bytes the compiler emitted (fields that refer to functions and data, which clang leaves to relocations, excepted) |
| `tests/check_asm_forms.sh` | clang, NASM | the AArch64 inline assembler (`src/a64asm.c`, see [Inline assembly](language.md#inline-assembly-asm)) over about 3,000 instructions of every form it accepts: clang must assemble both its listing and the text as written (with `-march=armv8.1-a`, for the atomics and CRC32) into the same bytes. `check_a64_listing.sh` uses `-march=armv8.1-a` too, since a test's listing may contain them |
| `tests/check_a64_fuzz.sh [COUNT [SEED]]` | Docker (linux/arm64), python3 | differential testing: random programs from `tools/fuzz/mgfuzz.py` built for x86-64 (run natively) and for AArch64 (run under emulation) must print the same output and exit the same way |

## Conventions

These are Magnesium's own (only Magnesium code is ever called), close to the AAPCS64 standard:

| | |
| --- | --- |
| integer arguments | x0-x7, then 8-byte stack words; result in x0 |
| float arguments | v0-v7 (s or d), then the stack; result in v0 |
| preserved by calls | x19-x28, d8-d15 (and x29, x30, sp) |
| scratch registers of the code generator | x8, x16, x17, v30, v31 (never hold a variable) |
| never used | x18 (reserved by Apple's platform ABI) |

A function that calls others saves x29 and x30 as a frame record (x29 points to it, so debuggers and profilers can walk the stack); callee-saved registers are saved in pairs with `stp`. Frames are addressed from sp, which stays 16-byte aligned: outgoing stack arguments at the bottom, then the stack slots (smallest first, so that spill slots stay within the reach of `ldr`/`str` immediates), then the saved registers. Unwind tables (`.debug_frame`) describe every function, and `-g` adds line tables, as on x86-64.

### What the code generator does differently from x86-64

- **Division.** `sdiv` and `udiv` do not trap, but the language says that integer division by zero, and the minimum value divided by -1, end the program with `SIGFPE` (exit status 136 in a shell). The back end tests for both before every division and calls a small routine after the entry stub (`rt_sigfpe`) that sends the process `SIGFPE`.
- **Float to integer conversion.** `fcvtzs` saturates and gives 0 for NaN; out-of-range conversions are unspecified in the language, but the compiler folds constant conversions the way x86-64 computes them (`0x8000000000000000`), and the AArch64 code produces the same values, so the result does not depend on the processor or on whether the operand was a constant.
- **Memory operands.** AArch64 is a load/store architecture: the optimizer does not fold loads into arithmetic (`TF_LOAD_OPERAND`) or form read-modify-write instructions (`TF_RMW`) for it. Addresses `[base + index*scale + disp]` become one addressing mode when the hardware has it, otherwise a short computation in the scratch registers.
- **Constants** are built with `movz`/`movn`/`movk` (or one `orr` with a logical immediate); float constants with `fmov` when they fit its 8-bit form, otherwise from integer registers or the read-only data.
- **Vectors.** The vectorizer ([internals](internals.md#the-vectorizer-vectorizec)) emits NEON code: `ldr`/`str q` with a register index, `add`/`sub`/`mul`/`and`/`orr`/`eor`, `shl`/`ushr`/`sshr`, `smin`/`umin`/`smax`/`umax` and `fadd`/`fsub`/`fmul`/`fdiv`/`fsqrt` on `.16b .8h .4s .2d`, `dup` for invariants, and `addv`/`addp`/`umaxv`/... (or `ext` and a final fold in a general register) for reductions. There is no `mul .2d` and no `smin .2d`, so 64-bit multiplies and min/max stay scalar. A vector never lives in `v8`-`v15`: only their low halves (`d8`-`d15`) are saved across calls.
- **Comparisons with zero** become `cbz`/`cbnz`; if-conversion uses `csel`, and float conditions map onto flags that are false for NaN (`mi`, `ls`, `gt`, `ge`), so selects on float `==` and `!=` are allowed too.
- **Unaligned accesses.** Fields of `packed` structs are loaded and stored with ordinary `ldr`/`str` (or `ldur`/`stur` for offsets the scaled form cannot hold), which accept any alignment for normal memory on Linux and macOS. Exclusive and atomic instructions do require alignment: they only appear in inline assembly, where that is the programmer's business.
- **Inline assembly** ([reference](language.md#inline-assembly-asm)) is GNU syntax, assembled by `src/a64asm.c` with the same encoder functions. `x18`, `x29` and `sp` cannot be operands or clobbers; clobbering `x30` makes the function save the link register in its frame record; the scratch registers `x8`, `x16`, `x17`, `v30`, `v31` may be used freely as fixed operands and clobbers. A system call takes the number in `x8` and `svc #0` on Linux, in `x16` and `svc #0x80` on macOS (where an error sets the carry flag): see the `raw_write` example in `tests/cases/asm_basic.mg`. The LSE atomics (`ldadd`, `swp`, `cas`, ...) and CRC32 need an ARMv8.1 processor (every Apple processor and most current ARM servers; not the Raspberry Pi 3 and 4).

### Executables

On Linux the ELF file has the same layout as on x86-64, with segments aligned to 64 KiB, so that kernels configured with 16 KiB or 64 KiB pages can load it.

macOS on Apple silicon does not run static executables: the kernel only accepts arm64 executables that are loaded by dyld (`bsd/kern/mach_loader.c` in Apple's xnu sources), dyld refuses executables that link no library at all, and every page of code must be signed. So an AArch64 Mach-O file from Magnesium has a 4 GiB `__PAGEZERO`, 16 KiB pages, `LC_LOAD_DYLINKER` and `LC_MAIN` (dyld calls the entry stub with argc and argv in x0 and x1), a dependency on `/usr/lib/libSystem.B.dylib`, rebase information for every address stored in data (jump tables, function pointers in globals), and an ad-hoc code signature with SHA-256 hashes of every 4 KiB page, which `codesign -v` accepts. The program itself still calls nothing in libSystem: it makes its own system calls. This is a real change from the x86-64 macOS executables, which need no other file at all; Go made the same move on Apple silicon. Such executables have **not been run on Apple silicon hardware**; the sources of every requirement are listed below.

## Limitations

- A single function larger than 1 MiB of code cannot be compiled (conditional branches reach ±1 MiB); the compiler stops with an error rather than producing a wrong branch.
- The heap allocator takes the kernel's page size when it starts (`AT_PAGESZ` on Linux; 16 KiB for arm64 programs on macOS) and makes every request to the kernel whole pages of it, guard pages included ([Page sizes](heap.md#page-sizes)). Pages of 16 KiB (Apple silicon, Raspberry Pi 5) and 64 KiB (some ARM servers) have been tested only by simulating them on kernels with 4 KiB pages, natively and on AArch64 under QEMU, not on such a kernel.

## Sources

What the platforms require was read in their sources and headers, not guessed:

- xnu (`apple-oss-distributions/xnu`): `bsd/kern/mach_loader.c` (static executables are only allowed for x86-64; arm64 requires `MH_PIE` and a 4 GiB hard page zero), `bsd/dev/arm/systemcalls.c` and `osfmk/arm64/proc_reg.h` (the system call number is in x16; an error sets the carry flag and puts the positive errno in x0), `osfmk/mach/arm/syscall_sw.h` (Mach traps use negative numbers).
- dyld (`apple-oss-distributions/dyld`): `common/MachOAnalyzer.cpp` ("missing LC_LOAD_DYLIB (must link with at least libSystem.dylib)").
- What ld64 itself produces for an arm64 program, inspected with `otool -l` and `codesign -dvvv` (one CodeDirectory, version 0x20400, flags adhoc and linker-signed, SHA-256, 4 KiB pages).
- Apple's macOS 11 release notes: on Apple silicon every executable must be signed, and an ad-hoc signature is enough (documentation; not verified on hardware).
- Linux: `include/uapi/asm-generic/unistd.h` (the system call numbers of arm64), `include/uapi/asm-generic/stat.h` (`struct stat`, 128 bytes), `arch/arm64/include/uapi/asm/fcntl.h` (`O_DIRECTORY` is 0x4000 on arm64), `arch/arm64/include/uapi/asm/signal.h`.
- The Arm Architecture Reference Manual (DDI 0487) for the instruction encodings, cross-checked against clang as described above.
