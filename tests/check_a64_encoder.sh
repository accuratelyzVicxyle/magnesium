#!/bin/sh
# Cross-check the AArch64 instruction encoder (src/a64.c) against clang's
# integrated assembler: tests/a64_encoder_gen.c calls every encoder function
# over a wide range of operands (all registers, edge immediates, every
# logical-immediate pattern, every condition, branch-range limits), writes the
# machine code and the listing; the listing assembled by clang must give
# exactly the same bytes.
cd "$(dirname "$0")/.." || exit 1
CC=${CC:-cc}
AS_CC=${AS_CC:-clang}
command -v python3 >/dev/null || { echo "python3 not installed; skipping"; exit 0; }
printf '.text\nadd x0, x1, #1\n' >"${TMPDIR:-/tmp}/a64probe.$$.s"
if ! $AS_CC --target=aarch64-linux-gnu -c "${TMPDIR:-/tmp}/a64probe.$$.s" -o /dev/null 2>/dev/null; then
    rm -f "${TMPDIR:-/tmp}/a64probe.$$.s"
    echo "$AS_CC cannot assemble AArch64 (--target=aarch64-linux-gnu); skipping"; exit 0
fi
rm -f "${TMPDIR:-/tmp}/a64probe.$$.s"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
$CC -std=c11 -O1 -Wall -Wextra -Wno-unused-parameter -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE -D_DEFAULT_SOURCE \
    -o "$tmp/gen" tests/a64_encoder_gen.c src/a64.c src/util.c || exit 1
"$tmp/gen" "$tmp/t" || { echo "FAIL: generator failed"; exit 1; }
$AS_CC --target=aarch64-linux-gnu -c "$tmp/t.s" -o "$tmp/t.o" 2>"$tmp/err" || {
    echo "FAIL: clang rejected the listing"; head -20 "$tmp/err"; exit 1; }
python3 - "$tmp/t.o" "$tmp/t.bin" "$tmp/t.s" "$tmp/t.map" <<'PY' || exit 1
import struct, sys
obj, binf, lst, mapf = sys.argv[1:5]
d = open(obj, 'rb').read()
shoff, = struct.unpack_from('<Q', d, 0x28)
shentsize, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
secs = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + i * shentsize) for i in range(shnum)]
strtab = secs[shstrndx]
def name(s):
    o = strtab[4] + s[0]
    return d[o:d.index(b'\0', o)].decode()
text = next(s for s in secs if name(s) == '.text')
theirs = d[text[4]:text[4] + text[5]]
ours = open(binf, 'rb').read()
lines = open(lst).read().split('\n')
where = [int(x) for x in open(mapf).read().split()]
bad = 0
for i in range(0, max(len(ours), len(theirs)), 4):
    a, b = ours[i:i + 4], theirs[i:i + 4]
    if a != b:
        bad += 1
        if bad <= 20:
            ln = where[i // 4] if i // 4 < len(where) else -1
            print("FAIL at word %d: ours %s clang %s   %s" % (i // 4, a[::-1].hex(), b[::-1].hex(), lines[ln].strip() if 0 <= ln < len(lines) else '?'))
if len(ours) != len(theirs):
    print("FAIL: sizes differ: ours %d bytes, clang %d bytes" % (len(ours), len(theirs)))
    bad += 1
if bad:
    print("FAIL: %d differing instructions" % bad)
    sys.exit(1)
print("ok   %d instructions byte-identical to clang's assembly of the listing" % (len(ours) // 4))
PY
