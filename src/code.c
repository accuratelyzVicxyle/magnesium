// Magnesium compiler - the machine-code buffer and what is recorded alongside it, shared by
// every target's encoder: the code bytes (g_code), the references from code to data and
// functions (g_crelocs, patched by exe.c through T->apply_reloc), the assembly listing
// (g_asm, for `magnesium asm`), the source line of each piece of code (g_lines, for -g) and
// the unwind notes (g_cfi, for .debug_frame).
#include "target.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint8_t *g_code;
int g_code_len;
static int code_cap;
CodeReloc *g_crelocs;
int g_ncrelocs;
StrBuf g_asm;
bool g_listing, g_strict_asm;

void code_byte(int v) {
    if (g_code_len == code_cap) {
        code_cap = code_cap ? code_cap * 2 : 1 << 16;
        g_code = realloc(g_code, (size_t)code_cap);
        if (!g_code) fatal("out of memory");
    }
    g_code[g_code_len++] = (uint8_t)v;
}

int code_pos(void) { return g_code_len; }

// ---------------------------------------------------------------- listing

void asm_text(const char *fmt, ...) {
    if (!g_listing) return;
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    sb_printf(&g_asm, "%s\n", buf);
}

// A name an assembler takes as a symbol, and unique in the listing. Most names are used as
// they are. Instances of generics have brackets, commas and the like in their names
// (`max[i64]`, `Pair[i64,*u8].swap`), and local symbols (private names of different files) may
// share a name: those are written with every character other than a letter, a digit, `_` and
// `.` turned into `_`, followed by `.` and their number (`max_i64_.57`, `helper.12`).
static bool asm_plain(const char *name) {
    for (const char *p = name; *p; p++)
        if (!((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || (*p >= '0' && *p <= '9') || *p == '_' || *p == '.'))
            return false;
    return true;
}

static const char *asm_label(const char *name, bool local, int id) {
    if (!local && asm_plain(name)) return name;
    char *s = sfmt("%s.%d", name, id);
    for (char *p = s; *p; p++)
        if (!asm_plain((char[]){*p, 0})) *p = '_';
    return s;
}

// In strict mode names are prefixed so they can never collide with assembler keywords.
const char *asm_sym_name(int sym) {
    Sym *s = &g_mod.syms[sym];
    if (g_strict_asm) return sfmt("D_%d", sym);
    return s->name ? asm_label(s->name, s->local, sym) : sfmt("L_data%d", sym);
}

const char *asm_fn_name(int fn) {
    Func *f = g_mod.funcs[fn];
    const char *name = asm_label(f->name, f->local, fn);
    return g_strict_asm ? sfmt("F_%s", name) : name;
}

// ---------------------------------------------------------------- source lines (-g)

LineRow *g_lines;
int g_nlines;
const char **g_dbg_files;
int g_ndbg_files;

// Record that the code emitted from here on comes from `file`:`line`.
void note_line(const char *file, int line) {
    if (!file || line <= 0) return;
    int fi = 0;
    for (int i = 0; i < g_ndbg_files && !fi; i++)
        if (g_dbg_files[i] == file || strcmp(g_dbg_files[i], file) == 0) fi = i + 1;
    if (!fi) {
        PUSH(g_dbg_files, g_ndbg_files, file);
        fi = g_ndbg_files;
    }
    LineRow *last = g_nlines ? &g_lines[g_nlines - 1] : NULL;
    if (last && last->file == fi && last->line == line) return;
    if (last && last->off == code_pos()) { // nothing was emitted for the previous line
        last->file = fi, last->line = line;
        return;
    }
    LineRow r = {code_pos(), fi, line};
    PUSH(g_lines, g_nlines, r);
}

// ---------------------------------------------------------------- unwind notes

CfiNote *g_cfi;
int g_ncfi;

void cfi_note(int op, int dwarf_reg, int val) {
    CfiNote n = {code_pos(), (uint8_t)op, (uint8_t)dwarf_reg, val};
    PUSH(g_cfi, g_ncfi, n);
}
