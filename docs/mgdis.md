# mgdis

An x86-64 disassembler and binary inspector, written entirely in Magnesium.
It reads the executables the Magnesium compiler writes (ELF64 for Linux,
Mach-O for macOS) and, more generally, any x86-64 ELF64 or 64-bit Mach-O file,
and prints an objdump-style listing.

The source is in `apps/mgdis/` (about 4,150 lines of Magnesium). It uses
nothing but the language and `std/core` and `std/fs`: the file parsers, the
instruction decoder and the DWARF line-table reader are all written here.

## Building and running

```sh
./magnesium build apps/mgdis/mgdis.mg -o mgdis      # native
./magnesium build --target linux apps/mgdis/mgdis.mg -o mgdis-linux

./mgdis prog              # disassemble the code, with function labels
./mgdis -h prog           # format, entry point, load commands, segments, sections
./mgdis -s prog           # symbol table, sorted by address
./mgdis -x prog           # hex dump of every section stored in the file
./mgdis -x -j .rodata prog   # ... of one section
./mgdis -f main prog      # disassemble one function
./mgdis -l prog           # disassemble with source file:line (programs built with -g)
./mgdis -a prog           # headers, symbols and disassembly together
```

| Option | Effect |
| --- | --- |
| (none), `-d` | Disassemble every section that holds code |
| `-h` | File header (format, entry point, what debug information is present), Mach-O load commands, segments, sections |
| `-s` | Symbol table: address, size, type, section, name |
| `-x` | Hex dump of section contents (all sections with bytes in the file, or the `-j` one) |
| `-a` | `-h -s -d` |
| `-l` | Print `; file:line` above the instructions that came from that line (reads DWARF `.debug_line`) |
| `-j SECTION` | Restrict `-d` and `-x` to one section; `-d -j .rodata` disassembles a section that is not marked as code |
| `-f FUNCTION` | Disassemble one function. On macOS the leading underscore may be left out: `-f main` |
| `--no-bytes` | Leave out the instruction bytes column |
| `--stats` | Print totals on stderr: instructions, bytes, undecodable bytes, data in code |
| `--help` | Usage |

Exit status: 0 on success, 1 if the file cannot be read or is not a usable
ELF/Mach-O file (with a message on stderr starting `mgdis:`), 2 for a usage error.

## What the output looks like

```
$ mgdis -l -f Shape.area shapes
shapes:     file format elf64-x86-64

00000000004009dc <Shape.area>:
; examples/shapes.mg:16
  4009dc:  83 3f 00                       cmp     dword ptr [rdi], 0x0
  4009df:  0f 85 15 00 00 00              jne     0x4009fa <Shape.area+0x1e>
  4009e5:  f2 0f 10 4f 08                 movsd   xmm1, qword ptr [rdi+0x8]
  4009ea:  0f 28 c1                       movaps  xmm0, xmm1
  4009ed:  f2 0f 59 05 bb 02 00 00        mulsd   xmm0, qword ptr [rip+0x2bb]     # 0x400cb0 (3.141593)
  4009f5:  f2 0f 59 c1                    mulsd   xmm0, xmm1
  4009f9:  c3                             ret
; examples/shapes.mg:17
  4009fa:  f2 0f 10 47 08                 movsd   xmm0, qword ptr [rdi+0x8]
  4009ff:  f2 0f 59 47 10                 mulsd   xmm0, qword ptr [rdi+0x10]
  400a04:  c3                             ret
```

- Intel syntax, lower case. Memory operands always carry their size
  (`byte ptr`, `word ptr`, `dword ptr`, `qword ptr`, `xmmword ptr`), except
  for `lea`, which has none.
- Numbers are hexadecimal with `0x`; shift and rotate counts are decimal.
  Immediates that are sign-extended print signed (`cmp rax, -0x1000`) except
  for `and`/`or`/`xor`/`test`, where a bit mask reads better unsigned
  (`and rsp, 0xfffffffffffffff0`).
- Branch and call targets are absolute addresses followed by the symbol they
  fall in: `call 0x4006e0 <main>`, `jne 0x4009fa <Shape.area+0x1e>`.
- RIP-relative operands are followed by `# address` and what is there:
  `<symbol+offset>` when a symbol covers the address; the quoted text when a
  `lea` points at a string literal (`# 0x4017aa "panic: "`); the value when a
  scalar floating-point instruction reads a constant (`# 0x400cb0 (3.141593)`).
- A function label is printed at every symbol in the code section, and
  decoding restarts there. Bytes that are not an instruction print as
  `(bad)`, one byte at a time, until the next instruction or symbol.
- The padding the compiler puts in front of loops and functions prints as
  what it is, one multi-byte `nop` per line (`nop dword ptr [rax+rax]`).
- On macOS symbol names appear as they are stored, with the leading
  underscore (`_main`); the entry stub is `start`.

## File formats

**ELF64** (little-endian): program headers become the segment list, section
headers the section list, `.symtab` the symbols (`.dynsym` if there is no
`.symtab`). Executables with no section table at all, which is what
`magnesium build --strip` writes, are still disassembled: mgdis takes the
executable segment from the entry point on (and says so; the constants that
follow the code decode as junk).

**Mach-O 64-bit**: `LC_SEGMENT_64` commands give segments and sections,
`LC_SYMTAB` the symbols, `LC_UNIXTHREAD` or `LC_MAIN` the entry point.
`LC_FUNCTION_STARTS` gives function boundaries, so functions without a symbol
are labelled `func_<address>`. `LC_DATA_IN_CODE` marks jump tables inside code,
which print as `.long`/`.word`/`.byte` instead of nonsense instructions. For
dynamically linked files, the indirect symbol table names import stubs and
their pointers (`_printf$stub`, `_printf$ptr`). Universal (fat) files are
accepted; the x86-64 slice is shown.

**Jump tables.** The Magnesium compiler turns a dense `match` into an
indirect jump through a table of code addresses:

```
  400861:  4c 8d 1d 88 03 00 00           lea     r11, [rip+0x388]                # 0x400bf0
  400868:  43 ff 24 d3                    jmp     qword ptr [r11+r10*8]
```

The table itself is data and the compiler keeps it out of the code: it sits
with the other constants (`.rodata` on ELF, `__TEXT,__const` on Mach-O), so
it never disturbs the disassembly. `mgdis -x -j .rodata prog` shows its
bytes. mgdis does not follow the table to label the targets. (Compilers that
do put jump tables between functions mark them with `LC_DATA_IN_CODE` on
Mach-O; see above.)

**Unwind tables.** Every executable the compiler writes without `--strip`
carries call-frame information (`.debug_frame`, or `__DWARF,__debug_frame`),
and `-g` adds `.debug_abbrev`, `.debug_info` and `.debug_line`. `-h` lists
these sections and sums them up in its `debug info:` line (`unwind tables`,
or `DWARF, source lines, unwind tables` for a `-g` build). mgdis reads the
line table (for `-l`); it does not decode the unwind tables or
`.debug_info`, but `-x -j .debug_frame` dumps them.

**No symbols at all?** Every target of a direct `call` is named
`sub_<address>` and the entry point `entry`, so a stripped file still has
structure. These names are guesses and are marked as such in `-s`.

**Damaged files.** Every read of the file is bounds-checked. A truncated or
corrupted file produces an error message, or as much output as could be read
safely, never a crash or a read outside the file. `tests/check_mgdis.sh` runs
several thousand truncated and randomly corrupted files through every view.

## Instruction coverage

- All instructions the Magnesium compiler emits (`src/x64.c`), in all their
  addressing modes: integer and SSE2 scalar arithmetic with register, memory
  and immediate operands in every size, `cmovcc`, `setcc`, direct, indirect
  and tail-call jumps, the multi-byte NOPs used for alignment. This is
  verified exhaustively, see below.
- The complete one-byte opcode map of 64-bit mode; the two-byte (`0F`) map
  for general-purpose instructions (`cmovcc`, `setcc`, `bt*`, `bsf/bsr`,
  `popcnt/lzcnt/tzcnt`, `shld/shrd`, `cmpxchg`, `xadd`, `bswap`, `movbe`,
  `crc32`, `adcx/adox`, `rdtsc`, `cpuid`, `endbr64`, system instructions...).
- x87 floating point.
- MMX and SSE through SSE4.2, plus AES-NI, PCLMULQDQ and SHA.
- Prefixes: REX, operand size, address size, segment overrides, `lock`,
  `rep`/`repe`/`repne`.

Not decoded: VEX and EVEX encodings (AVX, AVX2, BMI, FMA, AVX-512). Their
length is still worked out, so they print as `(avx)` or `(avx512)` with the
right bytes and the code after them is read correctly (likewise AMD XOP:
`(xop)`). 3DNow! and other historical extensions are `(bad)`.

## How it is verified

```sh
tests/check_mgdis.sh            # about six minutes of CPU time
LINUX=1 tests/check_mgdis.sh    # also runs the Linux build of mgdis in Docker
ONLY="examples/hello.mg" tests/check_mgdis.sh   # just some programs
```

The compiler is the ground truth. `magnesium asm --strict-asm` prints exactly
the instructions it emitted, in order, in NASM syntax. For every program in
`tests/cases/`, `examples/`, `bench/` and `apps/` (including mgdis itself),
for both targets, built normally and with `-g`, the script builds the
executable, disassembles it with mgdis, and requires:

1. **Listing check.** The same number of instructions, and every instruction
   equal after normalization: mnemonic, registers, operand sizes, immediates,
   displacements, scales, branch targets, RIP-relative addresses, and the
   symbol printed for each target. The bytes mgdis prints must be exactly the
   code the compiler emitted, at contiguous addresses starting at the
   listing's `org`. The function labels must be the listing's, with the
   symbol-table names.
2. **objdump check.** llvm-objdump (`objdump -d -M intel`) must agree on every
   instruction boundary, on the bytes, and, after normalization, on the
   mnemonic, the operands and the symbol of every branch target.

It also checks `-h`, `-s`, `-x`, `-l` and `-f` on both formats (normal, `-g`
and `--strip` builds), compares `-l` against `objdump -dl` (the same
`file:line` must be in force at every instruction), patches invalid bytes
into a function and requires `(bad)` there and an unchanged listing from the
next symbol on, and runs the damaged-file tests. With `LINUX=1`, the Linux
build of mgdis runs in Docker on six binaries of both formats (mgdis itself
among them) and must print exactly what the native build prints.

At the time of writing that is 88 programs and 352 binaries; the run ends with

```
629794 instructions across 352 binaries: all match
629794 instructions across 352 binaries: boundaries, bytes and operands agree with objdump
```

The numbers grow with the test suite. When something does not match, the
script prints a `FAIL` line naming the program and a `MISMATCH` line with
both versions of the instruction, carries on with the remaining programs,
and ends with a `FAILED` summary and a non-zero exit status. A listing
construct the checker does not know is reported the same way (which line of
the checker gave up, and on what), not as a Python traceback.

### Normalization

The listing and mgdis print the same instruction differently. This is the
complete list of what the comparison ignores (it is implemented, and
documented again, in `apps/mgdis/check/compare.py`):

| Difference | How it is handled |
| --- | --- |
| Labels vs. addresses | A listing label's address is the address of the instruction that follows it, taken from mgdis's address column (itself required to be contiguous and to carry the compiler's exact bytes). `F_name`, `.Ln` and `D_n` operands thereby become absolute addresses and are compared with the targets mgdis computed from the instruction bytes. Data label addresses come from the listing's own `section .syms` table. |
| Number formatting | Listing: decimal; mgdis: hexadecimal; either may print a negative number or its two's complement. Immediates are compared modulo 2^(operand size), displacements as signed integers. |
| Memory operand sizes | NASM omits the size when a register implies it (`mov rdi, [rsp]`); mgdis always prints it. For the listing side the size is inferred from the mnemonic (`movsd` = 8 bytes, `movss` = 4, `movups` = 16, `lea` = none) or from the register operand, by rules written in the checker independently of mgdis, and then compared. |
| `short` / `near` | Not printed by mgdis; instead the instruction mgdis decoded must be 2 bytes long for `short` and 5 or 6 for `near`. |
| Alignment padding | The listing spells the multi-byte NOPs so that NASM reproduces their exact encoding (`nop dword [byte rax+0]`, `nop word [dword rax+rax+0]`, `o16 nop`). mgdis prints `nop dword ptr [rax]`, `nop word ptr [rax+rax]`, `nop`, which does not show how wide the zero displacement is. The checker has a table of the nine forms and requires both the text and the exact bytes of that NOP. |
| Symbol names | macOS symbols have a leading underscore, and the entry stub is `start`, not `_start`. The names for data operands are taken from the non-strict listing of the same program. |
| objdump only | `movabs` is `mov`; the implicit operands objdump prints for string instructions are dropped; `8*rcx` is `rcx*8`; llvm's explanatory comments are ignored; `lock`/`rep` printed on a line of their own are joined to their instruction. |

The checker was itself tested by mutation: 24 kinds of single edits to a
correct mgdis listing (a register, an immediate, a sign, a displacement, a
size keyword, a scale, a mnemonic, a branch target, a symbol name, a dropped
instruction or label, a changed byte, the operands of an indirect jump, the
size, operand, bytes or length of a padding NOP, ...) are each detected.

### Other binaries

`EXTRA="file ..." tests/check_mgdis.sh` compares mgdis with objdump on
arbitrary binaries and reports the agreement without failing. On binaries not
produced by Magnesium (clang-built Mach-O executables, Alpine's busybox, musl
libc, zlib, apk) mgdis and llvm-objdump agree on every instruction, except
where objdump stumbles over padding or data in the code section.

## Source layout

| File | Job |
| --- | --- |
| `mgdis.mg` | Command line, the `-h` `-s` `-x` views, the disassembly loop |
| `image.mg` | Bounds-checked file access; the format-independent tables of segments, sections and symbols; symbol lookup by address |
| `elf.mg` | ELF64 reader |
| `macho.mg` | Mach-O reader: segments, symbols, function starts, data-in-code, import stubs, universal files |
| `x86.mg` | The instruction decoder: bytes to mnemonic and operands |
| `fmt.mg` | Printing an instruction in Intel syntax, symbol/string/constant annotations |
| `lines.mg` | DWARF `.debug_line` reader for `-l` |
| `out.mg` | Column-aware output helpers |
| `check/compare.py` | The comparison logic used by `tests/check_mgdis.sh`, and its damaged-file and resynchronization tests |

## Limits

- x86-64 only. Other architectures are recognized (`-h`, `-s` and `-x` work)
  but not disassembled.
- ELF32, 32-bit Mach-O, big-endian files, PE and archives are rejected.
- No AVX/AVX-512 mnemonics (see above).
- Disassembly is a linear sweep that restarts at symbols. Data embedded in
  code is only recognized where Mach-O `LC_DATA_IN_CODE` marks it. Jump
  tables are not followed, and unwind tables are listed but not decoded.
- ELF PLT entries are not named, and relocatable objects (`.o`) are not
  relocated: their sections all start at address 0.
- `-l` reads DWARF line tables of versions 2 to 4 (what `magnesium -g`
  writes); DWARF 5 units are skipped.
- The whole file is read into memory.
