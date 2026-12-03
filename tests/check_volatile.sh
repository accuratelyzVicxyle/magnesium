#!/bin/sh
# Volatile accesses and asm blocks survive the optimizer: in the final IR (MAGNESIUM_DUMP_IR, after
# register allocation; --no-inline keeps the functions apart) of the functions below, every
# volatile load and store and every asm block is still there, in its loop, in program order. The
# same functions with ordinary accesses show the optimizations that would otherwise apply (so a
# pass that stopped looking at the volatile opcodes would be caught). Both targets.
cd "$(dirname "$0")/.." || exit 1
MG=${MAGNESIUM:-./magnesium}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/v.mg" <<'MG'
var g: i64;
fn v_two_stores(p: *i64) { volatile_store(p, 1); volatile_store(p, 2); }
fn p_two_stores(p: *i64) { *p = 1; *p = 2; }
fn v_poll(p: *i64, n: i64) i64 { var s: i64 = 0; for i in 0..n { s += volatile_load(p); } return s; }
fn p_poll(n: i64) i64 { var s: i64 = 0; for i in 0..n { s += g; } return s; }
fn v_load_twice(p: *i64) i64 { return volatile_load(p) + volatile_load(p); }
fn p_load_twice(p: *i64) i64 { return *p + *p; }
fn v_unused(p: *i64) { volatile_load(p); }
fn v_store_load(p: *i64) i64 { volatile_store(p, 7); return volatile_load(p); }
fn p_store_load(p: *i64) i64 { *p = 7; return *p; }
fn a_unused(p: *i64) { var t: i64; asm x86_64 (out(reg) t, in(reg) p, nomem) { "mov {t}, {p}" } asm aarch64 (out(reg) t, in(reg) p, nomem) { "mov {t}, {p}" } }
fn a_loop(n: i64) i64 { var c: i64 = 0; for i in 0..n { asm x86_64 (inout(reg) c, nomem) { "inc {c}" } asm aarch64 (inout(reg) c, nomem) { "add {c}, {c}, #1" } } return c; }
var arr: [64]i64;
fn v_sum() i64 { var s: i64 = 0; for i in 0..64 { s += volatile_load(&arr[i]); } return s; }
fn p_sum() i64 { var s: i64 = 0; for i in 0..64 { s += arr[i]; } return s; }
fn main() {
    var x: i64 = 0;
    g = v_sum() + p_sum();
    v_two_stores(&x); p_two_stores(&x); g = v_poll(&x, 3) + p_poll(3) + v_load_twice(&x) + p_load_twice(&x);
    v_unused(&x); g += v_store_load(&x) + p_store_load(&x) + a_loop(2); a_unused(&x);
}
MG
fail=0
# count OP in the final IR of FN: count FN OP ARCH
count() {
    MAGNESIUM_DUMP_IR=$1 $MG build --no-inline --arch $3 --target linux "$tmp/v.mg" -o "$tmp/exe" 2>"$tmp/ir" || { echo "FAIL: does not build"; exit 1; }
    sed -n '/: allocated$/,$p' "$tmp/ir" | grep -c "$2"
}
# the op in a block of loop depth >= 1: inloop FN OP ARCH
inloop() {
    MAGNESIUM_DUMP_IR=$1 $MG build --no-inline --arch $3 --target linux "$tmp/v.mg" -o "$tmp/exe" 2>"$tmp/ir"
    sed -n '/: allocated$/,$p' "$tmp/ir" | awk -v op="$2" '/^B[0-9]+: \(depth/ { d = $3 + 0 } index($0, op) && d >= 1 { n++ } END { print n + 0 }'
}
expect() { # what got want
    if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2, expected $3"; fail=1; fi
}
for arch in x86_64 aarch64; do
    expect "$arch volatile stores to one place, both kept" "$(count v_two_stores storev $arch)" 2
    expect "$arch (plain stores: the first one is dead)" "$(count p_two_stores 'store\.' $arch)" 1
    expect "$arch volatile load stays in its loop" "$(inloop v_poll loadv $arch)" 1
    expect "$arch (plain load of a global: hoisted out of the loop)" "$(inloop p_poll 'load' $arch)" 0
    expect "$arch two volatile loads of one place, not merged" "$(count v_load_twice loadv $arch)" 2
    expect "$arch (plain loads: merged)" "$(count p_load_twice 'load\.' $arch)" 1
    expect "$arch unused volatile load kept" "$(count v_unused loadv $arch)" 1
    expect "$arch volatile load after a volatile store, not forwarded" "$(count v_store_load loadv $arch)" 1
    expect "$arch (plain load after a store: forwarded)" "$(count p_store_load 'load\.' $arch)" 0
    expect "$arch asm block with an unused output kept" "$(count a_unused ' = asmout' $arch)" 1
    expect "$arch nomem asm block stays in its loop" "$(inloop a_loop ' asm ' $arch)" 1
    MAGNESIUM_VEC_LOG=1 $MG build --no-inline --arch $arch --target linux "$tmp/v.mg" -o "$tmp/exe" 2>"$tmp/vec"
    expect "$arch loop of volatile loads not vectorized" "$(grep -c ': vectorized (v_sum' "$tmp/vec")" 0
    expect "$arch (plain loop: vectorized)" "$(grep -c ': vectorized (p_sum' "$tmp/vec")" 1
done
exit $fail
