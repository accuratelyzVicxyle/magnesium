# mglsp

`mglsp` is a language server for Magnesium: it gives an editor that speaks the [Language Server
Protocol](https://microsoft.github.io/language-server-protocol/) the compiler's error messages as
you type, go to definition, hover, completion, signature help, an outline, references, rename and
formatting. It is written in Magnesium (`apps/mglsp/`), and it is built on the lexer, syntax tree
and formatter of [mgfmt](mgfmt.md).

```sh
./magnesium build apps/mglsp/mglsp.mg -o mglsp
```

An editor starts `mglsp` itself and talks to it over standard input and output; there is nothing
to run by hand. Put the executable where the editor can find it (on `PATH`, or give its full path in
the editor's settings, below).

```text
mglsp [--compiler PATH] [--lib DIR]   speak LSP on stdin/stdout
mglsp --version | --help
```

**Which compiler and library.** Diagnostics come from the real compiler. mglsp uses, in this order,
the `compiler` initialization option an editor passes, `--compiler`, the `MGLSP_COMPILER`
environment variable, a `magnesium` next to the `mglsp` executable (or one or two directories up,
so `apps/mglsp/mglsp` and a root `mglsp` both find the root `magnesium`), and `magnesium` on `PATH`.
The library directory (the one that contains `std/`) is found as the compiler finds it: the `libDir`
option, `--lib`, `MAGNESIUM_LIB`, then `lib/`, `../lib/magnesium/` or `../lib/` next to the
compiler. Without a compiler there are no diagnostics; without a library, `import "std/..."` is not
followed (the server says so in the editor's log).

## Features

| Feature | LSP method | What it does |
| --- | --- | --- |
| Diagnostics | `textDocument/publishDiagnostics` | The compiler's errors (all of them, when the compiler reports several), with the compiler's message and position, for the text in the editor, saved or not |
| Go to definition | `textDocument/definition` | Functions, methods (`Type.name`), structs, fields, enums and their members, type aliases, constants, globals, locals, parameters, loop variables; an `import` string goes to the file |
| Hover | `textDocument/hover` | The signature (a function's header, a struct or enum declaration, a variable with its type, an enum member with its value) and the comment written above the declaration or beside it on the same line |
| Outline | `textDocument/documentSymbol` | The file's declarations, with fields under their struct and members under their enum |
| Workspace symbols | `workspace/symbol` | Declarations, fields and members of every `.mg` file in the workspace folders, by part of the name, ignoring case |
| Completion | `textDocument/completion` | After `x.`: fields and methods of `x`'s struct (through a pointer too), members after `EnumName.`, functions after `StructName.`, `len` and `ptr` of slices and arrays. Elsewhere: the locals in scope, every name of the program, built-ins, types and keywords. Inside `import "`: the std modules and the files next to the document |
| Signature help | `textDocument/signatureHelp` | Inside a call's parentheses (also an unclosed one): the function's signature, its comment, and the parameter the cursor is at; a method called as `v.m(...)` is shown without its receiver, a function value by its type |
| References | `textDocument/references` | Every use of a name: locals in their function, everything else in the program and in every workspace file whose program includes the declaration |
| Rename | `textDocument/rename`, `prepareRename` | The same occurrences, as one edit; refuses keywords, built-ins and names that are not identifiers |
| Formatting | `textDocument/formatting` | mgfmt's output, with mgfmt's own guarantees (same tokens, same comments, stable); nothing for a file that does not parse |

**Types in hover and completion** are worked out by simple local inference: declared types,
initializers (`let p = &points[i];`, `let v = VecI64.new();`, `let n = s.len;`), field and method
results, indexing, `*`, `&`, `as`, `try`, struct literals. Where that is not enough (an untyped `const` used
in arithmetic, say), hover shows the declaration without a type and `x.` offers nothing rather than
guessing.

**Positions** are UTF-16 code units, as LSP specifies, unless the editor offers UTF-8 (LSP 3.17
`general.positionEncodings`), which mglsp then prefers. The compiler counts bytes; mglsp converts.

## Editors

None of these setups has been tried in the editor itself (there was none to run where mglsp was
written); the server has been tested with scripted sessions and with the JSON-RPC library that
VS Code's client is built on (see [How it is tested](#how-it-is-tested)).

### Visual Studio Code

The extension in [`editors/vscode`](../editors/vscode/README.md) starts mglsp for `.mg` files. Its
client uses the `vscode-languageclient` package, which is not stored in the repository:

```sh
cd editors/vscode
npm install                 # fetches vscode-languageclient into node_modules/
ln -s "$PWD" ~/.vscode/extensions/magnesium-lang.magnesium-0.4.0
```

Then reload the window. Settings (File > Preferences > Settings, search for "magnesium"):

| Setting | Default | |
| --- | --- | --- |
| `magnesium.server.path` | `mglsp` | The server executable (a name on `PATH`, or a full path) |
| `magnesium.server.args` | `[]` | Extra arguments |
| `magnesium.server.enable` | `true` | Start the server at all |
| `magnesium.compiler.path` | empty | The compiler for diagnostics (default: found as described above) |
| `magnesium.libDir` | empty | The library directory |
| `magnesium.trace.server` | `off` | `messages` or `verbose` logs the traffic in the Output panel |

**Magnesium: Restart Language Server** in the command palette restarts it (after rebuilding mglsp,
for example). Without `npm install` the extension still highlights; it shows a warning instead of
starting the server.

### Neovim

Neovim 0.11 and later:

```lua
vim.lsp.config('mglsp', {
  cmd = { 'mglsp' },                 -- or the full path to the executable
  filetypes = { 'magnesium' },
  root_markers = { '.git' },
  -- init_options = { compiler = '/path/to/magnesium' },
})
vim.lsp.enable('mglsp')
```

Older versions (0.8 to 0.10):

```lua
vim.api.nvim_create_autocmd('FileType', {
  pattern = 'magnesium',
  callback = function(args)
    vim.lsp.start({
      name = 'mglsp',
      cmd = { 'mglsp' },
      root_dir = vim.fs.dirname(vim.fs.find({ '.git' }, { upward = true, path = args.file })[1]),
    })
  end,
})
```

Both need the `magnesium` filetype, which the files in `editors/vim` provide (see
[editor support](../editors/README.md)); without them, add `vim.filetype.add({ extension = { mg = 'magnesium' } })`.
Then `gd`, `K`, `<C-x><C-o>`, `:lua vim.lsp.buf.format()`, `:lua vim.lsp.buf.rename()` and
`:lua vim.lsp.buf.references()` work as with any server.

### Vim

Vim has no built-in LSP client. With [vim-lsp](https://github.com/prabirshrestha/vim-lsp):

```vim
if executable('mglsp')
  augroup mglsp
    autocmd!
    autocmd User lsp_setup call lsp#register_server({
          \ 'name': 'mglsp',
          \ 'cmd': {server_info -> ['mglsp']},
          \ 'allowlist': ['magnesium'],
          \ })
  augroup END
endif
```

With Vim 9's [yegappan/lsp](https://github.com/yegappan/lsp):

```vim
call LspAddServer([#{name: 'mglsp', filetype: ['magnesium'], path: 'mglsp', args: []}])
```

### Other editors

Any LSP client works the same way: the command is `mglsp`, the transport is standard input and
output, the language is files ending in `.mg`. For example Helix (`languages.toml`):

```toml
[language-server.mglsp]
command = "mglsp"

[[language]]
name = "magnesium"
scope = "source.magnesium"
file-types = ["mg"]
roots = [".git"]
comment-token = "//"
language-servers = ["mglsp"]
```

and Emacs with eglot, given a major mode for `.mg` files (none comes with Magnesium; a mode derived
from `c-mode` will do): `(add-to-list 'eglot-server-programs '(magnesium-mode "mglsp"))`.

## How it works

The server is one loop: read a message, answer it, read the next. Everything a message needs (its
JSON, the files it reads, their tokens and syntax trees) is allocated from an arena that is emptied
afterwards; only the open documents and the settings live on the heap. So memory does not grow with
the number of requests, only with the size of the largest one (and the arena gives back what it
holds beyond 32 MB).

| File | Lines | |
| --- | --- | --- |
| `mglsp.mg` | 460 | The main loop, initialization, document notifications, dispatching requests |
| `server.mg` | 570 | Reading and writing messages (`Content-Length` framing), open documents, URIs, UTF-16/UTF-8 positions |
| `json.mg` | 560 | A JSON reader (into the arena) and writer |
| `syntax.mg` | 972 | A lexer and parser that never give up (below) |
| `sema.mg` | 1,250 | Programs, imports, symbol tables, scopes, name resolution, type inference |
| `features.mg` | 1,150 | Symbols, definition, hover, completion, signature help, references, rename |
| `check.mg` | 670 | Diagnostics from the compiler; formatting through mgfmt |

**Parsing half-typed code.** mgfmt's lexer and parser stop at the first error, as the compiler
does. mglsp has its own lexer and parser (`syntax.mg`) that build the same tokens and the same tree
but never stop: a missing token is assumed, an unterminated string ends with its line, a statement
that cannot start is skipped one token at a time, and a keyword that can only begin a top-level
declaration (`fn name`, `struct`, `enum`, `import`, `const`, or `var`/`type` in column 1) closes the
blocks left open, because the `}` was probably not typed yet. So in

```text
fn area(s: *Shape) f64 {
    return s.

fn main() { ... }
```

`s.` still completes the fields of `Shape`, and everything in `main` still resolves. Like the
compiler, the parser refuses code nested more than 1500 levels deep (it then ignores the rest of the
file), so nothing that walks the tree can run out of stack.

**Programs.** For each request, the document's program is what the compiler would compile: std/core,
the document, and every file it imports, transitively, found exactly as `resolve_import()` in
`src/parse.c` finds them. A file open in the editor is read from the editor, not from disk. Each
file gets a table of its top-level names; a program looks a name up in its files in order, which
mirrors the compiler's single global namespace. A file without `fn main` can be a part of a program
that uses names the file does not import itself (`apps/mgdis/elf.mg` calls functions of `image.mg`,
which only `mgdis.mg` imports); when a file with `main` in the same directory includes it, names are
looked up in that program instead. Locals are found by walking the function's blocks
up to the cursor (a `let` is visible after its declaration; a loop variable inside its body; the
names a `match` arm's patterns bind in its guard and block; those of `if x is V(a)` and
`while x is V(a)` in the body). The functions written in an `impl` are filed as methods of the
impl's type (`Circle.area`), so definition, hover and completion find them like methods declared
with `fn Circle.area`, and a function inside a trait or an impl has its parameters and locals like
any other; a trait's name is a top-level name (shown as `trait Name`).

**Diagnostics.** When a document has been opened, changed or saved and the editor has then been
quiet for 300 ms, the compiler checks the document's text. A compiler with the `check` command
runs `magnesium check FILE --stdin` with the editor's text on its standard input: no code is
generated, no `main` is needed, imports are found next to the document, and up to 20 errors come
back, each with its "did you mean" help, which mglsp adds to the message. A file without `main`
that belongs to a program next to it (see Programs above) is checked inside that program:
`magnesium check ROOT --stdin-for FILE` puts the editor's text in place of the file wherever the
program imports it, and the errors in the file are shown. With an older compiler,
the text is written to a private temporary directory, with every `import` string replaced by a path
that leads from there to the file it meant, and `magnesium build FILE -o /dev/null` checks that copy
(its complaint that a library file has no `main` is dropped). Errors in the document become
diagnostics at the compiler's line and column (converted to UTF-16); an error in an imported file
is shown on the `import` line that leads to it. The compiler gets 10 seconds, and its output is read
through a pipe with a timeout, so a compiler that hangs cannot hang the server. Saving a document
re-checks all open documents, since they may import it.

## Limits

- Diagnostics are as good as the compiler's: with a compiler that stops at the first error (one
  without `check`), only that error is shown; after a syntax error the compiler reports no type
  errors.
- Type inference is local and simple (see above), and untyped numeric constants in expressions are
  not followed. The parser reads generics and modules (`fn f[T]`, `Vec[i64]`, `import "x" as m;`,
  `priv`) like the compiler, but the semantic layer (`sema.mg`) predates them and was not extended:
  it does not substitute type arguments, and does not resolve `m.name` through a module name. It
  also reads unions, `packed` and `align(N)` declarations and `asm` blocks (the operands' expressions
  are ordinary code to it, the assembly text a string): a union is shown like a struct, and
  hover and completion know nothing about registers or instructions. Tuples and closures are read
  like the compiler reads them: closure parameters, local functions (which are visible in their own
  bodies) and the names of `let (a, b) = ...`, `for (k, v) in ...` and tuple patterns are found by
  definition, hover, completion, references and rename; hover shows no type for the names of a tuple
  pattern. A local `fn` written in column 1 is taken for a top-level declaration by the tolerant
  parser (its recovery rule for a missing `}`), as the formatter would never write it. Rename refuses a variable that
  names an asm operand implicitly (`in(reg) x`, referred to as `{x}` in the text, which rename does
  not edit); name the operand (`x = in(reg) x`) and the variable can be renamed.
- References, rename and workspace symbols search the workspace folders' `.mg` files (at most 5,000,
  in at most 20,000 directories, skipping hidden directories and `node_modules`), each file inside
  its own program; the folders are walked again for each such request. A name used only through a string (there is no reflection) is not found, nor are uses
  in files outside the workspace folders that are not open.
- With a compiler that has `check` but not `--stdin-for`, a part of a larger program that relies on
  names it does not import is checked on its own, which reports those names as undefined (although
  navigation finds them).
- An `import` of a file that does not exist yet is not followed until it exists and is saved.
- Range formatting, semantic highlighting, code actions and inlay hints are not implemented.
- Text documents are synchronized whole (`TextDocumentSyncKind.Full`); a client that sends
  incremental changes anyway is handled too.

## How it is tested

`tests/check_lsp.sh` builds mglsp and runs `tests/lsp/check_lsp.py` (Python 3, standard library
only), which starts the server and talks to it the way an editor does. Expected answers are exact:
positions are computed from the text of real repository files (`examples/shapes.mg`, `lib/std/*.mg`,
`apps/mgfmt/*.mg`), so the checks survive unrelated edits. The groups:

| Group | Checks |
| --- | --- |
| lifecycle | `initialize` capabilities, `shutdown`/`exit` and the exit status, errors for requests before `initialize` and after `shutdown`, unknown methods, invalid JSON and bad ids; header framing (other headers, any case, two messages in one write, a message in 7-byte pieces) |
| symbols | The outline of `examples/shapes.mg` (tree and flat), ranges; workspace symbols |
| definition | 29 cases: every kind of name, across imports, into `lib/std`, through fields and method calls |
| hover | Signatures, inferred types, comments above and beside declarations, enum values, built-ins |
| completion | Members after `.` for structs, pointers, chains, calls, casts, enums, slices, arrays; names in scope; nothing in comments and strings; modules in `import` |
| signature | The active parameter in calls, method calls (without the receiver), calls through function values, unclosed calls |
| parser | mglsp's parser reads every repository file that mgfmt accepts exactly as mgfmt's parser does: the same tokens and the same tree, node for node, with no repairs (`tests/lsp/parsecmp.mg`) |
| references | Locals, fields, methods, enum members; workspace-wide uses of library functions, compared with an independent search of every `.mg` file in the repository |
| rename | Edits, refusals; the renamed `examples/shapes.mg` still builds and prints the same |
| formatting | The same text as the `mgfmt` executable; no edit for formatted files; null for syntax errors |
| diagnostics | The compiler's errors for unsaved text (compared with running the compiler), UTF-16 columns after non-ASCII text, errors in imported files, files without `main`, untitled documents, clearing on close |
| encoding | UTF-16 and UTF-8 positions with accents, CJK and emoji; positions inside a character or past a line end |
| multidoc | Unsaved text of an imported document, 30 documents at once |
| recovery | A dangling `self.`, a missing `}`, an unterminated string, garbage between declarations, 5,000 nested parentheses and blocks, 20,000-long chains, NUL bytes |
| fuzz | Random edits of repository files (deletions, inserted tokens and pieces of other files, swapped and duplicated lines, odd characters), each followed by a random request: every request must be answered and the server's memory must stay bounded |

The whole run is repeated with the heap in strict mode (`MG_HEAP=strict`: canaries, poisoning,
double-free detection; the server stops on any error it detects). The suite also passes on Linux
(in Docker). Separately, a session driven by `vscode-languageserver-protocol` (the library under
VS Code's client) was run against the server: initialize, hover, definition, completion, outline,
formatting, diagnostics and shutdown all worked. The VS Code extension, Neovim and Vim setups have
not been tried in those editors.
