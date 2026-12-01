#!/bin/sh
# Differential test of the AArch64 back end against the x86-64 one: random programs from
# tools/fuzz/mgfuzz.py are built for x86-64 (run here, on an x86-64 Mac or Linux) and for
# Linux on AArch64 (run in one Docker container under emulation); outputs and exit codes,
# normally and with -g, must be identical.
#   tests/check_a64_fuzz.sh [COUNT [SEED]]      (default 100 programs, seed a64)
# Needs python3 and Docker with linux/arm64 (image $A64_IMAGE, default arm64v8/alpine:latest).
cd "$(dirname "$0")/.." || exit 1
count=${1:-100}
seed=${2:-a64}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/a64"
TO=; command -v timeout >/dev/null && TO="timeout 10"
python3 - "$tmp" "$count" "$seed" <<'PY' || exit 1
import os, sys
sys.path.insert(0, "tools/fuzz")
import mgfuzz
tmp, count, seed = sys.argv[1], int(sys.argv[2]), sys.argv[3]
sizes = ["small", "medium", "large"]
for i in range(count):
    prog = mgfuzz.gen_program(seed, i, sizes[i % 3], "")
    mgs, _ = mgfuzz.render(prog)
    open(os.path.join(tmp, "p%d.mg" % i), "w").write(mgs)
PY
: >"$tmp/a64/list"
i=0
while [ $i -lt "$count" ]; do
    for v in n g; do
        flag=; [ $v = g ] && flag=-g
        if ./magnesium build $flag "$tmp/p$i.mg" -o "$tmp/p$i.$v.x86" 2>/dev/null &&
           ./magnesium build --arch aarch64 --target linux $flag "$tmp/p$i.mg" -o "$tmp/a64/p$i.$v" 2>"$tmp/p$i.$v.err"; then
            echo "p$i.$v" >>"$tmp/a64/list"
            (cd "$tmp" && $TO "./p$i.$v.x86" >"p$i.$v.x86out" 2>&1; echo "exit code: $?" >>"p$i.$v.x86out")
        elif [ -s "$tmp/p$i.$v.err" ]; then
            echo "FAIL p$i ($v): aarch64 build failed: $(head -1 "$tmp/p$i.$v.err")"
        fi
    done
    i=$((i + 1))
done
cat >"$tmp/a64/run.sh" <<'EOS'
cd /t
while read -r b; do
    { timeout 300 ./$b >$b.raw 2>&1; echo "exit code: $?" >>$b.raw; } 2>/dev/null
    awk '/^qemu: uncaught target signal/ { d = $0; sub(/^[^(]*\(/, "", d); sub(/\).*$/, "", d); next } $0 == d { d = ""; next } { d = ""; print }' $b.raw >$b.out
done <list
EOS
docker run --rm --platform linux/arm64 -v "$tmp/a64":/t "${A64_IMAGE:-arm64v8/alpine:latest}" sh /t/run.sh
pass=0 fail=0
while read -r b; do
    if cmp -s "$tmp/$b.x86out" "$tmp/a64/$b.out"; then pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL $b: outputs differ"; diff "$tmp/$b.x86out" "$tmp/a64/$b.out" | head -4
        mkdir -p "${KEEP:-/tmp/a64-fuzz-failures}"; cp "$tmp/${b%.*}.mg" "${KEEP:-/tmp/a64-fuzz-failures}/"
    fi
done <"$tmp/a64/list"
echo "$pass identical, $fail different (seed $seed, $count programs, normal and -g)"
[ "$fail" -eq 0 ]
