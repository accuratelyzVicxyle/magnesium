// Magnesium compiler - DWARF debug information (-g).
//
// Three sections, in DWARF version 4:
//   .debug_abbrev  the shapes of the entries used in .debug_info
//   .debug_info    one compile unit, with one entry per function
//   .debug_line    a table mapping code addresses to source file and line
// That is enough for debuggers to show and step through source lines, set
// breakpoints by file:line, and for disassemblers to interleave source
// positions. Local variables and types are not described.
// A fourth section, .debug_frame (unwind tables), is written for every
// executable that is not stripped: see dwarf_frame_build at the end.
#include "target.h"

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
    };
    // a private (Func.local) function: the same without DW_AT_external, like a C `static` function;
    // only written when there is one, so other programs keep exactly the same bytes
    static const uint8_t ab_local[] = {
        3, DW_TAG_subprogram, 0,
        DW_AT_name, DW_FORM_string, DW_AT_decl_file, DW_FORM_data2, DW_AT_decl_line, DW_FORM_data4,
        DW_AT_low_pc, DW_FORM_addr, DW_AT_high_pc, DW_FORM_data8, 0, 0,
    };
    bool any_local = false;
    for (int i = 0; i < M->nfuncs; i++) any_local |= M->funcs[i]->reachable && M->funcs[i]->local;
    for (size_t i = 0; i < sizeof ab; i++) u8(abbrev, ab[i]);
    if (any_local)
        for (size_t i = 0; i < sizeof ab_local; i++) u8(abbrev, ab_local[i]);
    u8(abbrev, 0);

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
        uleb(info, f->local ? 3 : 2);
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

// ---------------------------------------------------------------- .debug_frame
//
// Call frame information: for every code address, where the caller's frame
// is. Debuggers use it to walk the stack; without it they have to guess from
// the instructions at the start of each function, which fails for functions
// that set up their frame late or not on every path.

static void cfi_pad(Buf *f, int64_t start) { // entries are a multiple of 8 bytes long
    while ((f->n - start) % 8) u8(f, 0); // DW_CFA_nop
    patch32(f, start, (uint32_t)(f->n - start - 4));
}

static int64_t fde_begin(Buf *f, int64_t addr, int64_t len) {
    int64_t start = f->n;
    un(f, 0, 4);                // length, patched by cfi_pad
    un(f, 0, 4);                // the CIE at offset 0
    un(f, (uint64_t)addr, 8);
    un(f, (uint64_t)len, 8);
    return start;
}

void dwarf_frame_build(int64_t text_addr, Buf *f) {
    Module *M = &g_mod;
    // common information entry: on entry to a function CFA = sp + T->entry_cfa_offset, and the return
    // address is at CFA - 8 (x86-64: CFA = rsp + 8) or in register T->dwarf_ra
    int64_t start = f->n;
    un(f, 0, 4);
    un(f, 0xffffffff, 4); // marks a CIE
    u8(f, 1);             // version
    u8(f, 0);             // no augmentation
    uleb(f, 1);           // code alignment factor
    sleb(f, -8);          // data alignment factor
    u8(f, T->dwarf_ra);   // return address column
    u8(f, 0x0c), uleb(f, (uint64_t)T->dwarf_sp), uleb(f, (uint64_t)T->entry_cfa_offset); // DW_CFA_def_cfa
    if (T->ra_on_stack) u8(f, 0x80 | T->dwarf_ra), uleb(f, 1); // DW_CFA_offset: return address at CFA - 8
    cfi_pad(f, start);

    // the entry stub is the outermost frame: it has nowhere to return to
    int64_t stub_len = g_code_len;
    for (int i = 0; i < M->nfuncs; i++)
        if (M->funcs[i]->reachable && M->funcs[i]->code_off < stub_len) stub_len = M->funcs[i]->code_off;
    start = fde_begin(f, text_addr, stub_len);
    u8(f, 0x07), uleb(f, (uint64_t)T->dwarf_ra); // DW_CFA_undefined: return address
    cfi_pad(f, start);

    for (int i = 0; i < M->nfuncs; i++) {
        Func *fn = M->funcs[i];
        if (!fn->reachable) continue;
        start = fde_begin(f, text_addr + fn->code_off, fn->code_len);
        int loc = fn->code_off;
        for (int k = fn->cfi_first; k < fn->cfi_first + fn->cfi_count; k++) {
            CfiNote *n = &g_cfi[k];
            if (n->off >= fn->code_off + fn->code_len) break; // (rules for code after the last instruction)
            int delta = n->off - loc;
            loc = n->off;
            if (delta > 0 && delta < 64) u8(f, 0x40 | delta);       // DW_CFA_advance_loc
            else if (delta >= 64 && delta < 256) u8(f, 0x02), u8(f, delta);
            else if (delta >= 256 && delta < 65536) u8(f, 0x03), un(f, (uint64_t)delta, 2);
            else if (delta >= 65536) u8(f, 0x04), un(f, (uint64_t)delta, 4);
            switch (n->op) {
            case CFI_CFA_OFFSET: u8(f, 0x0e), uleb(f, (uint64_t)n->val); break;       // DW_CFA_def_cfa_offset
            case CFI_SAVE: u8(f, 0x80 | n->reg), uleb(f, (uint64_t)n->val / 8); break; // DW_CFA_offset
            case CFI_RESTORE: u8(f, 0xc0 | n->reg); break;                            // DW_CFA_restore
            case CFI_REMEMBER: u8(f, 0x0a); break;                                    // DW_CFA_remember_state
            case CFI_RECALL: u8(f, 0x0b); break;                                      // DW_CFA_restore_state
            }
        }
        cfi_pad(f, start);
    }
}
