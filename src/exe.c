// Magnesium compiler - executable writer.
//
// Lays out code and data, resolves every reference to an absolute address,
// and writes a static executable: Mach-O on macOS, ELF on Linux. The result
// needs no dynamic loader and no libraries; it talks to the kernel directly.
//
//   file offset 0   headers | code | strings | constants   (mapped r-x)
//   next page       initialized data | (zero-filled bss)   (mapped rw-)
//   after that      symbol table, section table            (not mapped)
//
// The last part is there for people and tools reading the binary: every
// function and global gets a named symbol with its address and size, and the
// file is divided into the conventional sections (.text/.rodata/.data/.bss
// on ELF, __text/__cstring/__const/__data/__bss on Mach-O), so disassemblers
// and debuggers (objdump, radare2, gdb, lldb, ...) can label what they show.
// `--strip` leaves it out.
#include "magnesium.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define PAGE 4096

int64_t g_text_addr;
bool g_strip;
const char *g_source_name = "program.mg";

static uint8_t *out;
static int64_t out_len;

static int64_t align_up(int64_t v, int64_t a) { return (v + a - 1) / a * a; }

static void put(int64_t off, uint64_t v, int n) {
    for (int i = 0; i < n; i++) out[off + i] = (uint8_t)(v >> (8 * i));
}

static int64_t wpos;
static void w32(uint32_t v) { put(wpos, v, 4), wpos += 4; }
static void w64(uint64_t v) { put(wpos, v, 8), wpos += 8; }
static void w16(uint16_t v) { put(wpos, v, 2), wpos += 2; }
static void w8(uint8_t v) { out[wpos++] = v; }
static void wname(const char *s) { // 16-byte, zero-padded
    memcpy(out + wpos, s, strlen(s));
    wpos += 16;
}

// ---------------------------------------------------------------- symbols

enum { K_FUNC, K_DATA, K_BSS };

typedef struct {
    const char *name;
    int64_t addr, size;
    int kind;
} OutSym;

static OutSym *osyms;
static int nosyms;

static void add_osym(const char *name, int64_t addr, int64_t size, int kind) {
    OutSym s = {name, addr, size, kind};
    PUSH(osyms, nosyms, s);
}

// A growable string table; returns the offset of the added name.
typedef struct {
    char *s;
    int64_t n, cap;
} StrTab;

static uint32_t strtab_add(StrTab *t, const char *prefix, const char *name) {
    int64_t need = (int64_t)strlen(prefix) + (int64_t)strlen(name) + 1;
    if (t->n + need > t->cap) {
        t->cap = (t->n + need) * 2 + 64;
        t->s = realloc(t->s, (size_t)t->cap);
        if (!t->s) fatal("out of memory");
    }
    uint32_t at = (uint32_t)t->n;
    t->n += snprintf(t->s + t->n, (size_t)need, "%s%s", prefix, name) + 1;
    return at;
}

// ---------------------------------------------------------------- Mach-O

static void macho_segment(const char *name, uint64_t vmaddr, uint64_t vmsize, uint64_t fileoff, uint64_t filesize,
                          int prot, int nsects) {
    w32(0x19); // LC_SEGMENT_64
    w32(72 + 80 * (uint32_t)nsects);
    wname(name);
    w64(vmaddr), w64(vmsize), w64(fileoff), w64(filesize);
    w32((uint32_t)prot), w32((uint32_t)prot), w32((uint32_t)nsects), w32(0);
}

static void macho_section(const char *sect, const char *seg, int64_t addr, int64_t size, int64_t off, int log2align,
                          uint32_t flags) {
    wname(sect), wname(seg);
    w64((uint64_t)addr), w64((uint64_t)size);
    w32((uint32_t)off), w32((uint32_t)log2align), w32(0), w32(0);
    w32(flags), w32(0), w32(0), w32(0);
}

// ---------------------------------------------------------------- ELF

static void elf_section(uint32_t name, uint32_t type, uint64_t flags, int64_t addr, int64_t off, int64_t size,
                        uint32_t link, uint32_t info, int64_t align, int64_t entsize) {
    w32(name), w32(type), w64(flags), w64((uint64_t)addr), w64((uint64_t)off), w64((uint64_t)size);
    w32(link), w32(info), w64((uint64_t)align), w64((uint64_t)entsize);
}

void write_executable(const char *path) {
    bool mac = g_target_os == OS_MACOS, symbols = !g_strip;
    int64_t base = mac ? 0x100000000LL : 0x400000LL;
    Module *M = &g_mod;

    for (int i = 0; i < M->nsyms; i++)
        if (M->syms[i].sect != SEC_RODATA) M->syms[i].used = true;
    for (int i = 0; i < M->ndrelocs; i++)
        if (M->drelocs[i].target_sym >= 0) M->syms[M->drelocs[i].target_sym].used = true;

    // ---- which pieces exist (string literals are the read-only symbols with alignment 1)
    bool has_str = false, has_const = false;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect != SEC_RODATA || !s->used) continue;
        if (s->align == 1) has_str = true;
        else has_const = true;
    }

    // ---- layout of the writable segment (offsets first, addresses below)
    int64_t data_size = 0;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_DATA) {
            data_size = align_up(data_size, s->align);
            s->addr = data_size;
            data_size += s->size;
        }
    }
    int64_t bss_start = align_up(data_size, 16), mem_data_size = bss_start;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_BSS) {
            mem_data_size = align_up(mem_data_size, s->align);
            s->addr = mem_data_size;
            mem_data_size += s->size;
        }
    }
    bool has_dsect = data_size > 0, has_bss = mem_data_size > bss_start, has_data = has_dsect || has_bss;
    if (!has_bss) mem_data_size = data_size;

    int nt = 1 + has_str + has_const, nd = has_dsect + has_bss;
    bool debug = g_debug && symbols;
    // debug sections: with -g the line tables; unless stripped, always the unwind tables
    int ndw = !symbols ? 0 : debug ? 4 : 1;
    int64_t hdr = mac ? 32 + 72 + (72 + 80 * nt) + (has_data ? 72 + 80 * nd : 0) + (ndw ? 72 + 80 * ndw : 0) +
                            (symbols ? 72 + 24 + 16 : 0) + 184
                      : 64 + 56 * (2 + (has_data ? 1 : 0));

    // ---- layout of the read-only segment
    int64_t text_off = align_up(hdr, 16);
    int64_t str_off = text_off + g_code_len, str_end = str_off;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_RODATA && s->used && s->align == 1) {
            s->addr = base + str_end;
            str_end += s->size;
        }
    }
    int64_t const_off = has_const ? align_up(str_end, 16) : str_end, ro_end = const_off;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_RODATA && s->used && s->align != 1) {
            ro_end = align_up(ro_end, s->align);
            s->addr = base + ro_end;
            ro_end += s->size;
        }
    }
    int64_t data_off = align_up(ro_end, PAGE);
    for (int i = 0; i < M->nsyms; i++)
        if (M->syms[i].sect != SEC_RODATA) M->syms[i].addr += base + data_off;
    int64_t text_addr = base + text_off;
    g_text_addr = text_addr;

    // ---- symbols: the entry stub, every compiled function, every global variable
    nosyms = 0;
    int64_t stub_len = g_code_len;
    for (int i = 0; i < M->nfuncs; i++)
        if (M->funcs[i]->reachable && M->funcs[i]->code_off < stub_len) stub_len = M->funcs[i]->code_off;
    add_osym(mac ? "start" : "_start", text_addr, stub_len, K_FUNC);
    for (int i = 0; i < M->nfuncs; i++) {
        Func *f = M->funcs[i];
        if (f->reachable) add_osym(f->name, text_addr + f->code_off, f->code_len, K_FUNC);
    }
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->name && s->sect != SEC_RODATA) add_osym(s->name, s->addr, s->size, s->sect == SEC_BSS ? K_BSS : K_DATA);
    }

    // ---- the tail: debug sections (with -g), then symbol and string tables
    int64_t loaded_end = mac ? data_off + align_up(data_size, PAGE) : has_data ? data_off + data_size : ro_end;
    int64_t file_size = loaded_end;
    Buf dw[4] = {{0}, {0}, {0}, {0}}; // [.debug_abbrev, .debug_info, .debug_line,] .debug_frame
    int64_t dw_off[4] = {0, 0, 0, 0}, dw_total = 0;
    static const char *dw_elf_names[4] = {".debug_abbrev", ".debug_info", ".debug_line", ".debug_frame"};
    static const char *dw_mac_names[4] = {"__debug_abbrev", "__debug_info", "__debug_line", "__debug_frame"};
    int dw_first = debug ? 0 : 3; // index of the first section present in the two name tables
    if (ndw) {
        if (debug) dwarf_build(text_addr, &dw[0], &dw[1], &dw[2]);
        dwarf_frame_build(text_addr, &dw[ndw - 1]);
        for (int i = 0; i < ndw; i++) dw_off[i] = loaded_end + dw_total, dw_total += dw[i].n;
        file_size = mac ? loaded_end + align_up(dw_total, PAGE) : loaded_end + dw_total;
    }
    int64_t tail_start = file_size; // where the symbol tables begin
    StrTab strtab = {0}, shstr = {0};
    strtab_add(&strtab, "", ""); // index 0 is the empty name
    strtab_add(&shstr, "", "");
    uint8_t *fstarts = NULL;      // Mach-O LC_FUNCTION_STARTS payload
    int64_t fstarts_len = 0, symtab_off = 0, strtab_off = 0, shstr_off = 0, shdr_off = 0;
    uint32_t *name_at = xalloc(sizeof(uint32_t) * (size_t)(nosyms + 2));
    uint32_t file_name = 0;
    // ELF section headers, collected here and written at the very end of the file
    typedef struct {
        uint32_t name, type;
        uint64_t flags;
        int64_t addr, off, size;
        uint32_t link, info;
        int64_t align, entsize;
    } Shdr;
    Shdr sh[16];
    int elf_nsect = 0, sx_text = 0, sx_data = 0, sx_bss = 0;
#define SECTION(nm, ty, fl, ad, of, sz, al, es) \
    (sh[elf_nsect] = (Shdr){strtab_add(&shstr, "", nm), ty, fl, ad, of, sz, 0, 0, al, es}, elf_nsect++)

    if (symbols && mac) {
        // function starts: ULEB128 deltas between consecutive function addresses, from the start of __TEXT
        fstarts = xalloc((size_t)nosyms * 10 + 16);
        int64_t prev = base;
        for (int i = 0; i < nosyms; i++) {
            if (osyms[i].kind != K_FUNC) continue;
            uint64_t delta = (uint64_t)(osyms[i].addr - prev);
            prev = osyms[i].addr;
            do {
                uint8_t b = delta & 0x7f;
                delta >>= 7;
                fstarts[fstarts_len++] = (uint8_t)(b | (delta ? 0x80 : 0));
            } while (delta);
        }
        fstarts_len = align_up(fstarts_len + 1, 8); // zero terminator and padding
        for (int i = 0; i < nosyms; i++) name_at[i] = strtab_add(&strtab, i ? "_" : "", osyms[i].name);
        symtab_off = tail_start + fstarts_len;
        strtab_off = symtab_off + 16 * (int64_t)nosyms;
        file_size = strtab_off + strtab.n;
    } else if (symbols) {
        const char *slash = strrchr(g_source_name, '/');
        file_name = strtab_add(&strtab, "", slash ? slash + 1 : g_source_name);
        for (int i = 0; i < nosyms; i++) name_at[i] = strtab_add(&strtab, "", osyms[i].name);
        symtab_off = align_up(tail_start, 8);
        strtab_off = symtab_off + 24 * (int64_t)(nosyms + 2);
        shstr_off = strtab_off + strtab.n;
        sh[elf_nsect++] = (Shdr){0};
        sx_text = SECTION(".text", 1, 2 | 4, text_addr, text_off, g_code_len, 16, 0); // PROGBITS, alloc + exec
        if (ro_end > str_off) SECTION(".rodata", 1, 2, base + str_off, str_off, ro_end - str_off, 1, 0);
        if (has_dsect) sx_data = SECTION(".data", 1, 2 | 1, base + data_off, data_off, data_size, 16, 0);
        if (has_bss) // NOBITS, alloc + write
            sx_bss = SECTION(".bss", 8, 2 | 1, base + data_off + bss_start, data_off + data_size, mem_data_size - bss_start, 16, 0);
        for (int i = 0; i < ndw; i++) SECTION(dw_elf_names[dw_first + i], 1, 0, 0, dw_off[i], dw[i].n, i == ndw - 1 ? 8 : 1, 0);
        int symtab_ix = SECTION(".symtab", 2, 0, 0, symtab_off, 24 * (int64_t)(nosyms + 2), 8, 24);
        sh[symtab_ix].link = (uint32_t)(symtab_ix + 1); // its string table
        sh[symtab_ix].info = 2;                         // index of the first global symbol
        SECTION(".strtab", 3, 0, 0, strtab_off, strtab.n, 1, 0);
        int shstr_ix = SECTION(".shstrtab", 3, 0, 0, shstr_off, 0, 1, 0);
        sh[shstr_ix].size = shstr.n;
        shdr_off = align_up(shstr_off + shstr.n, 8);
        file_size = shdr_off + 64 * (int64_t)elf_nsect;
    }
    out_len = file_size;
    out = xalloc((size_t)file_size + 16);

    // ---- contents
    memcpy(out + text_off, g_code, (size_t)g_code_len);
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->bytes && s->used && s->sect != SEC_BSS) memcpy(out + (s->addr - base), s->bytes, (size_t)s->size);
    }
    for (int i = 0; i < ndw; i++)
        if (dw[i].n) memcpy(out + dw_off[i], dw[i].p, (size_t)dw[i].n);
    for (int i = 0; i < g_ncrelocs; i++) { // RIP-relative references from code
        CodeReloc *r = &g_crelocs[i];
        int64_t target = r->sym >= 0 ? M->syms[r->sym].addr : text_addr + M->funcs[r->fn]->code_off;
        int64_t v = target + r->addend - (text_addr + r->off + 4);
        if (v < INT32_MIN || v > INT32_MAX) fatal("program too large: reference out of range");
        put(text_off + r->off, (uint64_t)v, 4);
    }
    for (int i = 0; i < M->ndrelocs; i++) { // absolute pointers in data
        DataReloc *r = &M->drelocs[i];
        int64_t target = r->target_sym >= 0 ? M->syms[r->target_sym].addr : text_addr + M->funcs[r->target_fn]->code_off;
        put(M->syms[r->sym].addr - base + r->off, (uint64_t)(target + r->addend), 8);
    }

    // ---- headers and tables
    wpos = 0;
    if (mac) {
        int64_t data_addr = base + data_off, data_vmsize = align_up(mem_data_size, PAGE);
        int ncmds = 3 + (has_data ? 1 : 0) + (ndw ? 1 : 0) + (symbols ? 3 : 0);
        // section numbers, as symbols refer to them: __text is 1, then the others in file order
        int sect_data = nt + 1, sect_bss = nt + (has_dsect ? 2 : 1);
        w32(0xfeedfacf);         // MH_MAGIC_64
        w32(0x01000007), w32(3); // x86-64, all subtypes
        w32(2);                  // MH_EXECUTE
        w32((uint32_t)ncmds), w32((uint32_t)(hdr - 32));
        w32(1), w32(0); // MH_NOUNDEFS
        macho_segment("__PAGEZERO", 0, (uint64_t)base, 0, 0, 0, 0);
        macho_segment("__TEXT", (uint64_t)base, (uint64_t)data_off, 0, (uint64_t)data_off, 5, nt);
        macho_section("__text", "__TEXT", text_addr, g_code_len, text_off, 4, 0x80000400); // pure instructions
        if (has_str) macho_section("__cstring", "__TEXT", base + str_off, str_end - str_off, str_off, 0, 0x2);
        if (has_const) macho_section("__const", "__TEXT", base + const_off, ro_end - const_off, const_off, 4, 0);
        if (has_data) {
            macho_segment("__DATA", (uint64_t)data_addr, (uint64_t)data_vmsize, (uint64_t)data_off,
                          (uint64_t)align_up(data_size, PAGE), 3, nd);
            if (has_dsect) macho_section("__data", "__DATA", data_addr, data_size, data_off, 4, 0);
            if (has_bss)
                macho_section("__bss", "__DATA", data_addr + bss_start, mem_data_size - bss_start, 0, 4, 0x1); // zero fill
        }
        int64_t next_addr = has_data ? data_addr + data_vmsize : data_addr;
        if (ndw) { // like Go, keep the debug sections in the executable itself, in a __DWARF segment
            macho_segment("__DWARF", (uint64_t)next_addr, (uint64_t)align_up(dw_total, PAGE), (uint64_t)loaded_end,
                          (uint64_t)dw_total, 1, ndw);
            for (int i = 0; i < ndw; i++)
                macho_section(dw_mac_names[dw_first + i], "__DWARF", next_addr + (dw_off[i] - loaded_end), dw[i].n, dw_off[i], 0,
                              0x02000000);
            next_addr += align_up(dw_total, PAGE);
        }
        if (symbols) {
            int64_t le_addr = next_addr, le_size = file_size - tail_start;
            macho_segment("__LINKEDIT", (uint64_t)le_addr, (uint64_t)align_up(le_size, PAGE), (uint64_t)tail_start,
                          (uint64_t)le_size, 1, 0);
            w32(0x2), w32(24); // LC_SYMTAB
            w32((uint32_t)symtab_off), w32((uint32_t)nosyms), w32((uint32_t)strtab_off), w32((uint32_t)strtab.n);
            w32(0x26), w32(16); // LC_FUNCTION_STARTS
            w32((uint32_t)tail_start), w32((uint32_t)fstarts_len);
        }
        w32(0x5), w32(184); // LC_UNIXTHREAD
        w32(4), w32(42);    // x86_THREAD_STATE64
        for (int i = 0; i < 21; i++) w64(i == 16 ? (uint64_t)text_addr : 0); // only rip is set
        if (wpos != hdr) fatal("internal error: header size mismatch (%lld vs %lld)", (long long)wpos, (long long)hdr);
        if (symbols) {
            memcpy(out + tail_start, fstarts, (size_t)fstarts_len);
            wpos = symtab_off;
            for (int i = 0; i < nosyms; i++) { // nlist_64
                OutSym *s = &osyms[i];
                w32(name_at[i]);
                w8(0x0f); // N_SECT | N_EXT: defined, external
                w8((uint8_t)(s->kind == K_FUNC ? 1 : s->kind == K_DATA ? sect_data : sect_bss));
                w16(0);
                w64((uint64_t)s->addr);
            }
            memcpy(out + strtab_off, strtab.s, (size_t)strtab.n);
        }
    } else {
        int phnum = 2 + (has_data ? 1 : 0);
        w32(0x464c457f);            // "\x7fELF"
        w8(2), w8(1), w8(1), w8(0); // 64-bit, little endian, version 1, System V ABI
        wpos = 16;
        w16(2), w16(62), w32(1); // ET_EXEC, x86-64
        w64((uint64_t)text_addr), w64(64), w64((uint64_t)shdr_off);
        w32(0), w16(64), w16(56), w16((uint16_t)phnum), w16(64), w16((uint16_t)elf_nsect),
            w16((uint16_t)(elf_nsect ? elf_nsect - 1 : 0));
        w32(1), w32(5); // PT_LOAD r-x
        w64(0), w64((uint64_t)base), w64((uint64_t)base), w64((uint64_t)ro_end), w64((uint64_t)ro_end), w64(PAGE);
        if (has_data) {
            w32(1), w32(6); // PT_LOAD rw-
            w64((uint64_t)data_off), w64((uint64_t)(base + data_off)), w64((uint64_t)(base + data_off));
            w64((uint64_t)data_size), w64((uint64_t)mem_data_size), w64(PAGE);
        }
        w32(0x6474e551), w32(6); // PT_GNU_STACK: non-executable stack
        w64(0), w64(0), w64(0), w64(0), w64(0), w64(16);
        if (wpos != hdr) fatal("internal error: header size mismatch (%lld vs %lld)", (long long)wpos, (long long)hdr);
        if (symbols) {
            wpos = symtab_off; // Elf64_Sym entries: the null symbol, the source file, then everything else (global)
            w32(0), w8(0), w8(0), w16(0), w64(0), w64(0);
            w32(file_name), w8(4), w8(0), w16(0xfff1), w64(0), w64(0); // STT_FILE, SHN_ABS
            for (int i = 0; i < nosyms; i++) {
                OutSym *s = &osyms[i];
                w32(name_at[i]);
                w8((uint8_t)(1 << 4 | (s->kind == K_FUNC ? 2 : 1))); // STB_GLOBAL; STT_FUNC or STT_OBJECT
                w8(0);
                w16((uint16_t)(s->kind == K_FUNC ? sx_text : s->kind == K_DATA ? sx_data : sx_bss));
                w64((uint64_t)s->addr), w64((uint64_t)s->size);
            }
            memcpy(out + strtab_off, strtab.s, (size_t)strtab.n);
            memcpy(out + shstr_off, shstr.s, (size_t)shstr.n);
            wpos = shdr_off;
            for (int i = 0; i < elf_nsect; i++)
                elf_section(sh[i].name, sh[i].type, sh[i].flags, sh[i].addr, sh[i].off, sh[i].size, sh[i].link, sh[i].info,
                            sh[i].align, sh[i].entsize);
        }
    }

    const char *dump = getenv("MAGNESIUM_DUMP_TEXT"); // raw code bytes, for checking the encoder
    if (dump) {
        FILE *df = fopen(dump, "wb");
        if (df) fwrite(out + text_off, 1, (size_t)g_code_len, df), fclose(df);
    }
    FILE *f = fopen(path, "wb");
    if (!f) fatal("cannot write `%s`", path);
    fwrite(out, 1, (size_t)out_len, f);
    fclose(f);
    chmod(path, 0755);
}
