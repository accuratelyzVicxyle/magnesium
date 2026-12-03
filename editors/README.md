# Editor support for Magnesium

| Editor | Directory | What you get |
| --- | --- | --- |
| Visual Studio Code (and VSCodium, Cursor, and other editors that load VS Code extensions) | [`vscode/`](vscode/README.md) | Syntax highlighting, `//` and `/* */` comment toggling, bracket matching and auto-closing, indentation after `{`; with `npm install`, the [mglsp](../docs/mglsp.md) language server (errors as you type, completion, go to definition, hover, references, rename, formatting) |
| Vim and Neovim | `vim/` | Syntax highlighting, `.mg` file detection, `commentstring` for commenting plugins, C-style indentation |

Both highlight the keywords (including `type` when it starts a type alias and `priv` before a declaration), the primitive types and the `[]` of slice types, the built-in functions (`print`, `assert`, `syscall`, ...), the range operators `..` and `..=`, the `len` and `ptr` of slices and arrays, the constants `true`, `false`, `null`, `undefined`, `OS_MACOS`, `OS_LINUX`, numbers in every base, strings with their escape sequences (and invalid escapes as errors), character literals, comments, function names in declarations (including `Type.method` and the generic forms `name[T]` and `Type[T].method`), struct and enum names, `is` where it is a keyword (after an expression, as in `x is Some(v)`), the wildcard `_`, the parameter list of a closure (`|a, b|`, `||`) where an expression starts, the number of a tuple element (`t.0`, `t.0.1`) as a member rather than a float, and the low-level syntax of 0.4.0: `union`, `packed` and `align(N)` where they start a declaration or a field (and nowhere else: all three stay ordinary names), the built-ins `alignof`, `offsetof`, `volatile_load` and `volatile_store`, and `asm x86_64` / `asm aarch64` blocks, whose operand words (`in`, `out`, `inout`, `const`, `clobber`, `nomem`, `reg`, `freg`) and register names are coloured, and whose strings are shown as assembly: the mnemonic (with `lock`/`rep`), registers, numbers, labels, `{operand}` references and `;` or `//` comments. The contextual keywords of traits are coloured too: `trait` and `impl` at the start of a declaration (with the trait's and the type's names), `dyn` in `*dyn Trait` and `Self`. VS Code also colours calls (also explicit generic calls such as `max[i64](...)`), `ALL_CAPS` constants and capitalized type names.

For errors as you type, completion, go to definition, hover, references, rename and formatting, use the language server [mglsp](../docs/mglsp.md) (`./magnesium build apps/mglsp/mglsp.mg -o mglsp`): the VS Code extension starts it, and [docs/mglsp.md](../docs/mglsp.md#editors) shows the setup for Neovim (`vim.lsp.config` or `vim.lsp.start`), Vim (vim-lsp or yegappan/lsp), Helix and Emacs. Without it, run `./magnesium build` for errors (they come as `file:line:col: error: ...`, which most editors can jump to).

## Vim and Neovim

The files follow the standard runtime layout (`ftdetect/`, `ftplugin/`, `syntax/`), so any of these works:

- **Add the directory to the runtime path**, in `~/.vimrc` (or `init.vim`):

  ```vim
  set runtimepath+=/path/to/magnesium/editors/vim
  filetype plugin on
  syntax on
  ```

- **Copy the files** into your own configuration:

  ```sh
  mkdir -p ~/.vim/syntax ~/.vim/ftdetect ~/.vim/ftplugin
  cp editors/vim/syntax/magnesium.vim ~/.vim/syntax/
  cp editors/vim/ftdetect/magnesium.vim ~/.vim/ftdetect/
  cp editors/vim/ftplugin/magnesium.vim ~/.vim/ftplugin/
  ```

  For Neovim, use `~/.config/nvim` instead of `~/.vim`.

- **With a plugin manager** that can load a subdirectory of a repository (for example vim-plug: `Plug 'accuratelyzVicxyle/magnesium', { 'rtp': 'editors/vim' }`).

Vim's built-in rules treat `*.mg` files as Modula-3; `ftdetect/magnesium.vim` overrides that. Check with `:set filetype?`, which should say `filetype=magnesium`.

The Vim files were tested with Vim 9.0 in headless mode, for version 0.2.0 of the language: the filetype is detected, `commentstring` is set, and 31 probes (keywords, types, numbers, strings, escapes, characters, comments, declarations, type aliases, slice types, `assert`, `.len`, `..=`, and `type` used as an ordinary variable name) get the expected highlight groups. For 0.3.0, 18 probes of the new syntax pass as well (generic declarations, `Type[A, B].method`, generic aliases, `priv` before a declaration but not as a variable name, `try`, `errdefer`). For the enums with payloads, `enum Name[T]`, `is` after an expression (and not as a variable name) and `_` were probed in Vim as well. For 0.4.0, 32 more (union, packed and align declarations and fields, `asm` and `union` as variable names, the parts of asm blocks: architecture, operand words, register classes and names, labels, mnemonics with prefixes, `{operand}` references, numbers, comments, AArch64 text, and the new built-ins). The trait keywords (`trait`, `impl ... for`, `*dyn`, `Self`) were not probed in an editor; their patterns follow those of `type` and `priv`. They have not been tried in Neovim. The VS Code grammar's regular expressions were checked to compile; it has not been tried in VS Code itself for 0.4.0.
