#!/bin/sh
# Verify mgdis (apps/mgdis), the disassembler written in Magnesium, against the
# compiler itself.
#
# For every program in tests/cases/, examples/, bench/ and apps/ (those that
# build), for both targets, built normally and with -g:
#
#   1. listing check: `magnesium asm --strict-asm` prints the instructions the
#      compiler emitted, in order. mgdis disassembles the executable built from
#      the same source, and after normalization every instruction must be the
#      same: mnemonic, operands, sizes, branch targets, RIP-relative addresses
#      and the symbols they resolve to. The bytes mgdis prints must be exactly
#      the compiler's code.
#   2. objdump check (second opinion, needs llvm-objdump): instruction
#      boundaries, bytes, mnemonics, operands and branch-target symbols must
#      agree with `objdump -d -M intel`.
#
# The normalization rules are documented at the top of
# apps/mgdis/check/compare.py and in docs/mgdis.md.
#
# Also: the -h -s -x -l -f views on both formats (source lines are compared
# with objdump -dl); undecodable bytes must print as (bad) with decoding
# restarting at the next symbol; and mgdis must survive damaged input
# (truncated and randomly corrupted files give an error or a partial result,
# never a crash).
#
#   LINUX=1   also build mgdis for Linux and run it in Docker (alpine) on
#             several binaries; its output must equal the native build's.
#   EXTRA="a b"  additionally compare mgdis with objdump on these binaries
#             and report the agreement (informational, never fails).
#   ONLY="a.mg b.mg"  check just these programs instead of all of them.
#   KEEP=1    keep the work directory and print its path.
cd "$(dirname "$0")/.." || exit 1
MG=${MAGNESIUM:-./magnesium}
command -v python3 >/dev/null || { echo "python3 not installed; skipping"; exit 0; }
[ -f apps/mgdis/mgdis.mg ] || { echo "apps/mgdis is missing"; exit 1; }
tmp=$(mktemp -d)
if [ -n "$KEEP" ]; then echo "work directory: $tmp"; else trap 'rm -rf "$tmp"' EXIT; fi
cmp_py=apps/mgdis/check/compare.py
fail=0

$MG build apps/mgdis/mgdis.mg -o "$tmp/mgdis" || { echo "FAIL mgdis does not build"; exit 1; }

# llvm-objdump prints `-M intel` in the syntax compare.py understands; GNU objdump does not
OBJDUMP=
for c in objdump llvm-objdump; do
    if command -v $c >/dev/null 2>&1 && $c --version 2>/dev/null | grep -q LLVM; then OBJDUMP=$c; break; fi
done
[ -n "$OBJDUMP" ] || echo "note: llvm-objdump not found; skipping the objdump comparison"

# every source file with a main function
sources=$(ls tests/cases/*.mg examples/*.mg bench/*.mg 2>/dev/null)
for f in apps/*/*.mg; do
    [ -f "$f" ] && grep -q '^fn main(' "$f" && sources="$sources $f"
done
[ -n "$ONLY" ] && sources=$ONLY

total=0
binaries=0
objtotal=0
objbinaries=0
for target in macos linux; do
    for flags in "" "-g"; do
        for f in $sources; do
            name="$f ($target${flags:+ $flags})"
            # not every app builds for every target; that is not mgdis's problem
            if ! MAGNESIUM_DUMP_TEXT="$tmp/text.bin" $MG build $flags --target $target "$f" -o "$tmp/exe" 2>"$tmp/err"; then
                case "$f" in
                    apps/*) echo "skip $name: does not build"; continue ;;
                    *) echo "FAIL $name: does not build"; head -3 "$tmp/err"; fail=1; continue ;;
                esac
            fi
            $MG asm $flags --strict-asm --target $target "$f" >"$tmp/strict.asm" || { echo "FAIL $name: asm"; fail=1; continue; }
            $MG asm $flags --target $target "$f" >"$tmp/plain.asm" || { echo "FAIL $name: asm"; fail=1; continue; }
            "$tmp/mgdis" "$tmp/exe" >"$tmp/dis.txt" 2>"$tmp/err"
            status=$?
            if [ $status -ne 0 ]; then
                echo "FAIL $name: mgdis exited with status $status"; head -3 "$tmp/err"; fail=1; continue
            fi
            out=$(python3 $cmp_py listing "$tmp/strict.asm" "$tmp/plain.asm" "$tmp/dis.txt" "$tmp/text.bin" $target)
            case "$out" in
                "OK "*) n=${out#OK }; total=$((total + n)); binaries=$((binaries + 1)) ;;
                *) echo "FAIL $name: listing check"; echo "$out"; fail=1; continue ;;
            esac
            msg="ok   $name: $n instructions match the compiler's listing"
            if [ -n "$OBJDUMP" ]; then
                $OBJDUMP -d -M intel "$tmp/exe" >"$tmp/obj.txt" 2>/dev/null
                out=$(python3 $cmp_py objdump "$tmp/obj.txt" "$tmp/dis.txt")
                case "$out" in
                    "OK "*) objtotal=$((objtotal + ${out#OK })); objbinaries=$((objbinaries + 1)); msg="$msg and objdump" ;;
                    *) echo "FAIL $name: objdump check"; echo "$out"; fail=1; continue ;;
                esac
            fi
            echo "$msg"
        done
    done
done

# ---- the other views must work on both formats, with and without symbols and debug info
for target in macos linux; do
    for flags in "" "-g" "--strip"; do
        name="views ($target${flags:+ $flags})"
        $MG build $flags --target $target tests/cases/structs.mg -o "$tmp/v" || { echo "FAIL $name: build"; fail=1; continue; }
        ok=1
        "$tmp/mgdis" -h "$tmp/v" >"$tmp/h.txt" 2>&1 || ok=0
        "$tmp/mgdis" -s "$tmp/v" >"$tmp/s.txt" 2>&1 || ok=0
        "$tmp/mgdis" -x "$tmp/v" >"$tmp/x.txt" 2>&1 || ok=0
        "$tmp/mgdis" -l -f main "$tmp/v" >"$tmp/l.txt" 2>&1
        grep -q "entry point: 0x" "$tmp/h.txt" || ok=0
        grep -q "^Sections:" "$tmp/h.txt" || ok=0
        if [ "$flags" = "--strip" ]; then
            grep -q "Symbol table: 0 symbols" "$tmp/s.txt" || ok=0
            # stripped: still disassembles from the entry point, and call targets get made-up names
            "$tmp/mgdis" "$tmp/v" >"$tmp/d.txt" 2>/dev/null || ok=0
            grep -q "mov     rdi, qword ptr \[rsp\]" "$tmp/d.txt" || ok=0
            grep -Eq "call    0x[0-9a-f]+ <sub_[0-9a-f]+>" "$tmp/d.txt" || ok=0
        else
            grep -Eq " func +(\.text|__text) +_?main$" "$tmp/s.txt" || ok=0
            grep -Eq " object +(\.bss|__bss) +_?out_buf$" "$tmp/s.txt" || ok=0
            grep -q "ret" "$tmp/l.txt" || ok=0
        fi
        extra=
        if [ "$flags" = "-g" ]; then
            grep -q "debug info:  .*source lines" "$tmp/h.txt" || ok=0
            grep -q "^; .*structs.mg:[0-9]" "$tmp/l.txt" || ok=0
            if [ -n "$OBJDUMP" ]; then
                # source lines: the same file:line must be in force at every instruction as in objdump -dl
                "$tmp/mgdis" -l "$tmp/v" >"$tmp/dis-l.txt" 2>&1
                $OBJDUMP -dl -M intel "$tmp/v" >"$tmp/obj-l.txt" 2>/dev/null
                out=$(python3 $cmp_py lines "$tmp/obj-l.txt" "$tmp/dis-l.txt")
                case "$out" in
                    "OK "*) extra="; source lines of ${out#OK } instructions agree with objdump -dl" ;;
                    *) echo "$out"; ok=0 ;;
                esac
            fi
        fi
        grep -q "|" "$tmp/x.txt" || ok=0
        if [ $ok -eq 1 ]; then echo "ok   $name: -h -s -x -l -f$extra"; else echo "FAIL $name"; fail=1; fi
    done
done

# ---- damaged files: an error message or partial output, never a crash
$MG build -g --target linux examples/shapes.mg -o "$tmp/fz-elf" && $MG build -g --target macos examples/shapes.mg -o "$tmp/fz-macho" || fail=1
python3 $cmp_py damaged "$tmp/mgdis" "$tmp" "$tmp/fz-elf" "$tmp/fz-macho" || fail=1
# ---- undecodable bytes: `(bad)`, and decoding picks up again at the next symbol
$MG build --target linux examples/shapes.mg -o "$tmp/rs-elf" && $MG build --target macos examples/shapes.mg -o "$tmp/rs-macho" || fail=1
python3 $cmp_py resync "$tmp/mgdis" "$tmp/rs-elf" "$tmp/rs-macho" || fail=1

for bad in /dev/null "$tmp/nonexistent" "$cmp_py"; do
    "$tmp/mgdis" "$bad" >/dev/null 2>"$tmp/err"
    if [ $? -ne 1 ] || ! grep -q "^mgdis: " "$tmp/err"; then echo "FAIL $bad should be rejected with a message"; fail=1; fi
done
echo "ok   not an executable: rejected with a message"

# ---- the Linux build of mgdis, in Docker, must print exactly what the native build prints
if [ -n "$LINUX" ]; then
    if command -v docker >/dev/null 2>&1; then
        $MG build --target linux apps/mgdis/mgdis.mg -o "$tmp/mgdis-linux" || fail=1
        $MG build --target macos apps/mgdis/mgdis.mg -o "$tmp/mgdis-macos" || fail=1
        $MG build -g --target linux tests/cases/structs.mg -o "$tmp/structs-linux" || fail=1
        $MG build -g --target macos tests/cases/structs.mg -o "$tmp/structs-macos" || fail=1
        $MG build --target linux bench/nbody.mg -o "$tmp/nbody-linux" || fail=1
        $MG build --target macos examples/brainfuck.mg -o "$tmp/brainfuck-macos" || fail=1
        for b in mgdis-linux mgdis-macos structs-linux structs-macos nbody-linux brainfuck-macos; do
            # (stdout and stderr are compared separately: docker does not keep their relative order)
            (cd "$tmp" && ./mgdis -a -x -l "$b" >native.txt 2>native.err)
            docker run --rm -v "$tmp":/s -w /s alpine:latest ./mgdis-linux -a -x -l "$b" >"$tmp/docker.txt" 2>"$tmp/docker.err"
            if cmp -s "$tmp/native.txt" "$tmp/docker.txt" && cmp -s "$tmp/native.err" "$tmp/docker.err"; then
                echo "ok   linux build in docker: $b ($(wc -l <"$tmp/docker.txt" | tr -d ' ') lines identical to the native build's)"
            else
                echo "FAIL linux build in docker: output for $b differs"; fail=1
            fi
        done
    else
        echo "note: docker not found; skipping the Linux run"
    fi
fi

# ---- informational: other people's binaries
for b in $EXTRA; do
    [ -n "$OBJDUMP" ] || break
    "$tmp/mgdis" "$b" >"$tmp/dis.txt" 2>"$tmp/err"
    $OBJDUMP -d -M intel "$b" >"$tmp/obj.txt" 2>/dev/null
    echo "extra $b:"
    python3 $cmp_py objdump "$tmp/obj.txt" "$tmp/dis.txt" --lenient
done

if [ $fail -eq 0 ]; then
    echo "$total instructions across $binaries binaries: all match"
    [ -n "$OBJDUMP" ] && echo "$objtotal instructions across $objbinaries binaries: boundaries, bytes and operands agree with $OBJDUMP"
else
    # say how far it got, so a failure in one place does not hide the rest
    echo "FAILED: see the FAIL and MISMATCH lines above ($total instructions across $binaries binaries did match the compiler's listing; $objtotal across $objbinaries agreed with objdump)"
fi
exit $fail
