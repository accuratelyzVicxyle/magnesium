#!/bin/sh
# Cross-check the AArch64 back end's listing against its machine code: for every test,
# example and benchmark, `magnesium asm --arch aarch64` reassembled by clang must give
# the bytes the compiler emitted, except the fields of instructions that refer to
# functions and data (clang leaves those to relocations, the compiler patched them).
cd "$(dirname "$0")/.." || exit 1
AS_CC=${AS_CC:-clang}
command -v python3 >/dev/null || { echo "python3 not installed; skipping"; exit 0; }
printf '.text\nadd x0, x1, #1\n' >"${TMPDIR:-/tmp}/a64probe.$$.s"
if ! $AS_CC --target=aarch64-linux-gnu -c "${TMPDIR:-/tmp}/a64probe.$$.s" -o /dev/null 2>/dev/null; then
    rm -f "${TMPDIR:-/tmp}/a64probe.$$.s"; echo "$AS_CC cannot assemble AArch64; skipping"; exit 0
fi
rm -f "${TMPDIR:-/tmp}/a64probe.$$.s"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0 n=0 words=0
for f in ${FILES:-tests/cases/*.mg examples/*.mg bench/*.mg}; do
    [ -f "$f" ] || continue
    for g in "" -g; do
        ./magnesium asm --arch aarch64 --target linux $g "$f" >"$tmp/a.s" 2>"$tmp/err" || { echo "FAIL $f $g: asm"; head -2 "$tmp/err"; fail=1; continue; }
        MAGNESIUM_DUMP_TEXT="$tmp/ours.bin" ./magnesium build --arch aarch64 --target linux $g "$f" -o "$tmp/exe" || { fail=1; continue; }
        (echo ".text"; cat "$tmp/a.s") >"$tmp/b.s"
        # (-march=armv8.1-a: inline assembly may use its atomics and CRC32 instructions)
        if ! $AS_CC --target=aarch64-linux-gnu -march=armv8.1-a -c "$tmp/b.s" -o "$tmp/b.o" 2>"$tmp/err"; then
            echo "FAIL $f $g: clang rejected the listing"; grep error "$tmp/err" | head -3; fail=1; continue
        fi
        if r=$(python3 - "$tmp/b.o" "$tmp/ours.bin" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
ours = open(sys.argv[2], 'rb').read()
shoff, = struct.unpack_from('<Q', d, 0x28)
shentsize, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
secs = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + i * shentsize) for i in range(shnum)]
def name(s):
    o = secs[shstrndx][4] + s[0]
    return d[o:d.index(b'\0', o)].decode()
text = next(s for s in secs if name(s) == '.text')
theirs = d[text[4]:text[4] + text[5]]
skip = set()
for s in secs:
    if name(s) == '.rela.text':
        for i in range(s[5] // 24):
            off, = struct.unpack_from('<Q', d, s[4] + 24 * i)
            skip.add(off // 4)
if len(ours) != len(theirs):
    print("sizes differ: %d vs %d" % (len(ours), len(theirs))); sys.exit(1)
for i in range(0, len(ours), 4):
    if i // 4 in skip: continue
    if ours[i:i+4] != theirs[i:i+4]:
        print("word %d (offset 0x%x): ours %s clang %s" % (i // 4, i, ours[i:i+4][::-1].hex(), theirs[i:i+4][::-1].hex()))
        sys.exit(1)
print(len(ours) // 4)
PY
        ); then
            n=$((n + 1)); words=$((words + r))
        else
            echo "FAIL $f $g: $r"; fail=1
        fi
    done
done
echo "$n listings, $words instructions: reassembled bytes identical (relocated fields excluded)"
exit $fail
