#!/bin/sh
# Checks mglsp, the Magnesium language server (apps/mglsp), with scripted LSP sessions.
#
# tests/lsp/check_lsp.py starts the server and talks to it the way an editor does
# (JSON-RPC over stdin/stdout). Every feature is checked against exact answers worked out
# from the text of real repository files (lib/std, examples, apps/mgfmt):
#
#   parser       mglsp's tolerant parser reads every .mg file that mgfmt accepts exactly as
#                mgfmt's parser does (same tokens, same tree, no repairs): tests/lsp/parsecmp.mg
#   lifecycle    initialize/shutdown/exit, exit status, errors for unknown methods, requests
#                before initialize and after shutdown, invalid JSON, header framing
#   symbols      document outline (tree and flat), workspace symbols
#   definition   functions, methods, fields, enum members, constants, locals, parameters,
#                loop variables, types, across imports and into lib/std
#   hover        signatures, types worked out for locals, comments above and beside
#                declarations, enum member values, built-ins
#   completion   members after `.` (structs, pointers, calls, enums, slices, arrays), names in
#                scope, nothing inside comments and strings, module names in `import "`
#   signature    signature help: active parameter, method calls, function values, unclosed calls
#   references   locals, fields, methods, enum members; workspace-wide uses of library
#                functions compared with an independent search of every .mg file
#   rename       edits, refusals, and the renamed program still builds and runs the same
#   formatting   the same output as mgfmt; nothing for formatted files; null on syntax errors
#   diagnostics  the compiler's errors for unsaved text, UTF-16 columns, errors in imported
#                files, files without `main`, untitled documents, clearing on close
#   encoding     UTF-16 and UTF-8 positions with accents, CJK and emoji
#   multidoc     unsaved text of imported documents, many open documents
#   recovery     half-typed code: dangling `x.`, missing `}`, unterminated strings, garbage,
#                deep nesting, long chains, one very long line, NUL bytes
#   memory       240 rounds of the same requests must not make the server grow (no leaks)
#   fuzz         random edits of repository files, each followed by a random request: every
#                request must be answered, the server must not crash or grow without bound
#
# The whole run is repeated with the heap in strict mode (MG_HEAP=strict: canaries, poisoning,
# double-free detection), which stops the server on any memory error it notices.
#
# Usage: tests/check_lsp.sh [--fuzz N] [--seed S] [--only GROUP,...]
set -e
cd "$(dirname "$0")/.."
[ -x ./magnesium ] || make -s
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
./magnesium build apps/mglsp/mglsp.mg -o "$work/mglsp"
echo "== mglsp, default heap"
python3 -u tests/lsp/check_lsp.py --mglsp "$work/mglsp" --compiler ./magnesium "$@"
echo "== mglsp, MG_HEAP=strict"
MG_HEAP=strict python3 -u tests/lsp/check_lsp.py --mglsp "$work/mglsp" --compiler ./magnesium "$@"
