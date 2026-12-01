#!/bin/sh
# Magnesium test suite.
#   tests/cases/*.mg   must compile and print exactly <name>.out (plus the exit code),
#                      both as a normal build and as a -g build (no inlining, debug info)
#   tests/errors/*.mg  must be rejected with the message in their first line: `// error: <text>`;
#                      where tests/errors/<name>.err exists, the whole error output must be exactly that.
#                      `magnesium check` (also with --stdin) must report the same, and accept every
#                      test case and library module
#
# UPDATE=1     (re)record the expected outputs
# LINUX=1      also cross-compile every case for Linux and run it in a Docker container
# ARCH=aarch64 build every case for Linux on AArch64 instead (normally and with -g) and run
#              them all in one Docker container under emulation (image: $A64_IMAGE,
#              default arm64v8/alpine:latest; needs Docker with linux/arm64 support)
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

ARCH=${ARCH:-x86_64}
if [ "$ARCH" = aarch64 ]; then
    # build everything first, then run all programs in one container: starting an emulated
    # container per test would take longer than the tests themselves
    mkdir -p "$tmp/a64"
    : >"$tmp/a64/list"
    for f in tests/cases/*.mg; do
        name=$(basename "$f" .mg)
        for v in n g; do
            flag=; [ $v = g ] && flag=-g
            if "$MAGNESIUM" build --arch aarch64 --target linux $flag "$f" -o "$tmp/a64/$name.$v" 2>"$tmp/err"; then
                echo "$name.$v" >>"$tmp/a64/list"
            else
                cp "$tmp/err" "$tmp/a64/$name.$v.builderr"
            fi
        done
    done
    # (qemu reports a program killed by a signal on its stderr, and the shell does too: those
    # lines are not the program's output; emulation is slow, hence the generous time limit)
    cat >"$tmp/a64/run-all.sh" <<'EOS'
cd /
while read -r b; do
    { timeout 900 /t/$b >/t/$b.raw 2>&1; echo "exit code: $?" >>/t/$b.raw; } 2>/dev/null
    awk '/^qemu: uncaught target signal/ { d = $0; sub(/^[^(]*\(/, "", d); sub(/\).*$/, "", d); next } $0 == d { d = ""; next } { d = ""; print }' /t/$b.raw >/t/$b.out
done </t/list
EOS
    docker run --rm --platform linux/arm64 -v "$tmp/a64":/t "${A64_IMAGE:-arm64v8/alpine:latest}" sh /t/run-all.sh
    for f in tests/cases/*.mg; do
        name=$(basename "$f" .mg)
        for v in n g; do
            label=aarch64; [ $v = g ] && label="aarch64 -g"
            if [ -f "$tmp/a64/$name.$v.builderr" ]; then
                bad "$name ($label)" "$(head -3 "$tmp/a64/$name.$v.builderr")"
            elif [ -f "$tmp/a64/$name.$v.out" ]; then
                cp "$tmp/a64/$name.$v.out" "$tmp/out"
                check "$name" "$label"
            else
                bad "$name ($label)" "did not run"
            fi
        done
    done
fi

for f in tests/cases/*.mg; do
    [ "$ARCH" = aarch64 ] && break
    name=$(basename "$f" .mg)
    if ! "$MAGNESIUM" build "$f" -o "$tmp/$name" 2>"$tmp/err"; then
        bad "$name" "$(head -3 "$tmp/err")"
        continue
    fi
    { "$tmp/$name" >"$tmp/out" 2>&1; } 2>/dev/null  # (the shell's own notice about a program killed by a signal is not output)
    echo "exit code: $?" >>"$tmp/out"
    check "$name" native record
    # again without inlining and with debug info: the output must not change
    if "$MAGNESIUM" build -g "$f" -o "$tmp/$name-g" 2>"$tmp/err"; then
        { "$tmp/$name-g" >"$tmp/out" 2>&1; } 2>/dev/null  # (the shell's own notice about a program killed by a signal is not output)
        echo "exit code: $?" >>"$tmp/out"
        check "$name" "-g"
    else
        bad "$name (-g)" "$(head -3 "$tmp/err")"
    fi
done

if [ -n "$LINUX" ]; then
    mkdir -p "$tmp/linux"
    : >"$tmp/linux/list"
    for f in tests/cases/*.mg; do
        name=$(basename "$f" .mg)
        if "$MAGNESIUM" build --target linux "$f" -o "$tmp/linux/$name" 2>"$tmp/err"; then
            echo "$name" >>"$tmp/linux/list"
        else
            cp "$tmp/err" "$tmp/linux/$name.builderr"
        fi
    done
    # All programs run in one container. BusyBox's shell applies a command's redirections itself
    # before starting it, so when a program is killed by a signal its notice ("Arithmetic
    # exception", "Segmentation fault", ...) lands in the program's captured output: that line is
    # not the program's, and is dropped when the exit code says the program died of a signal.
    cat >"$tmp/linux/run-all.sh" <<'EOS'
while read -r b; do
    { /t/$b >/t/$b.raw 2>&1; echo "exit code: $?" >>/t/$b.raw; } 2>/dev/null
    awk '{ l[NR] = $0 }
         END { c = l[NR]; sub(/^exit code: /, "", c); skip = 0
               if (c + 0 > 128 && NR > 1 && l[NR - 1] ~ /^(Illegal instruction|Trace\/breakpoint trap|Aborted|Bus error|Arithmetic exception|Killed|Segmentation fault)( \(core dumped\))?$/) skip = NR - 1
               for (i = 1; i <= NR; i++) if (i != skip) print l[i] }' /t/$b.raw >/t/$b.out
done </t/list
EOS
    docker run --rm -v "$tmp/linux":/t alpine:latest sh /t/run-all.sh
    for f in tests/cases/*.mg; do
        name=$(basename "$f" .mg)
        if [ -f "$tmp/linux/$name.builderr" ]; then
            bad "$name (linux)" "$(head -3 "$tmp/linux/$name.builderr")"
        elif [ -f "$tmp/linux/$name.out" ]; then
            cp "$tmp/linux/$name.out" "$tmp/out"
            check "$name" linux
        else
            bad "$name (linux)" "did not run"
        fi
    done
fi

for f in tests/errors/*.mg; do
    name=$(basename "$f" .mg)
    want=$(head -1 "$f" | sed 's|^// error: ||')
    target=; [ "$ARCH" = aarch64 ] && target="--target linux"
    if "$MAGNESIUM" build --arch "$ARCH" $target "$f" -o "$tmp/err.bin" >/dev/null 2>"$tmp/err"; then
        bad "errors/$name" "compiled, but expected: $want"
    elif grep -qF -- "$want" "$tmp/err"; then ok
    else bad "errors/$name" "expected: $want" "got:      $(head -1 "$tmp/err")"; fi
    # NAME.err, where it exists, is the complete output: several errors, and no follow-up errors
    if [ -f "tests/errors/$name.err" ]; then
        if cmp -s "$tmp/err" "tests/errors/$name.err"; then ok
        else bad "errors/$name (complete output)" "$(diff "tests/errors/$name.err" "$tmp/err" | head -6)"; fi
    fi
    # `magnesium check` reports exactly what `build` reports, also with the text on standard input
    # (except a missing `main`: check also takes library files)
    case "$want" in *"has no \`main\`"*) continue ;; esac
    "$MAGNESIUM" check "$f" >/dev/null 2>"$tmp/check"
    "$MAGNESIUM" check "$f" --stdin <"$f" >/dev/null 2>"$tmp/stdin"
    if cmp -s "$tmp/err" "$tmp/check" && cmp -s "$tmp/err" "$tmp/stdin"; then ok
    else bad "errors/$name (check)" "$(diff "$tmp/err" "$tmp/check" | head -3)" "$(diff "$tmp/err" "$tmp/stdin" | head -3)"; fi
done

# `magnesium check` accepts every test program (and library modules: no `main` needed) and prints nothing
for f in tests/cases/*.mg lib/std/*.mg; do
    if "$MAGNESIUM" check "$f" >"$tmp/out" 2>&1 && [ ! -s "$tmp/out" ]; then ok
    else bad "check $f" "$(head -3 "$tmp/out")"; fi
done

# check --stdin with a file that does not exist (an unsaved editor buffer): its imports are found
# next to it, and errors name it
printf 'import "../lib/std/str";\nfn f() i64 { return str_cmp("a", "b"); }\n' >"$tmp/buf.mg"
if "$MAGNESIUM" check tests/unsaved.mg --stdin <"$tmp/buf.mg" >"$tmp/out" 2>&1 && [ ! -s "$tmp/out" ]; then ok
else bad "check --stdin (unsaved file)" "$(head -3 "$tmp/out")"; fi
printf 'fn f() i64 {\n    return nope;\n}\n' | "$MAGNESIUM" check tests/unsaved.mg --stdin >/dev/null 2>"$tmp/out"
if [ "$(head -1 "$tmp/out")" = "tests/unsaved.mg:2:12: error: undefined name \`nope\`" ]; then ok
else bad "check --stdin (error position)" "$(head -1 "$tmp/out")"; fi
# check --stdin-for: the text replaces a file the program imports (here an mgdis module)
{ cat apps/mgdis/elf.mg; printf 'fn broken_here() i64 { return nope; }\n'; } >"$tmp/elf.mg"
n=$(($(wc -l <apps/mgdis/elf.mg) + 1))
"$MAGNESIUM" check apps/mgdis/mgdis.mg --stdin-for apps/mgdis/elf.mg <"$tmp/elf.mg" >/dev/null 2>"$tmp/out"
if [ "$(head -1 "$tmp/out")" = "apps/mgdis/elf.mg:$n:31: error: undefined name \`nope\`" ]; then ok
else bad "check --stdin-for" "$(head -1 "$tmp/out")"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
