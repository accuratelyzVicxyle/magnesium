#!/bin/sh
# Cross-check the instruction encoder against NASM: for every test case, the
# compiler's own assembly listing must reassemble to exactly the bytes it emitted.
cd "$(dirname "$0")/.." || exit 1
command -v nasm >/dev/null || { echo "nasm not installed; skipping"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
for target in macos linux; do
    for f in tests/cases/*.mg examples/*.mg bench/*.mg; do
        [ -f "$f" ] || continue
        ./magnesium asm --strict-asm --target $target "$f" >"$tmp/a.asm" || { fail=1; continue; }
        MAGNESIUM_DUMP_TEXT="$tmp/ours.bin" ./magnesium build --target $target "$f" -o "$tmp/exe" || { fail=1; continue; }
        if ! nasm -f bin "$tmp/a.asm" -o "$tmp/nasm.bin" 2>"$tmp/err"; then
            echo "FAIL $f ($target): nasm rejected the listing"; head -3 "$tmp/err"; fail=1
        elif ! cmp -s "$tmp/ours.bin" "$tmp/nasm.bin"; then
            echo "FAIL $f ($target): bytes differ ($(cmp "$tmp/ours.bin" "$tmp/nasm.bin" 2>&1 | head -1))"; fail=1
        else
            echo "ok   $f ($target): $(wc -c <"$tmp/ours.bin" | tr -d ' ') bytes of code identical"
        fi
    done
done
exit $fail
