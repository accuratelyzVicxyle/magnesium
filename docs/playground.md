# The browser playground

The playground is a web page where you type Magnesium and watch the compiler's output change as you type: the x86-64 instructions for every source line, and every byte of the Linux or macOS executable it writes. The compiler itself runs in your browser, compiled to WebAssembly, so nothing is sent to a server and nothing needs to be installed. It is published from this repository with GitHub Pages ([.github/workflows/pages.yml](../.github/workflows/pages.yml)).

## Using it

- **Editor.** Type, or pick a program from **Examples**. Every edit is compiled about a third of a second after you stop typing. The program is kept in your browser's storage between visits.
- **Diagnostics.** Errors appear under the editor exactly as the command-line compiler prints them; click the location to jump to it. While the program has an error, the panes on the right keep the last good build.
- **Assembly.** The listing `magnesium asm` prints, grouped by the source line each instruction came from, with its address and machine-code bytes. Put the cursor on a line of your program to highlight its instructions; click an instruction to find its source line and its bytes in the executable. Runtime and library functions are hidden until you tick **library code**.
- **Executable.** A hex dump of the file the compiler wrote, coloured by what each byte is: headers, program headers or load commands, code, strings and constants, data, debug and unwind tables, the symbol and string tables, padding. The side bar lists the file layout and the symbols; click one to jump there. Point at a byte to see its section, its symbol and, in code, its instruction. On a phone the dump shows 8 bytes per row.
- **Target.** **Linux** writes an ELF executable, **macOS** a Mach-O one, as `--target` does.
- **Options.** `-g` (line tables, no inlining), `--unchecked`, `--strip` and `--no-std`, as on the command line. `examples/tiny.mg` turns `--no-std` on by itself.
- **Download** saves the executable as `main`. Run it with `chmod +x main && ./main` on an x86-64 machine with that operating system (on Apple Silicon Macs through Rosetta). macOS may refuse a file downloaded by a browser; `xattr -d com.apple.quarantine main` lets it run.
- **Share** puts the program, the target and the options into the address (after `#`) and copies it. The program is compressed (deflate) and base64url-encoded, so a typical example gives a link of a few thousand characters. The part after `#` is never sent to a web server.

Programs are not run in the browser: the playground shows what the compiler produces. Download the executable to run it.

## Building and testing it

```sh
scripts/build-playground.sh            # writes build/playground/ (a static site)
python3 -m http.server -d build/playground 8000    # then open http://localhost:8000/
scripts/build-playground.sh --test     # build, then the node tests
node playground/test/browser.mjs       # the page in headless Chrome (CHROME=path to choose one)
```

The build needs [wasi-sdk](https://github.com/WebAssembly/wasi-sdk) (clang, wasm-ld and the WASI C library). Point `WASI_SDK_PATH` at an installed one, or let the script download the pinned release (version 34, checked against its SHA-256) into `build/wasi-sdk/`. Nothing it builds or downloads is committed: GitHub Actions builds the site on every push to `main`. The page must be served over HTTP (it loads a module worker and the `.wasm` file); opening `index.html` from disk does not work.

| Test | What it checks |
| --- | --- |
| `node playground/test/run.mjs` | Every program in `examples/` and `tests/cases/`, for Linux and macOS, normally and with `-g` (plus `--strip`, `--unchecked` and `--no-std` cases), compiled in WebAssembly, is byte-identical to what the native `./magnesium` writes; every program in `tests/errors/` is rejected with the same diagnostics. The listing lines up exactly with the machine code, instruction boundaries agree with `objdump -d`, the file-layout parser covers every byte and finds the symbols `nm` finds, share links round-trip, and highlighting keeps every character. `--quick` checks a sixth of the programs. |
| `node playground/test/browser.mjs` | In headless Chrome: the page loads and compiles; cursor, listing and hex view are linked; errors are shown and located; the macOS target gives a Mach-O; examples load; a share link opens the same program, target and options in a new tab; dark and light themes; the phone layout has no sideways scrolling. `--shots DIR` saves screenshots. |

## How it works

| File | |
| --- | --- |
| `scripts/build-playground.sh` | Compiles `src/*.c` (all but `main.c`) with `playground/wasm/driver.c` to `magnesium.wasm`, a WASI command; writes `std.js` (the standard library) and `examples.js`; copies the page. |
| `playground/wasm/driver.c` | The compiler driver for the browser, in place of `src/main.c`. It takes the same options as `magnesium build`, runs the back end once with the listing on, and writes three files: the executable, the listing, and `meta.txt` (the code's address and the source line table, `g_lines`). It uses only `src/magnesium.h`, so the compiler sources need no changes for the WebAssembly build. |
| `playground/compiler.js` | Runs `magnesium.wasm` with a small WASI implementation over an in-memory file system (the library under `/lib/std`, the program as `/main.mg`, output under `/out`). Every compile gets a fresh instance: the compiler keeps its state in globals and stops at the first error with `exit(1)`, which ends the instance. Works in browsers and in node. |
| `playground/worker.js` | Compiles in a Web Worker so typing never waits for the compiler. |
| `playground/x86len.js` | An x86-64 instruction-length decoder. The listing has one line per instruction but no addresses; walking the code with it gives each line its address and bytes. |
| `playground/listing.js` | Pairs listing lines with code offsets and the line table with source lines. |
| `playground/exefmt.js` | Reads ELF and Mach-O headers, sections, segments and symbol tables for the hex view. |
| `playground/share.js` | Share links: `#z=<deflate-raw, base64url>&t=macos&o=g,unchecked,strip,nostd` (`#s=` for uncompressed text, written where the browser has no `CompressionStream`). |
| `playground/highlight.js` | Syntax highlighting for Magnesium (the rules of `editors/vscode`) and for the listing. |
| `playground/app.js`, `index.html`, `style.css` | The page: no framework, no dependencies, no requests to other sites. |

`magnesium.wasm` is about 1,280 KB (241 KB compressed). The whole site is about 1,870 KB (404 KB compressed), most of the rest being the standard library and the examples as text. The compiler recovers from errors with `setjmp`/`longjmp` (to report several errors per compile), which the WebAssembly build implements with WebAssembly's exception-handling instructions: current Chrome, Firefox, Safari and node support them. A compile takes roughly 50 to 400 ms, a few times slower than the native compiler.
