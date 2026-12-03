#!/bin/sh
# The layouts of unions, packed structs and aligned types are C's: tests/ref/layout.c declares the
# types of tests/cases/layout.mg with _Alignas and __attribute__((packed, aligned)); compiled with
# clang (or $CC) it must print exactly what the Magnesium program prints (tests/cases/layout.out).
cd "$(dirname "$0")/.." || exit 1
CC=${CC:-clang}
command -v "$CC" >/dev/null || { echo "$CC not installed; skipping"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
$CC -std=c11 -O1 -Wall -o "$tmp/layout" tests/ref/layout.c || exit 1
"$tmp/layout" >"$tmp/c.out" || exit 1
grep -v '^exit code: ' tests/cases/layout.out >"$tmp/mg.out"
if cmp -s "$tmp/c.out" "$tmp/mg.out"; then
    echo "ok   layout.mg: $(wc -l <"$tmp/mg.out" | tr -d ' ') lines identical to the C program"
else
    echo "FAIL layout.mg differs from the C program:"; diff "$tmp/c.out" "$tmp/mg.out" | head -10; exit 1
fi
