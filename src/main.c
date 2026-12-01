// Magnesium compiler - command line driver.
//
//   magnesium build prog.mg [-o out]   compile to a native executable
//   magnesium run   prog.mg [args...]  compile and run
//   magnesium asm   prog.mg            print the generated assembly
#include "magnesium.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach-o/dyld.h>
#define HOST_OS OS_MACOS
#else
#define HOST_OS OS_LINUX
#endif
#if defined(__aarch64__) || defined(__arm64__)
#define HOST_ARCH ARCH_AARCH64
#else
#define HOST_ARCH ARCH_X86_64
#endif

static void usage(FILE *f) {
    fprintf(f,
            "Magnesium " MG_VERSION " - a low-level language that compiles straight to machine code\n"
            "\n"
            "usage:\n"
            "  magnesium build <file.mg> [options]   compile to a native executable\n"
            "  magnesium run   <file.mg> [args...]   compile and run\n"
            "  magnesium asm   <file.mg> [options]   print the generated assembly\n"
            "  magnesium check <file.mg> [--stdin]   only check the program for errors (--stdin: its text\n"
            "                                        comes from standard input; --stdin-for <path>: the\n"
            "                                        text of <path>, wherever the program imports it)\n"
            "\n"
            "options:\n"
            "  -o <path>               output path (default: the source name without .mg)\n"
            "  --target macos|linux    operating system to build for (default: this one)\n"
            "  --arch x86_64|aarch64   processor to build for (default: x86_64; aarch64: Linux tested under emulation, macOS untested)\n"
            "  --no-std                do not load the standard library (lib/std/core.mg)\n"
            "  -g                      add debug information (source lines for gdb, lldb, objdump)\n"
            "  --strip                 leave out the symbol table and section names\n"
            "  --unchecked             no run-time bounds checks on arrays and slices (assert still runs)\n"
            "  --no-vectorize          do not turn loops over arrays into SIMD code (for comparison)\n"
            "  --max-errors <n>        report at most n errors (default 20, 0: no limit)\n"
            "\n"
            "environment:\n"
            "  MAGNESIUM_LIB               directory searched by `import` (default: lib/ next to the compiler)\n");
}

static bool is_dir(const char *p) {
    struct stat st;
    return stat(p, &st) == 0 && S_ISDIR(st.st_mode);
}

static const char *find_lib_dir(void) {
    const char *env = getenv("MAGNESIUM_LIB");
    if (env && *env) return env;
    char exe[PATH_MAX] = {0}, real[PATH_MAX];
#ifdef __APPLE__
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) != 0) exe[0] = 0;
#else
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (n < 0) exe[0] = 0;
#endif
    if (exe[0] && realpath(exe, real)) {
        char *slash = strrchr(real, '/');
        if (slash) {
            *slash = 0;
            const char *cands[] = {sfmt("%s/lib", real), sfmt("%s/../lib/magnesium", real), sfmt("%s/../lib", real)};
            for (int i = 0; i < 3; i++)
                if (is_dir(sfmt("%s/std", cands[i]))) return cands[i];
        }
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 2 || !strcmp(argv[1], "help") || !strcmp(argv[1], "--help") || !strcmp(argv[1], "-h")) {
        usage(argc < 2 ? stderr : stdout);
        return argc < 2;
    }
    if (!strcmp(argv[1], "version") || !strcmp(argv[1], "--version")) {
        printf("magnesium " MG_VERSION "\n");
        return 0;
    }
    const char *cmd = argv[1];
    bool do_run = !strcmp(cmd, "run"), do_asm = !strcmp(cmd, "asm"), do_check = !strcmp(cmd, "check"), from_stdin = false;
    if (!do_run && !do_asm && !do_check && strcmp(cmd, "build") != 0) {
        fprintf(stderr, "magnesium: unknown command `%s`\n\n", cmd);
        usage(stderr);
        return 1;
    }

    const char *input = NULL, *output = NULL;
    bool no_std = false;
    int run_args = argc;
    g_target_os = HOST_OS;

    for (int i = 2; i < argc; i++) {
        const char *a = argv[i];
        if (input && do_run) { // everything after the source file goes to the program
            run_args = !strcmp(a, "--") ? i + 1 : i;
            break;
        }
        if (!strcmp(a, "-o") && i + 1 < argc) output = argv[++i];
        else if (!strcmp(a, "--target") && i + 1 < argc) {
            const char *t = argv[++i];
            if (!strcmp(t, "macos")) g_target_os = OS_MACOS;
            else if (!strcmp(t, "linux")) g_target_os = OS_LINUX;
            else fatal("unknown target `%s` (expected `macos` or `linux`)", t);
        } else if (!strcmp(a, "--arch") && i + 1 < argc) {
            const char *t = argv[++i];
            if (!strcmp(t, "x86_64")) g_target_arch = ARCH_X86_64;
            else if (!strcmp(t, "aarch64")) g_target_arch = ARCH_AARCH64;
            else fatal("unknown architecture `%s` (expected `x86_64` or `aarch64`)", t);
        } else if (!strcmp(a, "--no-std")) no_std = true;
        else if (!strcmp(a, "--strip")) g_strip = true;
        else if (!strcmp(a, "--unchecked")) g_unchecked = true;
        else if (!strcmp(a, "--no-inline")) g_no_inline = true;
        else if (!strcmp(a, "--no-vectorize")) g_no_vectorize = true;
        else if (!strcmp(a, "-g")) g_debug = true;
        else if (!strcmp(a, "--strict-asm")) g_strict_asm = true;
        else if (!strcmp(a, "--max-errors") && i + 1 < argc) g_max_errors = atoi(argv[++i]);
        else if (!strcmp(a, "--stdin") && do_check) from_stdin = true;
        else if (!strcmp(a, "--stdin-for") && do_check && i + 1 < argc) from_stdin = true, g_stdin_name = argv[++i];
        else if (a[0] == '-') fatal("unknown option `%s`", a);
        else if (!input) input = a;
        else fatal("unexpected argument `%s`", a);
    }
    if (!input) fatal("no input file");
    g_source_name = input;
    if (g_debug) g_no_inline = true; // keep each function intact so breakpoints and backtraces match the source
    if (do_run && g_target_os != HOST_OS) fatal("`run` cannot execute a program built for another operating system");
    if (do_run && g_target_arch != HOST_ARCH) fatal("`run` cannot execute a program built for another architecture");
    if (g_strict_asm && g_target_arch != ARCH_X86_64) fatal("`--strict-asm` is only available for x86_64");

    g_lib_dir = find_lib_dir();
    Program prog = {0};
    if (!no_std) {
        if (!g_lib_dir) fatal("cannot find the standard library; set MAGNESIUM_LIB or pass --no-std");
        parse_file(&prog, sfmt("%s/std/core.mg", g_lib_dir), NULL);
    }
    if (from_stdin) g_stdin_name = g_stdin_name ? g_stdin_name : input, g_stdin_text = read_file("/dev/stdin");
    parse_file(&prog, input, NULL);
    gen_module(&prog);
    if (do_check) return 0;
    if (g_mod.main_fn < 0) fatal("`%s` has no `main` function", input);
    backend_run(do_asm);

    if (do_asm) {
        if (g_strict_asm) { // a complete file that an assembler turns back into the same bytes
            write_executable("/dev/null");
            printf("bits 64\ndefault rel\norg 0x%llx\nsection .text\n", (unsigned long long)g_text_addr);
            fputs(g_asm.s, stdout);
            // data symbols as labels at their final addresses, in address order
            int64_t at = -1;
            for (;;) {
                int best = -1;
                for (int i = 0; i < g_mod.nsyms; i++)
                    if (g_mod.syms[i].used && g_mod.syms[i].addr > at &&
                        (best < 0 || g_mod.syms[i].addr < g_mod.syms[best].addr))
                        best = i;
                if (best < 0) break;
                if (at < 0) printf("section .syms nobits vstart=0x%llx\n", (unsigned long long)g_mod.syms[best].addr);
                else printf("resb %lld\n", (long long)(g_mod.syms[best].addr - at));
                at = g_mod.syms[best].addr;
                for (int i = 0; i < g_mod.nsyms; i++)
                    if (g_mod.syms[i].used && g_mod.syms[i].addr == at) printf("D_%d:\n", i);
            }
            return 0;
        }
        fputs(g_asm.s, stdout);
        return 0;
    }

    char tmpdir[PATH_MAX] = {0};
    if (!output) {
        if (do_run) {
            const char *base = getenv("TMPDIR");
            snprintf(tmpdir, sizeof tmpdir, "%s/magnesium-XXXXXX", base && *base ? base : "/tmp");
            if (!mkdtemp(tmpdir)) fatal("cannot create a temporary directory");
            output = sfmt("%s/prog", tmpdir);
        } else {
            const char *slash = strrchr(input, '/');
            const char *name = slash ? slash + 1 : input;
            size_t n = strlen(name);
            if (n > 3 && !strcmp(name + n - 3, ".mg")) n -= 3;
            output = n == strlen(name) ? sfmt("%s.out", name) : xstrndup(name, n);
        }
    }
    write_executable(output);
    if (!do_run) return 0;

    pid_t pid = fork();
    if (pid < 0) fatal("fork failed");
    if (pid == 0) {
        char **pargv = xalloc(sizeof(char *) * (size_t)(argc - run_args + 2));
        int pn = 0;
        pargv[pn++] = (char *)output;
        for (int i = run_args; i < argc; i++) pargv[pn++] = argv[i];
        execv(output, pargv);
        _exit(127);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    if (tmpdir[0]) {
        unlink(output);
        rmdir(tmpdir);
    }
    if (WIFSIGNALED(status)) {
        fprintf(stderr, "magnesium: program killed by signal %d\n", WTERMSIG(status));
        return 128 + WTERMSIG(status);
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
