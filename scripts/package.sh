#!/bin/sh
# Build a self-contained release archive: dist/magnesium-<platform>.tar.gz
#
#   scripts/package.sh linux-x86_64        (run on Linux; see below)
#   scripts/package.sh macos-universal     (run on macOS)
#
# The archive unpacks to magnesium-<platform>/ with bin/magnesium, the standard library
# in lib/magnesium/std (where the compiler looks for it, next to its own bin/ directory),
# the examples and the docs. Extra compiler flags can be passed in $CFLAGS:
#   - Linux: build on Alpine with CFLAGS=-static so the binary runs on any x86-64 Linux.
#   - macOS: CFLAGS="-arch x86_64 -arch arm64" gives a universal binary. The compiler then
#     runs natively on Intel and Apple Silicon, but the programs it writes are x86-64.
set -eu
cd "$(dirname "$0")/.."
platform=${1:?usage: scripts/package.sh PLATFORM}
name=magnesium-$platform
out=dist/$name

make clean >/dev/null
make CFLAGS="-O2 ${CFLAGS:-}" >/dev/null
if [ -z "${SKIP_TESTS:-}" ]; then
    ./tests/run.sh >/dev/null || { echo "package.sh: tests failed; not packaging" >&2; exit 1; }
fi
version=$(./magnesium version)

rm -rf "$out" "dist/$name.tar.gz"
mkdir -p "$out/bin" "$out/lib/magnesium/std"
cp magnesium "$out/bin/"
cp lib/std/*.mg "$out/lib/magnesium/std/"
cp -R examples docs "$out/"
cp README.md CHANGELOG.md "$out/"
[ -f LICENSE ] && cp LICENSE "$out/"
mkdir -p "$out/assets" && cp assets/*.svg assets/*.png "$out/assets/" 2>/dev/null || true

# smoke test of the packaged compiler from a different directory
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R "$out" "$tmp/"
(cd "$tmp" && "./$name/bin/magnesium" build "$name/examples/hello.mg" -o hello >/dev/null)
if [ "$(uname -m)" = x86_64 ] || [ "$(uname -s)" = Linux ]; then
    "$tmp/hello" | grep -q "Hello from Magnesium" || { echo "package.sh: smoke test failed" >&2; exit 1; }
fi

tar -C dist -czf "dist/$name.tar.gz" "$name"
echo "dist/$name.tar.gz ($version, $(wc -c < "dist/$name.tar.gz" | tr -d ' ') bytes)"
