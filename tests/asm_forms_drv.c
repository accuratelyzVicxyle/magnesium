// Run the inline assemblers (src/asm.c, src/x64asm.c, src/a64asm.c) on lines of assembly text,
// outside the compiler, for tests/check_asm_forms.sh: every block of lines (blocks are separated
// by an empty line; labels are local to a block) is assembled as one asm block without operands.
// Writes OUT.bin (the machine code), OUT.s (the listing; for x86-64 in --strict-asm form) and
// OUT.map (for each instruction: its offset and the input line). An input line that the
// assembler rejects stops the run with the compiler's error message.
//
//   asm_forms_drv x86_64|aarch64 IN OUT
#include "../src/asm.h"
#include "../src/x64.h"
#include "../src/a64.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---- what the encoders use from the rest of the compiler (src/code.c, back.c, gen.c)

uint8_t *g_code;
int g_code_len;
static int code_cap;
CodeReloc *g_crelocs;
int g_ncrelocs;
StrBuf g_asm;
bool g_listing = true, g_strict_asm = true;
Module g_mod;
int g_target_arch, g_target_os;
Func *F;

void code_byte(int v) {
    if (g_code_len == code_cap) {
        code_cap = code_cap ? code_cap * 2 : 1 << 20;
        g_code = realloc(g_code, (size_t)code_cap);
    }
    g_code[g_code_len++] = (uint8_t)v;
}
int code_pos(void) { return g_code_len; }
void asm_text(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    sb_printf(&g_asm, "%s\n", buf);
}
const char *asm_fn_name(int fn) { return sfmt("F_%d", fn); }
const char *asm_sym_name(int sym) { return sfmt("D_%d", sym); }

static FILE *map;
void note_line(const char *file, int line) { fprintf(map, "%d %d\n", g_code_len, line); }

static Target fake;
const Target *T = &fake;

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: asm_forms_drv x86_64|aarch64 IN OUT\n");
        return 2;
    }
    bool a64 = strcmp(argv[1], "aarch64") == 0;
    g_target_arch = a64 ? ARCH_AARCH64 : ARCH_X86_64;
    if (a64) {
        fake.new_label = a_new_label, fake.bind_label = a_bind;
        a_reset_labels();
    } else {
        fake.new_label = x_new_label, fake.bind_label = x_bind;
        x_reset_labels();
    }
    char *src = read_file(argv[2]);
    if (!src) {
        fprintf(stderr, "cannot read %s\n", argv[2]);
        return 2;
    }
    register_source(argv[2], src);
    map = fopen(sfmt("%s.map", argv[3]), "w");
    AsmBlock ab = {.arch = g_target_arch};
    int lineno = 0;
    for (char *p = src;;) {
        char *eol = strchr(p, '\n');
        int len = eol ? (int)(eol - p) : (int)strlen(p);
        lineno++;
        if (len > 0) {
            AsmLine ln = {p, len, {argv[2], lineno, 1}, NULL, 0};
            PUSH(ab.lines, ab.nlines, ln);
        }
        if ((len == 0 || !eol) && ab.nlines) { // the end of a block
            asm_emit(&ab, NULL);
            ab.lines = NULL, ab.nlines = 0;
        }
        if (!eol) break;
        p = eol + 1;
    }
    fclose(map);
    FILE *f = fopen(sfmt("%s.bin", argv[3]), "wb");
    fwrite(g_code, 1, (size_t)g_code_len, f);
    fclose(f);
    f = fopen(sfmt("%s.s", argv[3]), "w");
    fputs(a64 ? ".text\n" : "bits 64\n", f);
    fputs(g_asm.s ? g_asm.s : "", f);
    fclose(f);
    return 0;
}
