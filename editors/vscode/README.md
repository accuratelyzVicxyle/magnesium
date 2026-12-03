# Magnesium for Visual Studio Code

An extension for `.mg` files: syntax highlighting (a TextMate grammar), comment toggling (`Ctrl+/` or `Cmd+/` for `//`, `Shift+Alt+A` for `/* */`), bracket matching and auto-closing, indentation after `{`, and a client for [mglsp](../../docs/mglsp.md), the Magnesium language server: the compiler's errors as you type, completion, signature help, go to definition, hover, outline, workspace symbols, references, rename and formatting.

| File | |
| --- | --- |
| `package.json` | Declares the `magnesium` language for the `.mg` extension, the grammar, the settings, the restart command, and the one dependency (`vscode-languageclient`) |
| `extension.js` | Starts `mglsp` for `.mg` files and connects it to VS Code |
| `language-configuration.json` | Comments, brackets, auto-closing pairs, indentation, what counts as a word |
| `syntaxes/magnesium.tmLanguage.json` | The highlighting grammar (scope `source.magnesium`) |

## The language server

Build the server and fetch the client library (it is not stored in the repository; `node_modules/` is ignored):

```sh
./magnesium build apps/mglsp/mglsp.mg -o mglsp
cd editors/vscode && npm install
```

Then either put `mglsp` on your `PATH` or set **`magnesium.server.path`** to its full path. The other settings (`magnesium.server.args`, `magnesium.server.enable`, `magnesium.compiler.path`, `magnesium.libDir`, `magnesium.trace.server`) and how mglsp finds the compiler and the library are described in [docs/mglsp.md](../../docs/mglsp.md#visual-studio-code). **Magnesium: Restart Language Server** restarts it. Without `npm install`, highlighting still works and the extension shows a warning instead of starting the server.

## Installing it locally

The extension is not published on the Marketplace. Install it from this directory:

**Option 1: link it into your extensions folder** (changes to the files take effect after reloading the window):

```sh
# macOS and Linux
ln -s "$PWD/editors/vscode" ~/.vscode/extensions/magnesium-lang.magnesium-0.4.0
```

On Windows, copy the directory to `%USERPROFILE%\.vscode\extensions\magnesium-lang.magnesium-0.4.0` instead. For VSCodium the folder is `~/.vscode-oss/extensions`. Then run **Developer: Reload Window** from the command palette.

**Option 2: build a `.vsix` package** and install that (after `npm install`, so that the client library is packed):

```sh
cd editors/vscode
npx @vscode/vsce package
code --install-extension magnesium-0.4.0.vsix
```

**Option 3: try it without installing**: open `editors/vscode` in VS Code and press `F5`; a second window opens with the extension loaded.

Open any `.mg` file; the language indicator in the status bar should say **Magnesium**.

## Status

This extension has **not been tested inside VS Code**. The language client (`extension.js`) passes `node --check`, its dependency installs with `npm install`, and the server was driven by `vscode-languageserver-protocol`, the library under the client, through a whole session (see [docs/mglsp.md](../../docs/mglsp.md#how-it-is-tested)); starting it from VS Code itself is untested. For the highlighting, what has been checked for version 0.2.0 of the language: the JSON files parse, and the grammar's regular expressions were applied to every `.mg` file in the repository (205 files: the library, examples, tests, benchmarks and apps; 170,000 tokens) with a small TextMate-style tokenizer in Python. 47 expected highlights pass (declarations, `Type.method` names, type aliases, slice types, `assert`, `.len`/`.ptr`, `..` and `..=`, numbers in every base, escapes, invalid escapes, characters, comments, operators), `type` used as a variable name is left alone, two multi-line cases behave (an unterminated string ends with its line; block comments do not nest), and no keyword outside strings and comments is left unhighlighted. For 0.3.0 the grammar was run again over every `.mg` file (368 files) with another such tokenizer: 28 probes of the new syntax pass (generic declarations and calls, `Type[A, B].method`, generic aliases, `priv` before a declaration but not as a variable name, `try`, `errdefer`, `import ... as`), and all 2,454 function declarations in the repository get their name highlighted. Oniguruma, the regular-expression engine VS Code uses, accepts the same simple syntax, but small differences are possible. Reports and fixes are welcome.

## Scopes

For theme authors: keywords use `keyword.control.magnesium` (control flow), `storage.modifier.magnesium` (`let`, `var`, `const`), `keyword.declaration.*` (`fn`, `struct`, `enum`), `keyword.operator.word.magnesium` (`as`, `sizeof`); declared names use `entity.name.function.magnesium` and `entity.name.type.magnesium`; built-ins `support.function.builtin.magnesium`; primitive types `support.type.primitive.magnesium`; literals the usual `constant.numeric.*`, `constant.character.*`, `string.quoted.double.magnesium`, `constant.language.magnesium`.
