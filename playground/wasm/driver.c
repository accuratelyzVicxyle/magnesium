// Magnesium playground - the compiler driver used by the WebAssembly build.
//
// It replaces src/main.c in the playground build (scripts/build-playground.sh) and
// runs as a WASI command inside the browser, one fresh instance per compile:
//
//   mgplay <file.mg> [--target macos|linux] [-g] [--strip] [--unchecked] [--no-std]
//
// Environment: MAGNESIUM_LIB (default /lib), MGPLAY_CWD (working directory, default /).
//
// Unlike `magnesium build` it does everything one compile can give the page at once:
//
//   /out/prog        the executable (exactly the bytes `magnesium build` writes)
//   /out/listing.s   the assembly listing (`magnesium asm`), made by the same back-end run
//   /out/meta.txt    where the code is and which source line each piece came from:
//                      text_addr <hex>        virtual address of the first code byte
//                      code_len <n>
//                      file <index> <path>    one per source file, 1-based
//                      line <off> <file> <n>  code offset where a source line starts
//
// It uses only the compiler's public interface (src/magnesium.h); the standard
// library comes from the in-memory file system the JavaScript side provides.
// Errors end the instance through fatal()/error_at() -> exit(1), exactly as in the CLI.
#include "../../src/magnesium.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    const char *input = NULL;
    bool no_std = false;
    g_target_os = OS_LINUX;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "--target") && i + 1 < argc) {
            const char *t = argv[++i];
            if (!strcmp(t, "macos")) g_target_os = OS_MACOS;
            else if (!strcmp(t, "linux")) g_target_os = OS_LINUX;
            else fatal("unknown target `%s` (expected `macos` or `linux`)", t);
        } else if (!strcmp(a, "--no-std")) no_std = true;
        else if (!strcmp(a, "--strip")) g_strip = true;
        else if (!strcmp(a, "--unchecked")) g_unchecked = true;
        else if (!strcmp(a, "--no-inline")) g_no_inline = true;
        else if (!strcmp(a, "-g")) g_debug = true;
        else if (a[0] == '-') fatal("unknown option `%s`", a);
        else if (!input) input = a;
        else fatal("unexpected argument `%s`", a);
    }
    if (!input) fatal("no input file");
    // the working directory ends up in the -g debug information (DW_AT_comp_dir)
    const char *cwd = getenv("MGPLAY_CWD");
    if (cwd && *cwd && chdir(cwd) != 0) fatal("cannot change to `%s`", cwd);
    g_source_name = input;
    if (g_debug) g_no_inline = true; // as in main.c

    const char *lib = getenv("MAGNESIUM_LIB");
    g_lib_dir = lib && *lib ? lib : "/lib";
    Program prog = {0};
    if (!no_std) parse_file(&prog, sfmt("%s/std/core.mg", g_lib_dir), NULL);
    parse_file(&prog, input, NULL);
    gen_module(&prog);
    if (g_mod.main_fn < 0) fatal("`%s` has no `main` function", input);
    backend_run(true); // with the listing; the machine code is the same either way
    write_executable("/out/prog");

    FILE *f = fopen("/out/listing.s", "wb");
    if (!f) fatal("cannot write `/out/listing.s`");
    fputs(g_asm.s ? g_asm.s : "", f);
    fclose(f);

    f = fopen("/out/meta.txt", "wb");
    if (!f) fatal("cannot write `/out/meta.txt`");
    fprintf(f, "text_addr %llx\ncode_len %d\n", (unsigned long long)g_text_addr, g_code_len);
    for (int i = 0; i < g_ndbg_files; i++) fprintf(f, "file %d %s\n", i + 1, g_dbg_files[i]);
    for (int i = 0; i < g_nlines; i++) fprintf(f, "line %d %d %d\n", g_lines[i].off, g_lines[i].file, g_lines[i].line);
    fclose(f);
    return 0;
}
