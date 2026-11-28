# Editor support for Magnesium

| Editor | Directory | What you get |
| --- | --- | --- |
| Visual Studio Code (and VSCodium, Cursor, and other editors that load VS Code extensions) | [`vscode/`](vscode/README.md) | Syntax highlighting, `//` and `/* */` comment toggling, bracket matching and auto-closing, indentation after `{` |
| Vim and Neovim | `vim/` | Syntax highlighting, `.mg` file detection, `commentstring` for commenting plugins, C-style indentation |

Both highlight the keywords (including `type` when it starts a type alias), the primitive types and the `[]` of slice types, the built-in functions (`print`, `assert`, `syscall`, ...), the range operators `..` and `..=`, the `len` and `ptr` of slices and arrays, the constants `true`, `false`, `null`, `undefined`, `OS_MACOS`, `OS_LINUX`, numbers in every base, strings with their escape sequences (and invalid escapes as errors), character literals, comments, function names in declarations (including `Type.method`), and struct and enum names. VS Code also colours calls, `ALL_CAPS` constants and capitalized type names.

There is no language server, so there is no completion, go-to-definition or error checking in the editor; run `./magnesium build` for errors (they come as `file:line:col: error: ...`, which most editors can jump to).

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

The Vim files were tested with Vim 9.0 in headless mode, for version 0.2.0 of the language: the filetype is detected, `commentstring` is set, and 31 probes (keywords, types, numbers, strings, escapes, characters, comments, declarations, type aliases, slice types, `assert`, `.len`, `..=`, and `type` used as an ordinary variable name) get the expected highlight groups. They have not been tried in Neovim.
