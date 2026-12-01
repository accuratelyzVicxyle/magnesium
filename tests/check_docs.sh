#!/bin/sh
# Check the documentation: every complete program in docs/ must compile with
# ./magnesium and print exactly what the text says, and every link between the
# documents must resolve. The rules for marking up examples are at the top of
# tests/check_docs.py.
#
#   tests/check_docs.sh                  README.md, ROADMAP.md, all of docs/, CONTRIBUTING.md, CHANGELOG.md, editors/
#   tests/check_docs.sh docs/tutorial.md just one file
#   LINKS_ONLY=1 tests/check_docs.sh     only the links (no compiler needed)
cd "$(dirname "$0")/.." || exit 1
command -v python3 >/dev/null || { echo "python3 not installed; skipping"; exit 0; }
if [ -n "$LINKS_ONLY" ]; then
    exec python3 tests/check_docs.py --links-only "$@"
fi
[ -x ./magnesium ] || { echo "build the compiler first: make"; exit 1; }
exec python3 tests/check_docs.py --magnesium "${MAGNESIUM:-./magnesium}" "$@"
