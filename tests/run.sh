#!/bin/sh
# Magnesium test suite.
#   tests/cases/*.mg   must compile and print exactly <name>.out (plus the exit code),
#                      both as a normal build and as a -g build (no inlining, debug info)
#   tests/errors/*.mg  must be rejected with the message in their first line: `// error: <text>`
#
# UPDATE=1     (re)record the expected outputs
# LINUX=1      also cross-compile every case for Linux and run it in a Docker container
cd "$(dirname "$0")/.." || exit 1
MAGNESIUM=${MAGNESIUM:-./magnesium}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

check() { # name label [record]: with UPDATE=1, "record" saves the output as the expected one
    if [ -n "$UPDATE" ] && [ "$3" = record ]; then cp "$tmp/out" "tests/cases/$1.out"; fi
    if cmp -s "$tmp/out" "tests/cases/$1.out"; then ok
    else bad "$1 ($2)" "$(diff "tests/cases/$1.out" "$tmp/out" | head -6)"; fi
}

for f in tests/cases/*.mg; do
    name=$(basename "$f" .mg)
    if ! "$MAGNESIUM" build "$f" -o "$tmp/$name" 2>"$tmp/err"; then
        bad "$name" "$(head -3 "$tmp/err")"
        continue
    fi
    "$tmp/$name" >"$tmp/out" 2>&1
    echo "exit code: $?" >>"$tmp/out"
    check "$name" native record
    # again without inlining and with debug info: the output must not change
    if "$MAGNESIUM" build -g "$f" -o "$tmp/$name-g" 2>"$tmp/err"; then
        "$tmp/$name-g" >"$tmp/out" 2>&1
        echo "exit code: $?" >>"$tmp/out"
        check "$name" "-g"
    else
        bad "$name (-g)" "$(head -3 "$tmp/err")"
    fi
done

if [ -n "$LINUX" ]; then
    mkdir -p "$tmp/linux"
    for f in tests/cases/*.mg; do
        "$MAGNESIUM" build --target linux "$f" -o "$tmp/linux/$(basename "$f" .mg)" 2>/dev/null
    done
    for f in tests/cases/*.mg; do
        name=$(basename "$f" .mg)
        docker run --rm -v "$tmp/linux":/t:ro alpine:latest sh -c "/t/$name 2>&1; echo \"exit code: \$?\"" >"$tmp/out"
        check "$name" linux
    done
fi

for f in tests/errors/*.mg; do
    name=$(basename "$f" .mg)
    want=$(head -1 "$f" | sed 's|^// error: ||')
    if "$MAGNESIUM" build "$f" -o "$tmp/err.bin" >/dev/null 2>"$tmp/err"; then
        bad "errors/$name" "compiled, but expected: $want"
    elif grep -qF -- "$want" "$tmp/err"; then ok
    else bad "errors/$name" "expected: $want" "got:      $(head -1 "$tmp/err")"; fi
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
