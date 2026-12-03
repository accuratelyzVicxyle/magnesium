#!/bin/sh
# Cross-check the inline assemblers (src/x64asm.c, src/a64asm.c) against external assemblers:
# tests/asm_forms.py writes every instruction form the inline assemblers accept, with many
# registers, sizes, memory operands and immediates; tests/asm_forms_drv.c assembles them as asm
# blocks, as the compiler does. Then
#   x86-64:  NASM must turn the compiler's listing, and the input text itself, into exactly
#            the compiler's bytes (the input text without the jump block: NASM makes forward
#            jumps short where the compiler always uses the near form);
#   AArch64: clang (-march=armv8.1-a, for the LSE atomics and CRC32) must do the same.
# Either part is skipped when its assembler is not installed.
cd "$(dirname "$0")/.." || exit 1
CC=${CC:-cc}
AS_CC=${AS_CC:-clang}
command -v python3 >/dev/null || { echo "python3 not installed; skipping"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
$CC -std=c11 -O1 -Wall -Wextra -Wno-unused-parameter -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE -D_DEFAULT_SOURCE \
    -o "$tmp/drv" tests/asm_forms_drv.c src/asm.c src/x64asm.c src/a64asm.c src/x64.c src/a64.c src/util.c || exit 1

if command -v nasm >/dev/null; then
    python3 tests/asm_forms.py gen x86_64 "$tmp/x.in" || exit 1
    "$tmp/drv" x86_64 "$tmp/x.in" "$tmp/x" || { echo "FAIL x86-64: the inline assembler rejected a form"; exit 1; }
    if nasm -w-all -f bin "$tmp/x.s" -o "$tmp/x.nasm" 2>"$tmp/err"; then
        r=$(python3 tests/asm_forms.py cmp "$tmp/x.bin" "$tmp/x.nasm" "$tmp/x.map" "$tmp/x.in") || fail=1
        echo "x86-64 listing:    $r" | head -20
    else
        echo "FAIL x86-64: nasm rejected the listing"; head -3 "$tmp/err"; fail=1
    fi
    # the input text up to the first empty line (the jump block follows it)
    n=$(awk '/^$/{exit} {n++} END{print n}' "$tmp/x.in")
    (echo "bits 64"; head -n "$n" "$tmp/x.in") >"$tmp/xin.asm"
    awk -v n="$n" '$2 <= n' "$tmp/x.map" >"$tmp/x1.map"
    off=$(awk -v n="$n" '$2 > n {print $1; exit}' "$tmp/x.map")
    head -c "$off" "$tmp/x.bin" >"$tmp/x1.bin"
    if nasm -w-all -f bin "$tmp/xin.asm" -o "$tmp/xin.nasm" 2>"$tmp/err"; then
        r=$(python3 tests/asm_forms.py cmp "$tmp/x1.bin" "$tmp/xin.nasm" "$tmp/x1.map" "$tmp/x.in") || fail=1
        echo "x86-64 input text: $r" | head -20
    else
        echo "FAIL x86-64: nasm rejected the input text"; head -3 "$tmp/err"; fail=1
    fi
else
    echo "nasm not installed; skipping x86-64"
fi

printf '.text\nadd x0, x1, #1\n' >"$tmp/probe.s"
if $AS_CC --target=aarch64-linux-gnu -march=armv8.1-a -c "$tmp/probe.s" -o "$tmp/probe.o" 2>/dev/null; then
    python3 tests/asm_forms.py gen aarch64 "$tmp/a.in" || exit 1
    "$tmp/drv" aarch64 "$tmp/a.in" "$tmp/a" || { echo "FAIL AArch64: the inline assembler rejected a form"; exit 1; }
    for what in listing input; do
        if [ $what = listing ]; then cp "$tmp/a.s" "$tmp/t.s"; else (echo ".text"; cat "$tmp/a.in") >"$tmp/t.s"; fi
        if $AS_CC --target=aarch64-linux-gnu -march=armv8.1-a -c "$tmp/t.s" -o "$tmp/t.o" 2>"$tmp/err"; then
            python3 tests/asm_forms.py elftext "$tmp/t.o" "$tmp/t.text"
            r=$(python3 tests/asm_forms.py cmp "$tmp/a.bin" "$tmp/t.text" "$tmp/a.map" "$tmp/a.in") || fail=1
            echo "AArch64 $what: $r" | head -20
        else
            echo "FAIL AArch64: clang rejected the $what"; grep error "$tmp/err" | head -3; fail=1
        fi
    done
else
    echo "$AS_CC cannot assemble AArch64; skipping AArch64"
fi
exit $fail
