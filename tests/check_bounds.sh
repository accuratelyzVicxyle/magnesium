#!/bin/sh
# Bounds checking with compiler flags that tests/run.sh does not exercise:
#   --unchecked   removes the run-time bounds checks (assert still runs)
#   --no-std      no runtime to call: a failed check writes a fixed message
#                 with a raw system call and exits with status 1
# LINUX=1 also runs the Linux builds in a Docker container (alpine:latest).
cd "$(dirname "$0")/.." || exit 1
MAGNESIUM=${MAGNESIUM:-./magnesium}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# name, expected output (stdout+stderr followed by the exit code), command...
expect() {
    name=$1 want=$2
    shift 2
    got=$("$@" 2>&1; echo "exit code: $?")
    if [ "$got" = "$want" ]; then ok; else bad "$name" "expected: $want" "got:      $got"; fi
}

# ---- a program whose failures depend on the number of arguments
cat >"$tmp/checks.mg" <<'MG'
fn pick(xs: []i64, i: i64) i64 { return xs[i]; }

fn main(argc: i64, argv: **u8) i64 {
    var a: [6]i64 = [1, 2, 3, 4, 5, 6];
    let part = a[0..3];
    if argc == 2 { return pick(part, 4); }          // inside the array, outside the slice
    if argc == 3 { return part[1..argc + 2].len; }  // slice end 5 > length 3
    if argc == 4 { assert(part.len == 0); }
    if argc == 5 { return a[argc + 1]; }            // index 6 of a [6]i64
    var total = 0;
    for x in part { total += x; }
    for i in 0..=5 { total += a[i]; }
    return total;
}
MG

for target in macos linux; do
    for mode in std nostd; do
        flags="--target $target"
        [ "$mode" = nostd ] && flags="$flags --no-std"
        # shellcheck disable=SC2086
        "$MAGNESIUM" build $flags "$tmp/checks.mg" -o "$tmp/checks-$target-$mode" || bad "build $target $mode"
        # shellcheck disable=SC2086
        "$MAGNESIUM" build $flags --unchecked "$tmp/checks.mg" -o "$tmp/checks-$target-$mode-u" || bad "build $target $mode --unchecked"
    done
done

run_set() { # label, runner prefix..., using binaries of one target
    target=$1
    shift
    p="$tmp/checks-$target"
    [ "$target" = linux ] && p="/t/checks-$target"
    expect "$target std: no failure" "exit code: 27" "$@" "$p-std"
    expect "$target std: slice index" "panic: index 4 out of range for length 3 at checks.mg:1
exit code: 1" "$@" "$p-std" a
    expect "$target std: slice bounds" "panic: slice [1..5] out of range for length 3 at checks.mg:7
exit code: 1" "$@" "$p-std" a b
    expect "$target std: assert" "panic: assertion failed at checks.mg:8
exit code: 1" "$@" "$p-std" a b c
    expect "$target std: array index" "panic: index 6 out of range for length 6 at checks.mg:9
exit code: 1" "$@" "$p-std" a b c d

    expect "$target --no-std: no failure" "exit code: 27" "$@" "$p-nostd"
    expect "$target --no-std: slice index" "panic: index out of range at checks.mg:1
exit code: 1" "$@" "$p-nostd" a
    expect "$target --no-std: slice bounds" "panic: slice bounds out of range at checks.mg:7
exit code: 1" "$@" "$p-nostd" a b
    expect "$target --no-std: assert" "panic: assertion failed at checks.mg:8
exit code: 1" "$@" "$p-nostd" a b c
    expect "$target --no-std: array index" "panic: index out of range at checks.mg:9
exit code: 1" "$@" "$p-nostd" a b c d

    # --unchecked: the slice accesses stay inside the array `a`, so their results are well defined
    for mode in std nostd; do
        expect "$target $mode --unchecked: no failure" "exit code: 27" "$@" "$p-$mode-u"
        expect "$target $mode --unchecked: slice index reads a[4]" "exit code: 5" "$@" "$p-$mode-u" a
        expect "$target $mode --unchecked: slice bounds" "exit code: 4" "$@" "$p-$mode-u" a b
    done
    expect "$target std --unchecked: assert still runs" "panic: assertion failed at checks.mg:8
exit code: 1" "$@" "$p-std-u" a b c
    expect "$target --no-std --unchecked: assert still runs" "panic: assertion failed at checks.mg:8
exit code: 1" "$@" "$p-nostd-u" a b c
}

case "$(uname -s)" in
Darwin) run_set macos ;;
Linux) run_set linux ;;
esac
if [ -n "$LINUX" ] && [ "$(uname -s)" != Linux ]; then
    run_set linux docker run --rm -v "$tmp":/t:ro alpine:latest
fi

# ---- --unchecked leaves no trace of the checks in the generated code
for f in tests/cases/bounds.mg tests/cases/slices.mg; do
    if "$MAGNESIUM" asm --unchecked "$f" | grep -q "rt_index_fail\|rt_slice_fail"; then
        bad "--unchecked still emits checks for $f"
    else ok; fi
    if "$MAGNESIUM" asm "$f" | grep -q "call rt_index_fail"; then ok; else bad "no checks emitted for $f"; fi
done

# ---- and the program output does not change when nothing is out of range
for name in slices foreach bounds bounds_loops typealias; do
    "$MAGNESIUM" build --unchecked "tests/cases/$name.mg" -o "$tmp/$name-u" 2>"$tmp/err" || { bad "$name --unchecked" "$(head -3 "$tmp/err")"; continue; }
    "$tmp/$name-u" >"$tmp/out" 2>&1
    echo "exit code: $?" >>"$tmp/out"
    if cmp -s "$tmp/out" "tests/cases/$name.out"; then ok; else bad "$name --unchecked" "$(diff "tests/cases/$name.out" "$tmp/out" | head -6)"; fi
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
