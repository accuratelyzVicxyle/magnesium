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

# --no-inline keeps every function as a real function, so the names below all exist
src=tests/cases/structs.mg
./magnesium build --no-inline --target macos "$src" -o "$tmp/mac" || exit 1
./magnesium build --no-inline --target linux "$src" -o "$tmp/linux" || exit 1
./magnesium build --target linux --strip "$src" -o "$tmp/linux-stripped" || exit 1
./magnesium build --target macos --strip "$src" -o "$tmp/mac-stripped" || exit 1
./magnesium build -g --target macos "$src" -o "$tmp/mac-g" || exit 1
./magnesium build -g --target linux "$src" -o "$tmp/linux-g" || exit 1

# with no -o, the executable is named after the source file
cp examples/hello.mg "$tmp/hello.mg"
if (cd "$tmp" && "$OLDPWD/magnesium" build hello.mg) && [ -x "$tmp/hello" ]; then ok "default output name"; else bad "default output name"; fi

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
    if "$tmp/mac-g" >/dev/null 2>&1; then ok "Mach-O with debug info still runs"; else bad "Mach-O with debug info still runs"; fi
fi
if has dwarfdump; then
    out=$(dwarfdump --verify "$tmp/mac-g" 2>&1)
    expect "dwarfdump: Mach-O debug info verifies" "$out" 'No errors'
    out=$(dwarfdump --debug-line "$tmp/mac-g" 2>&1)
    expect "dwarfdump: line table names the source file" "$out" 'structs\.mg'
fi
if has lldb && [ "$(uname -s)" = Darwin ]; then
    out=$(lldb -b -o "breakpoint set -f structs.mg -l 74" -o run -o bt "$tmp/mac-g" 2>&1)
    expect "lldb: breakpoint by file and line" "$out" 'at structs\.mg:74'
fi

# generic instances are named with their type arguments (`max[i64]`, `Pair[i64,*u8].swap`), and
# private functions of modules are local symbols that may share a name
./magnesium build --no-inline --target macos tests/cases/generics.mg -o "$tmp/gen-mac" || exit 1
./magnesium build --no-inline --target linux tests/cases/generics.mg -o "$tmp/gen-linux" || exit 1
./magnesium build -g --target macos tests/cases/generics.mg -o "$tmp/gen-mac-g" || exit 1
./magnesium build -g --target linux tests/cases/generics.mg -o "$tmp/gen-linux-g" || exit 1
./magnesium build --no-inline --target macos tests/cases/modules.mg -o "$tmp/mod-mac" || exit 1
./magnesium build --no-inline --target linux tests/cases/modules.mg -o "$tmp/mod-linux" || exit 1
if has nm; then
    out=$(nm "$tmp/gen-mac" 2>&1)
    expect "nm: generic instance symbols" "$out" ' T _max\[i64\]$'
    expect "nm: method of a generic struct instance" "$out" ' T _Pair\[i64,\*u8\]\.swap$'
    out=$(nm "$tmp/mod-mac" 2>&1)
    n=$(printf '%s\n' "$out" | grep -c ' t _helper$')
    if [ "$n" = 2 ] && printf '%s\n' "$out" | grep -q ' T _helper$'; then ok "nm: two private helpers are local symbols"; else bad "nm: two private helpers are local symbols"; fi
fi
if has objdump; then
    out=$(objdump -d "$tmp/gen-mac" 2>&1)
    expect "objdump: Mach-O generic instance labelled" "$out" '<_max\[i64\]>:'
    expect "objdump: Mach-O calls to instances resolved" "$out" 'call.*<_Pair\[i64,\*u8\]\.swap>'
    out=$(objdump -d "$tmp/gen-linux" 2>&1)
    expect "objdump: ELF generic instance labelled" "$out" '<max\[i64\]>:'
fi
if [ -n "$r2bin" ]; then
    out=$("$r2bin" -q -e scr.color=0 -e log.level=0 -c 'aa; afl' "$tmp/gen-mac" 2>/dev/null)
    expect "radare2: generic instances recovered (brackets shown as _)" "$out" 'sym\._max_i64_'
fi
if has dwarfdump; then
    out=$(dwarfdump --verify "$tmp/gen-mac-g" 2>&1)
    expect "dwarfdump: debug info of a generic program verifies" "$out" 'No errors'
fi
if has lldb && [ "$(uname -s)" = Darwin ]; then
    out=$(lldb -b -o 'breakpoint set -n "max[i64]"' -o run -o bt "$tmp/gen-mac-g" 2>&1)
    expect "lldb: breakpoint on a generic instance by name" "$out" 'frame #0: .*`max\[i64\] at generics\.mg:5'
fi

if [ -n "$LINUX" ] && has docker; then
    img=${TOOLS_IMAGE:-ctf-box}
    out=$(docker run --rm -v "$tmp":/t:ro --entrypoint sh "$img" -c '
        readelf -a -W /t/linux 2>&1 | grep -i -E "warning|error|corrupt" ; echo "readelf-done"
        readelf -s -W /t/linux | grep -E "FUNC +GLOBAL.* Vec3.dot$|OBJECT +GLOBAL.* out_buf$|FILE .*structs.mg"
        gdb -q -batch -ex "break sys_write" -ex run -ex bt /t/linux 2>&1 | grep -E "^#"
        /t/linux-stripped >/dev/null 2>&1 && echo stripped-runs
        readelf --debug-dump=info,decodedline -W /t/linux-g 2>&1 | grep -i -E "warning|error|corrupt"; echo "dwarf-done"
        readelf --debug-dump=decodedline -W /t/linux-g 2>&1 | grep -m1 -E "structs.mg +74 +0x"
        gdb -q -batch -ex "break structs.mg:74" -ex run -ex bt -ex "info line" /t/linux-g 2>&1 | grep -E "^#0|Line 74"
        objdump -dl /t/linux-g 2>&1 | grep -m1 -E "structs.mg:74"
        readelf -s -W /t/mod-linux | grep -E "FUNC +(LOCAL|GLOBAL).* helper$"
        gdb -q -batch -ex "break '"'"'max[i64]'"'"'" -ex run -ex bt /t/gen-linux-g 2>&1 | grep -E "^#0"' 2>&1)
    if printf '%s\n' "$out" | sed '/readelf-done/q' | grep -qi -E "warning|error|corrupt"; then bad "readelf: no complaints"; else ok "readelf: no complaints"; fi
    expect "readelf: function symbol with size" "$out" 'FUNC +GLOBAL.* Vec3\.dot'
    expect "readelf: object symbol" "$out" 'OBJECT +GLOBAL.* out_buf'
    expect "readelf: source file symbol" "$out" 'FILE .*structs\.mg'
    expect "gdb: breakpoint by name" "$out" '#0 .* in sys_write'
    expect "gdb: backtrace reaches the entry point" "$out" 'in _start'
    expect "stripped ELF still runs" "$out" 'stripped-runs'
    if printf '%s\n' "$out" | sed -n '/stripped-runs/,/dwarf-done/p' | grep -qi -E "warning|error|corrupt"; then bad "readelf: debug info has no complaints"; else ok "readelf: debug info has no complaints"; fi
    expect "readelf: line table maps code to structs.mg:74" "$out" 'structs\.mg +74 +0x'
    expect "gdb: breakpoint by file and line" "$out" '#0 .*structs\.mg:74'
    expect "objdump -dl: source lines in disassembly" "$out" 'structs\.mg:74'
    n=$(printf '%s\n' "$out" | grep -c -E 'FUNC +LOCAL.* helper$')
    if [ "$n" = 2 ] && printf '%s\n' "$out" | grep -q -E 'FUNC +GLOBAL.* helper$'; then ok "readelf: private helpers are local symbols"; else bad "readelf: private helpers are local symbols"; fi
    expect "gdb: breakpoint on a generic instance (quoted name)" "$out" '#0 +max\[i64\] .*generics\.mg:[0-9]+$'
fi
exit $fail
