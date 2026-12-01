#!/bin/sh
# The heap with kernel pages bigger than 4 KiB (docs/heap.md, "Page sizes"). Every heap test
# (tests/cases/heap_*.mg) must print exactly its .out file when the heap works with 16 KiB and
# with 64 KiB pages: MG_HEAP_PAGE simulates them on a kernel with 4 KiB pages, and any request
# the heap then makes to the kernel that is not whole pages of that size is refused and reported
# as a heap error, so it shows in the output. (The heap_pages_*.mg tests choose their page size
# themselves; run.sh runs them.) Two small programs also check that MG_HEAP_PAGE is read and
# that values no kernel has are refused with a warning, and how the kernel's page size is read
# from the auxiliary vector (AT_PAGESZ) on Linux, with initial stacks made up for the purpose.
#
#   sh tests/check_heap_pages.sh                 native (macOS x86-64)
#   LINUX=1 sh tests/check_heap_pages.sh         also Linux x86-64, in a Docker container (alpine)
#   LINUX=1 NATIVE=0 sh tests/check_heap_pages.sh    only Linux x86-64
#   ARCH=aarch64 sh tests/check_heap_pages.sh    Linux on AArch64 instead, in a Docker container
#                                                under emulation ($A64_IMAGE, default arm64v8/alpine)
#   PAGES="16384 65536"                          the page sizes (the default)
#   TESTS="heap_huge heap_bins"                 only these tests
cd "$(dirname "$0")/.." || exit 1
MAGNESIUM=${MAGNESIUM:-./magnesium}
PAGES=${PAGES:-16384 65536}
ARCH=${ARCH:-x86_64}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }

# the MG_HEAP_PAGE check: the program, and what it must print for each setting
cat >"$tmp/pagecheck.mg" <<'EOF'
fn main() {
    let p: *u8 = alloc(100);
    let s = heap_stats();
    println("page ", s.page, ", simulated ", s.page > s.kernel_page, ", kernel page at least 4096 ", s.kernel_page >= 4096,
        ", misaligned ", s.misaligned, ", heap_set_page now ", heap_set_page(s.page));
    free(p);
}
EOF
cat >"$tmp/pagecheck.cases" <<'EOF'
16k|page 16384, simulated true, kernel page at least 4096 true, misaligned 0, heap_set_page now false
65536|page 65536, simulated true, kernel page at least 4096 true, misaligned 0, heap_set_page now false
12288|heap: MG_HEAP_PAGE=12288 ignored (it must be a power of two from the kernel's page size, 4096, to 4194304; 16k and 64k work too)
12288|page 4096, simulated false, kernel page at least 4096 true, misaligned 0, heap_set_page now false
8M|heap: MG_HEAP_PAGE=8M ignored (it must be a power of two from the kernel's page size, 4096, to 4194304; 16k and 64k work too)
8M|page 4096, simulated false, kernel page at least 4096 true, misaligned 0, heap_set_page now false
EOF

# rb_kernel_page reads AT_PAGESZ from the auxiliary vector on Linux; this program hands it initial
# stacks of its own (argc, argv, the environment, then (type, value) pairs ending with type 0) and
# prints what it finds: on Linux the value when it is a power of two from 4096 to 4 MiB, else 4096;
# on macOS (no auxiliary vector) always the architecture's page size
cat >"$tmp/auxv.mg" <<'EOF'
var fake: [16]i64;

fn try_page(v: i64) i64 {
    let real = rt_entry_sp;
    fake[0] = 1;                    // argc
    fake[1] = "prog" as i64;        // argv[0]
    fake[2] = 0;
    fake[3] = "HOME=/" as i64;      // the environment
    fake[4] = 0;
    fake[5] = 3;                    // AT_PHDR
    fake[6] = 4096;
    fake[7] = 6;                    // AT_PAGESZ, or (v = 0) nothing
    fake[8] = v;
    if v == 0 { fake[7] = 0; }
    fake[9] = 0;                    // AT_NULL
    fake[10] = 0;
    rt_entry_sp = &fake[0];
    let n = rb_kernel_page();
    rt_entry_sp = real;
    return n;
}

fn main() {
    println(try_page(16384), " ", try_page(65536), " ", try_page(0), " ", try_page(3000), " ", try_page(8388608), " ",
        try_page(4096));
}
EOF

tests=${TESTS:-$(cd tests/cases && ls heap_*.mg | sed 's/\.mg$//' | grep -v '^heap_pages_')}

# build: for this machine (mac/) and Linux x86-64 (linux/), or Linux AArch64 (linux/)
mkdir -p "$tmp/mac" "$tmp/linux"
: >"$tmp/mac/list"
: >"$tmp/linux/list"
build() { # dir label options...
    dir=$1; label=$2; shift 2
    for name in $tests pagecheck auxv; do
        src="tests/cases/$name.mg"; [ "$name" = pagecheck ] && src="$tmp/pagecheck.mg"; [ "$name" = auxv ] && src="$tmp/auxv.mg"
        if "$MAGNESIUM" build "$@" "$src" -o "$tmp/$dir/$name" 2>"$tmp/err"; then echo "$name" >>"$tmp/$dir/list"
        else bad "$name ($label build)" "$(head -3 "$tmp/err")"; fi
    done
}
if [ "$ARCH" = aarch64 ]; then build linux aarch64 --arch aarch64 --target linux
else
    [ "${NATIVE:-1}" = 0 ] || build mac native
    [ -n "$LINUX" ] && build linux linux --target linux
fi

# every heap test under every page size, then the check program under each MG_HEAP_PAGE value:
# one script for all of it, run natively or in one container
cat >"$tmp/run-all.sh" <<'EOS'
dir=$1; pages=$2
while read -r b; do
    case "$b" in pagecheck|auxv) continue ;; esac
    for pg in $pages; do
        { MG_HEAP_PAGE=$pg "$dir/$b" >"$dir/$b.$pg.out" 2>&1; echo "exit code: $?" >>"$dir/$b.$pg.out"; } 2>/dev/null
    done
done <"$dir/list"
for v in 16k 65536 12288 8M; do
    MG_HEAP_PAGE=$v "$dir/pagecheck" >"$dir/pagecheck.$v.out" 2>&1
done
"$dir/auxv" >"$dir/auxv.out" 2>&1
EOS
cp "$tmp/run-all.sh" "$tmp/linux/run-all.sh"
compare() { # label dir expected-auxv-line
    for name in $tests; do
        for pg in $PAGES; do
            if [ ! -f "$2/$name.$pg.out" ]; then bad "$name (MG_HEAP_PAGE=$pg, $1)" "did not run"
            elif cmp -s "$2/$name.$pg.out" "tests/cases/$name.out"; then ok
            else bad "$name (MG_HEAP_PAGE=$pg, $1)" "$(diff "tests/cases/$name.out" "$2/$name.$pg.out" | head -6)"; fi
        done
    done
    for v in 16k 65536 12288 8M; do
        grep "^$v|" "$tmp/pagecheck.cases" | sed 's/^[^|]*|//' >"$tmp/want"
        if cmp -s "$2/pagecheck.$v.out" "$tmp/want"; then ok
        else bad "MG_HEAP_PAGE=$v ($1)" "$(diff "$tmp/want" "$2/pagecheck.$v.out" | head -6)"; fi
    done
    if [ "$(cat "$2/auxv.out" 2>/dev/null)" = "$3" ]; then ok
    else bad "AT_PAGESZ ($1)" "expected: $3" "got:      $(head -2 "$2/auxv.out" 2>/dev/null)"; fi
}

if [ "$ARCH" = aarch64 ]; then
    docker run --rm --platform linux/arm64 -v "$tmp/linux":/t "${A64_IMAGE:-arm64v8/alpine:latest}" sh /t/run-all.sh /t "$PAGES"
    compare aarch64 "$tmp/linux" "16384 65536 4096 4096 4096 4096"
else
    if [ "${NATIVE:-1}" != 0 ]; then
        sh "$tmp/run-all.sh" "$tmp/mac" "$PAGES"
        compare native "$tmp/mac" "4096 4096 4096 4096 4096 4096"
    fi
    if [ -n "$LINUX" ]; then
        docker run --rm -v "$tmp/linux":/t alpine:latest sh /t/run-all.sh /t "$PAGES"
        compare linux "$tmp/linux" "16384 65536 4096 4096 4096 4096"
    fi
fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
