#!/bin/sh
# Check that Magnesium executables are readable by binary-analysis tools:
# every function and global must show up by name, in the right section.
# Uses whatever is installed (nm, objdump, otool, radare2) and skips the rest.
# LINUX=1 also inspects a Linux build with readelf, GNU objdump and gdb in Docker.
cd "$(dirname "$0")/.." || exit 1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
expect() { # description, command output, pattern
    if printf '%s\n' "$2" | grep -E -- "$3" >/dev/null; then ok "$1"; else bad "$1 (wanted /$3/)"; fi
}
has() { command -v "$1" >/dev/null 2>&1; }

src=tests/cases/structs.mg
./magnesium build --target macos "$src" -o "$tmp/mac" || exit 1
./magnesium build --target linux "$src" -o "$tmp/linux" || exit 1
./magnesium build --target linux --strip "$src" -o "$tmp/linux-stripped" || exit 1
./magnesium build --target macos --strip "$src" -o "$tmp/mac-stripped" || exit 1

if has nm; then
    out=$(nm "$tmp/mac" 2>&1)
    expect "nm: Mach-O function symbols" "$out" ' T _Vec3\.dot$'
    expect "nm: Mach-O entry symbol" "$out" ' T start$'
    expect "nm: Mach-O data symbols" "$out" ' [bBsS] _out_buf$'
    out=$(nm "$tmp/mac-stripped" 2>&1)
    if printf '%s\n' "$out" | grep -q "_main"; then bad "--strip removes Mach-O symbols"; else ok "--strip removes Mach-O symbols"; fi
fi
if has otool; then
    out=$(otool -l "$tmp/mac" 2>&1)
    for s in __text __cstring __const __bss; do expect "otool: Mach-O section $s" "$out" "sectname $s"; done
    expect "otool: Mach-O symbol table" "$out" "LC_SYMTAB"
fi
if has objdump; then
    out=$(objdump -d "$tmp/mac" 2>&1)
    expect "objdump: Mach-O functions are labelled" "$out" '<_Vec3\.dot>:'
    expect "objdump: Mach-O calls are resolved" "$out" 'call.*<_main>'
    out=$(objdump -d "$tmp/linux" 2>&1)
    expect "objdump: ELF functions are labelled" "$out" '<Vec3\.dot>:'
    expect "objdump: ELF calls are resolved" "$out" 'call.*<main>'
    out=$(objdump -h "$tmp/linux" 2>&1)
    for s in .text .rodata .bss; do expect "objdump: ELF section $s" "$out" " \\$s "; done
fi
r2bin=$(command -v r2 || command -v radare2)
if [ -n "$r2bin" ]; then
    for t in mac linux; do
        out=$("$r2bin" -q -e scr.color=0 -e log.level=0 -c 'iI~stripped; aa; afl; axt sym.Vec3.dot; axt sym._Vec3.dot; iz' "$tmp/$t" 2>/dev/null)
        expect "radare2 ($t): not stripped" "$out" 'stripped +false'
        expect "radare2 ($t): functions recovered by name" "$out" 'sym\._?Vec3\.scale'
        expect "radare2 ($t): cross-references" "$out" 'call sym\._?Vec3\.dot'
        expect "radare2 ($t): strings found" "$out" 'out of memory'
    done
fi
if [ "$(uname -s)" = Darwin ]; then
    if "$tmp/mac-stripped" >/dev/null 2>&1; then ok "stripped Mach-O still runs"; else bad "stripped Mach-O still runs"; fi
fi

if [ -n "$LINUX" ] && has docker; then
    img=${TOOLS_IMAGE:-ctf-box}
    out=$(docker run --rm -v "$tmp":/t:ro --entrypoint sh "$img" -c '
        readelf -a -W /t/linux 2>&1 | grep -i -E "warning|error|corrupt" ; echo "readelf-done"
        readelf -s -W /t/linux | grep -E "FUNC +GLOBAL.* Vec3.dot$|OBJECT +GLOBAL.* out_buf$|FILE .*structs.mg"
        gdb -q -batch -ex "break sys_write" -ex run -ex bt /t/linux 2>&1 | grep -E "^#"
        /t/linux-stripped >/dev/null 2>&1 && echo stripped-runs' 2>&1)
    if printf '%s\n' "$out" | sed '/readelf-done/q' | grep -qi -E "warning|error|corrupt"; then bad "readelf: no complaints"; else ok "readelf: no complaints"; fi
    expect "readelf: function symbol with size" "$out" 'FUNC +GLOBAL.* Vec3\.dot'
    expect "readelf: object symbol" "$out" 'OBJECT +GLOBAL.* out_buf'
    expect "readelf: source file symbol" "$out" 'FILE .*structs\.mg'
    expect "gdb: breakpoint by name" "$out" '#0 .* in sys_write'
    expect "gdb: backtrace reaches the entry point" "$out" 'in _start'
    expect "stripped ELF still runs" "$out" 'stripped-runs'
fi
exit $fail
