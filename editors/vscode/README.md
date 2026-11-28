# Magnesium for Visual Studio Code

A minimal extension for `.mg` files: syntax highlighting (a TextMate grammar), comment toggling (`Ctrl+/` or `Cmd+/` for `//`, `Shift+Alt+A` for `/* */`), bracket matching and auto-closing, and indentation after `{`. It contains no code, only these three files:

| File | |
| --- | --- |
| `package.json` | Declares the `magnesium` language for the `.mg` extension and the grammar |
| `language-configuration.json` | Comments, brackets, auto-closing pairs, indentation, what counts as a word |
| `syntaxes/magnesium.tmLanguage.json` | The highlighting grammar (scope `source.magnesium`) |

## Installing it locally

The extension is not published on the Marketplace. Install it from this directory:

**Option 1: link it into your extensions folder** (changes to the files take effect after reloading the window):

```sh
# macOS and Linux
ln -s "$PWD/editors/vscode" ~/.vscode/extensions/magnesium-lang.magnesium-0.2.0
```

On Windows, copy the directory to `%USERPROFILE%\.vscode\extensions\magnesium-lang.magnesium-0.2.0` instead. For VSCodium the folder is `~/.vscode-oss/extensions`. Then run **Developer: Reload Window** from the command palette.

**Option 2: build a `.vsix` package** and install that:

```sh
cd editors/vscode
npx @vscode/vsce package
code --install-extension magnesium-0.2.0.vsix
```

`vsce` asks for confirmation because there is no license file (the project has not chosen a license yet).

**Option 3: try it without installing**: open `editors/vscode` in VS Code and press `F5`; a second window opens with the extension loaded.

Open any `.mg` file; the language indicator in the status bar should say **Magnesium**.

## Status

This extension has **not been tested inside VS Code**. What has been checked, for version 0.2.0 of the language: the three JSON files parse, and the grammar's regular expressions were applied to every `.mg` file in the repository (205 files: the library, examples, tests, benchmarks and apps; 170,000 tokens) with a small TextMate-style tokenizer in Python. 47 expected highlights pass (declarations, `Type.method` names, type aliases, slice types, `assert`, `.len`/`.ptr`, `..` and `..=`, numbers in every base, escapes, invalid escapes, characters, comments, operators), `type` used as a variable name is left alone, two multi-line cases behave (an unterminated string ends with its line; block comments do not nest), and no keyword outside strings and comments is left unhighlighted. Oniguruma, the regular-expression engine VS Code uses, accepts the same simple syntax, but small differences are possible. Reports and fixes are welcome.

## Scopes

For theme authors: keywords use `keyword.control.magnesium` (control flow), `storage.modifier.magnesium` (`let`, `var`, `const`), `keyword.declaration.*` (`fn`, `struct`, `enum`), `keyword.operator.word.magnesium` (`as`, `sizeof`); declared names use `entity.name.function.magnesium` and `entity.name.type.magnesium`; built-ins `support.function.builtin.magnesium`; primitive types `support.type.primitive.magnesium`; literals the usual `constant.numeric.*`, `constant.character.*`, `string.quoted.double.magnesium`, `constant.language.magnesium`.
