#!/bin/sh
# Byte-identity check for back-end refactors: two compilers must write exactly the same
# executables (and `asm` listings) for every program in the repository.
#
#   tests/check_refactor_identity.sh REF_COMPILER [NEW_COMPILER]
#
# REF_COMPILER is a build of the code before the change, NEW_COMPILER defaults to ./magnesium.
# Every program in tests/cases, examples, bench and the apps (mgdis, mgfmt) is built for
# --target macos and --target linux, each without and with -g; the outputs are compared
# with cmp. Additional variants (FLAGS_EXTRA=1): --no-inline, --unchecked, --strip, the
# `asm` listing, and --no-std for the programs that build without the standard library.
# Programs that one compiler rejects must be rejected by the other with the same message.
# ARCH=aarch64 checks the AArch64 output instead (--arch). Both compilers use this
# checkout's lib/ (MAGNESIUM_LIB). Finally, every program is built
# (without -g) from two different directories with two copies of lib/: the bytes must not
# depend on the paths (any more than they do with REF).
set -u
cd "$(dirname "$0")/.."
REF=${1:?usage: check_refactor_identity.sh REF_COMPILER [NEW_COMPILER]}
NEW=${2:-./magnesium}
case $REF in /*) ;; *) REF=$PWD/$REF ;; esac
case $NEW in /*) ;; *) NEW=$PWD/$NEW ;; esac
export MAGNESIUM_LIB="$PWD/lib"
arch="--arch ${ARCH:-x86_64}"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/mgident.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# Outputs keep the same file name in two directories: arm64 Mach-O files carry their name in the
# code signature.
mkdir -p "$tmp/r" "$tmp/n" "$tmp/p1" "$tmp/p2"

progs="tests/cases/*.mg examples/*.mg bench/*.mg apps/mgdis/mgdis.mg apps/mgfmt/mgfmt.mg"
variants="macos| macos|-g linux| linux|-g"
if [ "${FLAGS_EXTRA:-0}" = 1 ]; then
    variants="$variants macos|--no-inline linux|--no-inline macos|--unchecked linux|--unchecked macos|--strip linux|--strip"
    variants="$variants macos|asm linux|asm macos|asm,-g linux|asm,--no-inline"
    variants="$variants macos|--no-std linux|--no-std linux|--no-std,--strip"
fi

same=0 differ=0 rejected=0
for p in $progs; do
    for v in $variants; do
        os=${v%%|*}
        flags=$(printf '%s' "${v#*|}" | tr ',' ' ')
        cmd=build
        case " $flags " in *" asm "*) cmd=asm; flags=$(printf '%s' "$flags" | sed 's/asm//') ;; esac
        # shellcheck disable=SC2086
        if [ $cmd = asm ]; then
            "$REF" asm "$p" --target "$os" $arch $flags > "$tmp/r/out" 2> "$tmp/ref.err"; rs=$?
            "$NEW" asm "$p" --target "$os" $arch $flags > "$tmp/n/out" 2> "$tmp/new.err"; ns=$?
        else
            rm -f "$tmp/r/out" "$tmp/n/out"
            "$REF" build "$p" --target "$os" $arch $flags -o "$tmp/r/out" > "$tmp/ref.err" 2>&1; rs=$?
            "$NEW" build "$p" --target "$os" $arch $flags -o "$tmp/n/out" > "$tmp/new.err" 2>&1; ns=$?
        fi
        if [ $rs -ne 0 ] || [ $ns -ne 0 ]; then
            if [ $rs -eq $ns ] && cmp -s "$tmp/ref.err" "$tmp/new.err"; then
                rejected=$((rejected + 1))
            else
                differ=$((differ + 1))
                echo "DIFFER (status $rs vs $ns): $p --target $os $cmd $flags"
            fi
            continue
        fi
        if cmp -s "$tmp/r/out" "$tmp/n/out"; then
            same=$((same + 1))
        else
            differ=$((differ + 1))
            echo "DIFFER: $p --target $os $cmd $flags"
        fi
    done
done
echo "identical: $same   different: $differ   rejected by both (same message): $rejected"

# Path independence: without -g the bytes must not depend on where the sources and the library
# are. Each program is built by NEW (and, for comparison, by REF) once from this checkout and once
# from a copy under a longer directory name, with MAGNESIUM_LIB pointing at a copy of lib/.
far="$tmp/a/much/longer/directory/name/for/the/copy"
mkdir -p "$far"
cp -R tests examples bench apps "$far/"
cp -R lib "$tmp/library-copy"
psame=0 pdiffer=0 refdiffer=0
for p in $progs; do
    for os in macos linux; do
        for c in NEW REF; do
            eval "cc=\$$c"
            rm -f "$tmp/p1/out" "$tmp/p2/out"
            "$cc" build "$p" --target $os $arch -o "$tmp/p1/out" > /dev/null 2>&1
            (cd "$far" && MAGNESIUM_LIB="$tmp/library-copy" "$cc" build "$PWD/$p" --target $os $arch -o "$tmp/p2/out" > /dev/null 2>&1)
            if cmp -s "$tmp/p1/out" "$tmp/p2/out"; then
                [ $c = NEW ] && psame=$((psame + 1))
            elif [ $c = NEW ]; then
                pdiffer=$((pdiffer + 1))
                echo "PATH-DEPENDENT: $p --target $os"
            else
                refdiffer=$((refdiffer + 1))
            fi
        done
    done
done
echo "path-independent: $psame   path-dependent: $pdiffer   (reference compiler path-dependent: $refdiffer)"
[ $differ -eq 0 ] && [ $pdiffer -le $refdiffer ]
