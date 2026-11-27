// Magnesium compiler - DWARF debug information (-g).
//
// Three sections, in DWARF version 4:
//   .debug_abbrev  the shapes of the entries used in .debug_info
//   .debug_info    one compile unit, with one entry per function
//   .debug_line    a table mapping code addresses to source file and line
// That is enough for debuggers to show and step through source lines, set
// breakpoints by file:line, and for disassemblers to interleave source
// positions. Local variables and types are not described.
#include "magnesium.h"

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

bool g_debug;

static void u8(Buf *b, int v) {
    if (b->n == b->cap) {
        b->cap = b->cap ? b->cap * 2 : 1024;
        b->p = realloc(b->p, (size_t)b->cap);
        if (!b->p) fatal("out of memory");
    }
    b->p[b->n++] = (uint8_t)v;
}
static void un(Buf *b, uint64_t v, int n) {
    for (int i = 0; i < n; i++) u8(b, (int)(v >> (8 * i)) & 0xff);
}
static void uleb(Buf *b, uint64_t v) {
    do {
        int c = v & 0x7f;
        v >>= 7;
        u8(b, c | (v ? 0x80 : 0));
    } while (v);
}
static void sleb(Buf *b, int64_t v) {
    for (;;) {
        int c = v & 0x7f;
        v >>= 7; // arithmetic shift
        bool done = (v == 0 && !(c & 0x40)) || (v == -1 && (c & 0x40));
        u8(b, c | (done ? 0 : 0x80));
        if (done) break;
    }
}
static void str(Buf *b, const char *s) {
    for (; *s; s++) u8(b, *s);
    u8(b, 0);
}
static void patch32(Buf *b, int64_t at, uint32_t v) {
    for (int i = 0; i < 4; i++) b->p[at + i] = (uint8_t)(v >> (8 * i));
}

enum {
    DW_TAG_compile_unit = 0x11, DW_TAG_subprogram = 0x2e,
    DW_AT_name = 0x03, DW_AT_stmt_list = 0x10, DW_AT_low_pc = 0x11, DW_AT_high_pc = 0x12, DW_AT_language = 0x13,
    DW_AT_comp_dir = 0x1b, DW_AT_producer = 0x25, DW_AT_decl_file = 0x3a, DW_AT_decl_line = 0x3b, DW_AT_external = 0x3f,
    DW_FORM_addr = 0x01, DW_FORM_data2 = 0x05, DW_FORM_data4 = 0x06, DW_FORM_data8 = 0x07, DW_FORM_string = 0x08,
    DW_FORM_sec_offset = 0x17, DW_FORM_flag_present = 0x19,
    DW_LNS_copy = 1, DW_LNS_advance_pc = 2, DW_LNS_advance_line = 3, DW_LNS_set_file = 4,
    DW_LNE_end_sequence = 1, DW_LNE_set_address = 2,
};

void dwarf_build(int64_t text_addr, Buf *abbrev, Buf *info, Buf *line) {
    Module *M = &g_mod;
    int64_t code_start = g_nlines ? g_lines[0].off : 0;

    // ---- .debug_abbrev
    static const uint8_t ab[] = {
        1, DW_TAG_compile_unit, 1,
        DW_AT_producer, DW_FORM_string, DW_AT_language, DW_FORM_data2, DW_AT_name, DW_FORM_string,
        DW_AT_comp_dir, DW_FORM_string, DW_AT_stmt_list, DW_FORM_sec_offset, DW_AT_low_pc, DW_FORM_addr,
        DW_AT_high_pc, DW_FORM_data8, 0, 0,
        2, DW_TAG_subprogram, 0,
        DW_AT_name, DW_FORM_string, DW_AT_decl_file, DW_FORM_data2, DW_AT_decl_line, DW_FORM_data4,
        DW_AT_low_pc, DW_FORM_addr, DW_AT_high_pc, DW_FORM_data8, DW_AT_external, DW_FORM_flag_present, 0, 0,
        0,
    };
    for (size_t i = 0; i < sizeof ab; i++) u8(abbrev, ab[i]);

    // ---- .debug_info
    char cwd[4096];
    if (!getcwd(cwd, sizeof cwd)) strcpy(cwd, ".");
    un(info, 0, 4); // unit length, patched below
    un(info, 4, 2); // DWARF version
    un(info, 0, 4); // offset into .debug_abbrev
    u8(info, 8);    // address size
    uleb(info, 1);
    str(info, "Magnesium " MG_VERSION);
    un(info, 0x0c, 2); // DW_LANG_C99: the closest language debuggers know
    str(info, g_source_name);
    str(info, cwd);
    un(info, 0, 4); // offset into .debug_line
    un(info, (uint64_t)(text_addr + code_start), 8);
    un(info, (uint64_t)(g_code_len - code_start), 8);
    for (int i = 0; i < M->nfuncs; i++) {
        Func *f = M->funcs[i];
        if (!f->reachable) continue;
        int file = 1;
        for (int k = 0; k < g_ndbg_files; k++)
            if (f->file && strcmp(g_dbg_files[k], f->file) == 0) file = k + 1;
        uleb(info, 2);
        str(info, f->name);
        un(info, (uint64_t)file, 2);
        un(info, (uint64_t)f->line, 4);
        un(info, (uint64_t)(text_addr + f->code_off), 8);
        un(info, (uint64_t)f->code_len, 8);
    }
    u8(info, 0); // end of the compile unit's children
    patch32(info, 0, (uint32_t)(info->n - 4));

    // ---- .debug_line
    un(line, 0, 4); // unit length, patched below
    un(line, 4, 2); // version
    un(line, 0, 4); // header length, patched below
    int64_t header_start = line->n;
    u8(line, 1);    // minimum instruction length
    u8(line, 1);    // maximum operations per instruction
    u8(line, 1);    // default is_stmt
    u8(line, 0xfb); // line base (-5)
    u8(line, 14);   // line range
    u8(line, 13);   // opcode base: 12 standard opcodes
    static const uint8_t lens[12] = {0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1};
    for (int i = 0; i < 12; i++) u8(line, lens[i]);
    u8(line, 0); // no include directories: file names carry their own path
    for (int i = 0; i < g_ndbg_files; i++) {
        str(line, g_dbg_files[i]);
        uleb(line, 0), uleb(line, 0), uleb(line, 0); // directory, modification time, size
    }
    u8(line, 0);
    patch32(line, header_start - 4, (uint32_t)(line->n - header_start));

    if (g_nlines) {
        int64_t addr = text_addr + g_lines[0].off;
        int cur_file = 1, cur_line = 1;
        u8(line, 0), uleb(line, 9), u8(line, DW_LNE_set_address), un(line, (uint64_t)addr, 8);
        for (int i = 0; i < g_nlines; i++) {
            LineRow *r = &g_lines[i];
            int64_t a = text_addr + r->off;
            if (r->file != cur_file) u8(line, DW_LNS_set_file), uleb(line, (uint64_t)r->file), cur_file = r->file;
            if (r->line != cur_line) u8(line, DW_LNS_advance_line), sleb(line, r->line - cur_line), cur_line = r->line;
            if (a != addr) u8(line, DW_LNS_advance_pc), uleb(line, (uint64_t)(a - addr)), addr = a;
            u8(line, DW_LNS_copy);
        }
        u8(line, DW_LNS_advance_pc), uleb(line, (uint64_t)(text_addr + g_code_len - addr));
        u8(line, 0), uleb(line, 1), u8(line, DW_LNE_end_sequence);
    }
    patch32(line, 0, (uint32_t)(line->n - 4));
}
