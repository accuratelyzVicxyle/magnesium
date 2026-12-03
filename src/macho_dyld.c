// Magnesium compiler - Mach-O executables for dyld (arm64 macOS).
//
// xnu refuses static arm64 executables (bsd/kern/mach_loader.c: only x86-64 may be static),
// so an Apple-silicon executable is what ld64 would make of a program that imports nothing:
//
//   __PAGEZERO  4 GiB, no access (arm64 requires a 4 GiB hard page zero)
//   __TEXT      headers, code, strings, read-only constants            (r-x)
//   __DATA      constants holding addresses (jump tables), data, bss   (rw-)
//   __DWARF     unwind tables and, with -g, line tables (not loaded by dyld)
//   __LINKEDIT  rebase opcodes, function starts, symbols, the code signature
//
// with LC_LOAD_DYLINKER (/usr/lib/dyld), LC_LOAD_DYLIB of libSystem (dyld insists that every
// image links something; nothing is called from it: the program keeps making its own system
// calls), LC_MAIN (dyld calls the entry stub with argc and argv in x0 and x1), position
// independence (MH_PIE: code addresses data pc-relatively, and every absolute address stored
// in data gets a rebase entry so dyld can slide it) and an ad-hoc code signature with SHA-256
// page hashes, which arm64 macOS requires of all code. Pages are 16 KiB.
//
// UNTESTED ON APPLE SILICON HARDWARE: the file structure and the signature are validated with
// otool and `codesign -v` on an Intel Mac. See contracts/a64-platform.md for the sources.
#include "target.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define PAGE 16384
#define BASE 0x100000000LL

static int64_t align_up(int64_t v, int64_t a) { return (v + a - 1) / a * a; }

// ---------------------------------------------------------------- SHA-256 (FIPS 180-4)

static const uint32_t sha_k[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
    0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
    0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
    0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2};

#define ROR(x, n) ((x) >> (n) | (x) << (32 - (n)))

static void sha_block(uint32_t h[8], const uint8_t *p) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++) w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], k = h[7];
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = k + (ROR(e, 6) ^ ROR(e, 11) ^ ROR(e, 25)) + ((e & f) ^ (~e & g)) + sha_k[i] + w[i];
        uint32_t t2 = (ROR(a, 2) ^ ROR(a, 13) ^ ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        k = g, g = f, f = e, e = d + t1, d = c, c = b, b = a, a = t1 + t2;
    }
    h[0] += a, h[1] += b, h[2] += c, h[3] += d, h[4] += e, h[5] += f, h[6] += g, h[7] += k;
}

static void sha256(const uint8_t *data, size_t n, uint8_t out[32]) {
    uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    size_t i = 0;
    for (; i + 64 <= n; i += 64) sha_block(h, data + i);
    uint8_t tail[128] = {0};
    size_t r = n - i;
    memcpy(tail, data + i, r);
    tail[r] = 0x80;
    size_t tl = r + 9 <= 64 ? 64 : 128;
    uint64_t bits = (uint64_t)n * 8;
    for (int j = 0; j < 8; j++) tail[tl - 1 - j] = (uint8_t)(bits >> (8 * j));
    sha_block(h, tail);
    if (tl == 128) sha_block(h, tail + 64);
    for (int j = 0; j < 8; j++)
        for (int b = 0; b < 4; b++) out[4 * j + b] = (uint8_t)(h[j] >> (24 - 8 * b));
}

// ---------------------------------------------------------------- output buffer

static uint8_t *out;
static int64_t wpos;

static void put(int64_t off, uint64_t v, int n) {
    for (int i = 0; i < n; i++) out[off + i] = (uint8_t)(v >> (8 * i));
}
static void w32(uint32_t v) { put(wpos, v, 4), wpos += 4; }
static void w64(uint64_t v) { put(wpos, v, 8), wpos += 8; }
static void w16(uint16_t v) { put(wpos, v, 2), wpos += 2; }
static void w8(uint8_t v) { out[wpos++] = v; }
static void wname(const char *s) { // 16-byte, zero-padded
    memcpy(out + wpos, s, strlen(s));
    wpos += 16;
}
static void wstr_padded(const char *s, int64_t total) { // a C string padded with zeros to `total` bytes
    memcpy(out + wpos, s, strlen(s));
    wpos += total;
}
static void be32(int64_t off, uint32_t v) {
    for (int i = 0; i < 4; i++) out[off + i] = (uint8_t)(v >> (24 - 8 * i));
}
static void be64(int64_t off, uint64_t v) {
    be32(off, (uint32_t)(v >> 32));
    be32(off + 4, (uint32_t)v);
}

static void segment(const char *name, uint64_t vmaddr, uint64_t vmsize, uint64_t fileoff, uint64_t filesize, int prot,
                    int nsects) {
    w32(0x19); // LC_SEGMENT_64
    w32(72 + 80 * (uint32_t)nsects);
    wname(name);
    w64(vmaddr), w64(vmsize), w64(fileoff), w64(filesize);
    w32((uint32_t)prot), w32((uint32_t)prot), w32((uint32_t)nsects), w32(0);
}

static void section(const char *sect, const char *seg, int64_t addr, int64_t size, int64_t off, int log2align,
                    uint32_t flags) {
    wname(sect), wname(seg);
    w64((uint64_t)addr), w64((uint64_t)size);
    w32((uint32_t)off), w32((uint32_t)log2align), w32(0), w32(0);
    w32(flags), w32(0), w32(0), w32(0);
}

// growable byte buffer for __LINKEDIT pieces
typedef struct {
    uint8_t *p;
    int64_t n, cap;
} Bytes;

static void bput(Bytes *b, uint8_t v) {
    if (b->n == b->cap) {
        b->cap = b->cap ? b->cap * 2 : 256;
        b->p = realloc(b->p, (size_t)b->cap);
        if (!b->p) fatal("out of memory");
    }
    b->p[b->n++] = v;
}

static void buleb(Bytes *b, uint64_t v) {
    do {
        uint8_t c = v & 0x7f;
        v >>= 7;
        bput(b, (uint8_t)(c | (v ? 0x80 : 0)));
    } while (v);
}

static void bstr(Bytes *b, const char *s) {
    while (*s) bput(b, (uint8_t)*s++);
    bput(b, 0);
}

static int cmp_i64(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return x < y ? -1 : x > y;
}

// ---------------------------------------------------------------- the writer

enum { K_FUNC, K_DATA, K_BSS };
typedef struct {
    const char *name;
    int64_t addr, size;
    int kind;
    bool local; // private to its module (Func.local, Sym.local): no N_EXT, listed first
} OutSym;

void write_macho_dyld(const char *path) {
    Module *M = &g_mod;
    bool symbols = !g_strip, debug = g_debug && symbols;

    for (int i = 0; i < M->nsyms; i++)
        if (M->syms[i].sect != SEC_RODATA) M->syms[i].used = true;
    for (int i = 0; i < M->ndrelocs; i++)
        if (M->drelocs[i].target_sym >= 0) M->syms[M->drelocs[i].target_sym].used = true;

    // read-only symbols that hold addresses must be writable for dyld to slide them:
    // they go to __DATA,__const
    bool *has_ptr = xalloc((size_t)M->nsyms + 1);
    for (int i = 0; i < M->ndrelocs; i++) has_ptr[M->drelocs[i].sym] = true;
#define IN_TEXT(s, i) ((s)->sect == SEC_RODATA && (s)->used && !has_ptr[i])
#define IN_DCONST(s, i) ((s)->sect == SEC_RODATA && (s)->used && has_ptr[i])

    // ---- load commands (sizes are fixed: count them first)
    bool has_str = false, has_const = false, has_dconst = false, has_dsect = false, has_bss = false;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (IN_TEXT(s, i)) {
            if (s->align == 1) has_str = true;
            else has_const = true;
        }
        if (IN_DCONST(s, i)) has_dconst = true;
        if (s->sect == SEC_DATA) has_dsect = true;
        if (s->sect == SEC_BSS) has_bss = true;
    }
    int nt = 1 + has_str + has_const, nd = has_dconst + has_dsect + has_bss;
    bool has_data = nd > 0;
    int ndw = !symbols ? 0 : debug ? 4 : 1;
    const char *dylinker = "/usr/lib/dyld", *libsystem = "/usr/lib/libSystem.B.dylib";
    int64_t dylinker_cmd = align_up(12 + (int64_t)strlen(dylinker) + 1, 8);
    int64_t dylib_cmd = align_up(24 + (int64_t)strlen(libsystem) + 1, 8);
    int64_t cmds = 72                                   // __PAGEZERO
                   + 72 + 80 * nt                       // __TEXT
                   + (has_data ? 72 + 80 * nd : 0)      // __DATA
                   + (ndw ? 72 + 80 * ndw : 0)          // __DWARF
                   + 72                                 // __LINKEDIT
                   + 48                                 // LC_DYLD_INFO_ONLY
                   + 24 + 80                            // LC_SYMTAB, LC_DYSYMTAB
                   + dylinker_cmd + 24                  // LC_LOAD_DYLINKER, LC_UUID
                   + 24 + 24                            // LC_BUILD_VERSION, LC_MAIN
                   + dylib_cmd + 16 + 16;               // LC_LOAD_DYLIB, LC_FUNCTION_STARTS, LC_CODE_SIGNATURE
    int ncmds = 3 + has_data + (ndw ? 1 : 0) + 10; // segments, then the other commands
    int64_t hdr = 32 + cmds;

    // ---- __TEXT: headers, code, strings, constants
    int64_t text_off = align_up(hdr, 16);
    int64_t str_off = text_off + g_code_len, str_end = str_off;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (IN_TEXT(s, i) && s->align == 1) s->addr = BASE + str_end, str_end += s->size;
    }
    int64_t const_off = has_const ? align_up(str_end, 16) : str_end, ro_end = const_off;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (IN_TEXT(s, i) && s->align != 1) {
            ro_end = align_up(ro_end, s->align);
            s->addr = BASE + ro_end;
            ro_end += s->size;
        }
    }
    int64_t text_size = align_up(ro_end, PAGE);
    int64_t text_addr = BASE + text_off;
    g_text_addr = text_addr;

    // ---- __DATA: address-holding constants, data, bss
    int64_t data_off = text_size, d = 0; // d: offset within the segment
    int64_t dconst_start = 0;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (IN_DCONST(s, i)) d = align_up(d, s->align), s->addr = BASE + data_off + d, d += s->size;
    }
    int64_t dal = 16, bal = 16; // section alignment: 16, or more for globals with a larger `align(N)`
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_DATA && s->align > dal) dal = s->align;
        if (s->sect == SEC_BSS && s->align > bal) bal = s->align;
    }
    int dal_log2 = 0, bal_log2 = 0;
    while ((1LL << dal_log2) < dal) dal_log2++;
    while ((1LL << bal_log2) < bal) bal_log2++;
    int64_t dconst_end = d, dsect_start = align_up(d, dal);
    d = dsect_start;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_DATA) d = align_up(d, s->align), s->addr = BASE + data_off + d, d += s->size;
    }
    int64_t dsect_end = d, bss_start = align_up(d, bal);
    d = bss_start;
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->sect == SEC_BSS) d = align_up(d, s->align), s->addr = BASE + data_off + d, d += s->size;
    }
    int64_t bss_end = d;
    int64_t data_filesize = has_data ? align_up(dsect_end, PAGE) : 0;
    int64_t data_vmsize = has_data ? align_up(bss_end, PAGE) : 0;
    int64_t data_addr = BASE + data_off;

    // ---- symbols
    OutSym *osyms = NULL;
    int nosyms = 0;
    int64_t stub_len = g_code_len;
    for (int i = 0; i < M->nfuncs; i++)
        if (M->funcs[i]->reachable && M->funcs[i]->code_off < stub_len) stub_len = M->funcs[i]->code_off;
    OutSym st = {"start", text_addr, stub_len, K_FUNC, false};
    PUSH(osyms, nosyms, st);
    for (int i = 0; i < M->nfuncs; i++) {
        Func *f = M->funcs[i];
        if (!f->reachable) continue;
        OutSym o = {f->name, text_addr + f->code_off, f->code_len, K_FUNC, f->local};
        PUSH(osyms, nosyms, o);
    }
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (!s->name || s->sect == SEC_RODATA) continue;
        OutSym o = {s->name, s->addr, s->size, s->sect == SEC_BSS ? K_BSS : K_DATA, s->local};
        PUSH(osyms, nosyms, o);
    }

    // ---- __DWARF (in the file after __DATA; not mapped by dyld at run time, but a segment)
    int64_t file_after_data = data_off + data_filesize;
    Buf dw[4] = {{0}, {0}, {0}, {0}};
    int64_t dw_off[4] = {0}, dw_total = 0;
    static const char *dw_names[4] = {"__debug_abbrev", "__debug_info", "__debug_line", "__debug_frame"};
    int dw_first = debug ? 0 : 3;
    if (ndw) {
        if (debug) dwarf_build(text_addr, &dw[0], &dw[1], &dw[2]);
        dwarf_frame_build(text_addr, &dw[ndw - 1]);
        for (int i = 0; i < ndw; i++) dw_off[i] = file_after_data + dw_total, dw_total += dw[i].n;
    }
    int64_t dwarf_filesize = ndw ? align_up(dw_total, PAGE) : 0;
    int64_t dwarf_addr = data_addr + data_vmsize;

    // ---- __LINKEDIT: rebase opcodes, function starts, symbol table, strings, signature
    int64_t le_off = file_after_data + dwarf_filesize, le_addr = dwarf_addr + dwarf_filesize;
    int seg_data = 2; // segment index of __DATA (0 __PAGEZERO, 1 __TEXT)
    Bytes rebase = {0}, fstarts = {0}, strtab = {0};
    {
        int64_t *offs = xalloc(sizeof(int64_t) * (size_t)(M->ndrelocs + 1));
        for (int i = 0; i < M->ndrelocs; i++) offs[i] = M->syms[M->drelocs[i].sym].addr + M->drelocs[i].off - data_addr;
        qsort(offs, (size_t)M->ndrelocs, sizeof(int64_t), cmp_i64);
        if (M->ndrelocs) bput(&rebase, 0x11); // REBASE_OPCODE_SET_TYPE_IMM | REBASE_TYPE_POINTER
        for (int i = 0; i < M->ndrelocs; i++) {
            bput(&rebase, (uint8_t)(0x20 | seg_data)); // REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB
            buleb(&rebase, (uint64_t)offs[i]);
            bput(&rebase, 0x51); // REBASE_OPCODE_DO_REBASE_IMM_TIMES, 1
        }
        bput(&rebase, 0x00); // REBASE_OPCODE_DONE
        while (rebase.n % 8) bput(&rebase, 0);
        free(offs);
    }
    {
        int64_t prev = BASE;
        for (int i = 0; i < nosyms; i++) {
            if (osyms[i].kind != K_FUNC) continue;
            buleb(&fstarts, (uint64_t)(osyms[i].addr - prev));
            prev = osyms[i].addr;
        }
        bput(&fstarts, 0);
        while (fstarts.n % 8) bput(&fstarts, 0);
    }
    int nsym_out = symbols ? nosyms : 0;
    // the symbol table lists the local symbols first, then the external definitions (LC_DYSYMTAB
    // ranges); function starts above keep the address order of osyms
    OutSym *symtab = xalloc(sizeof(OutSym) * (size_t)(nosyms + 1));
    int nlocal = 0;
    for (int pass = 0, n = 0; pass < 2; pass++)
        for (int i = 0; i < nsym_out; i++)
            if (osyms[i].local == (pass == 0)) symtab[n++] = osyms[i], nlocal += pass == 0;
    uint32_t *name_at = xalloc(sizeof(uint32_t) * (size_t)(nosyms + 1));
    bput(&strtab, ' '); // index 0 and 1: ld64 starts the string table with " \0"
    bput(&strtab, 0);
    for (int i = 0; i < nsym_out; i++) {
        name_at[i] = (uint32_t)strtab.n;
        bput(&strtab, '_');
        bstr(&strtab, symtab[i].name);
    }
    while (strtab.n % 8) bput(&strtab, 0);
    int64_t rebase_off = le_off, fstarts_off = rebase_off + rebase.n, symtab_off = fstarts_off + fstarts.n;
    int64_t strtab_off = symtab_off + 16 * nsym_out, sig_off = align_up(strtab_off + strtab.n, 16);

    // the code signature: one CodeDirectory (version 0x20400) in a SuperBlob
    const char *slash = strrchr(path, '/');
    const char *ident = slash ? slash + 1 : path;
    int64_t ncode = (sig_off + 4095) / 4096;
    int64_t cd_hdr = 88, ident_len = (int64_t)strlen(ident) + 1;
    int64_t cd_len = cd_hdr + ident_len + 32 * ncode;
    int64_t sig_len = 12 + 8 + cd_len;
    int64_t sig_size = align_up(sig_len, 16);
    int64_t file_size = sig_off + sig_size;
    int64_t le_filesize = file_size - le_off;

    out = xalloc((size_t)file_size + 16);

    // ---- contents
    memcpy(out + text_off, g_code, (size_t)g_code_len);
    for (int i = 0; i < M->nsyms; i++) {
        Sym *s = &M->syms[i];
        if (s->bytes && s->used && s->sect != SEC_BSS) memcpy(out + (s->addr - BASE), s->bytes, (size_t)s->size);
    }
    for (int i = 0; i < ndw; i++)
        if (dw[i].n) memcpy(out + dw_off[i], dw[i].p, (size_t)dw[i].n);
    for (int i = 0; i < g_ncrelocs; i++) {
        CodeReloc *r = &g_crelocs[i];
        int64_t target = r->sym >= 0 ? M->syms[r->sym].addr : text_addr + M->funcs[r->fn]->code_off;
        T->apply_reloc(out + text_off + r->off, r, text_addr + r->off, target);
    }
    for (int i = 0; i < M->ndrelocs; i++) { // absolute pointers in data (rebased by dyld)
        DataReloc *r = &M->drelocs[i];
        int64_t target = r->target_sym >= 0 ? M->syms[r->target_sym].addr : text_addr + M->funcs[r->target_fn]->code_off;
        put(M->syms[r->sym].addr - BASE + r->off, (uint64_t)(target + r->addend), 8);
    }
    memcpy(out + rebase_off, rebase.p, (size_t)rebase.n);
    memcpy(out + fstarts_off, fstarts.p, (size_t)fstarts.n);
    memcpy(out + strtab_off, strtab.p, (size_t)strtab.n);
    wpos = symtab_off;
    int sect_dconst = nt + 1, sect_data = nt + 1 + has_dconst, sect_bss = nt + 1 + has_dconst + has_dsect;
    for (int i = 0; i < nsym_out; i++) { // nlist_64
        OutSym *s = &symtab[i];
        w32(name_at[i]);
        w8(s->local ? 0x0e : 0x0f); // N_SECT (| N_EXT)
        w8((uint8_t)(s->kind == K_FUNC ? 1 : s->kind == K_DATA ? sect_data : sect_bss));
        w16(0);
        w64((uint64_t)s->addr);
    }
    (void)sect_dconst;

    // ---- headers
    wpos = 0;
    w32(0xfeedfacf); // MH_MAGIC_64
    w32(T->macho_cputype), w32(T->macho_cpusubtype);
    w32(2); // MH_EXECUTE
    w32((uint32_t)ncmds), w32((uint32_t)cmds);
    w32(0x1 | 0x4 | 0x80 | 0x200000); // MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_PIE
    w32(0);
    segment("__PAGEZERO", 0, (uint64_t)BASE, 0, 0, 0, 0);
    segment("__TEXT", (uint64_t)BASE, (uint64_t)text_size, 0, (uint64_t)text_size, 5, nt);
    section("__text", "__TEXT", text_addr, g_code_len, text_off, 4, 0x80000400); // pure instructions
    if (has_str) section("__cstring", "__TEXT", BASE + str_off, str_end - str_off, str_off, 0, 0x2);
    if (has_const) section("__const", "__TEXT", BASE + const_off, ro_end - const_off, const_off, 4, 0);
    if (has_data) {
        segment("__DATA", (uint64_t)data_addr, (uint64_t)data_vmsize, (uint64_t)data_off, (uint64_t)data_filesize, 3, nd);
        if (has_dconst) section("__const", "__DATA", data_addr + dconst_start, dconst_end - dconst_start, data_off + dconst_start, 4, 0);
        if (has_dsect) section("__data", "__DATA", data_addr + dsect_start, dsect_end - dsect_start, data_off + dsect_start, dal_log2, 0);
        if (has_bss) section("__bss", "__DATA", data_addr + bss_start, bss_end - bss_start, 0, bal_log2, 0x1); // zero fill
    }
    if (ndw) {
        segment("__DWARF", (uint64_t)dwarf_addr, (uint64_t)dwarf_filesize, (uint64_t)file_after_data, (uint64_t)dw_total, 1, ndw);
        for (int i = 0; i < ndw; i++)
            section(dw_names[dw_first + i], "__DWARF", dwarf_addr + (dw_off[i] - file_after_data), dw[i].n, dw_off[i], 0, 0x02000000);
    }
    segment("__LINKEDIT", (uint64_t)le_addr, (uint64_t)align_up(le_filesize, PAGE), (uint64_t)le_off, (uint64_t)le_filesize, 1, 0);
    w32(0x80000022), w32(48); // LC_DYLD_INFO_ONLY: rebase only (no binds, no exports)
    w32((uint32_t)rebase_off), w32((uint32_t)rebase.n);
    w32(0), w32(0), w32(0), w32(0), w32(0), w32(0), w32(0), w32(0);
    w32(0x2), w32(24); // LC_SYMTAB
    w32((uint32_t)symtab_off), w32((uint32_t)nsym_out), w32((uint32_t)strtab_off), w32((uint32_t)strtab.n);
    w32(0xb), w32(80); // LC_DYSYMTAB: the local symbols, then the external definitions; nothing undefined
    w32(0), w32((uint32_t)nlocal), w32((uint32_t)nlocal), w32((uint32_t)(nsym_out - nlocal)), w32((uint32_t)nsym_out), w32(0);
    for (int i = 0; i < 12; i++) w32(0);
    w32(0xe), w32((uint32_t)dylinker_cmd), w32(12); // LC_LOAD_DYLINKER
    wstr_padded(dylinker, dylinker_cmd - 12);
    w32(0x1b), w32(24); // LC_UUID: a hash of the code, so the same program gets the same id
    {
        uint8_t h[32];
        sha256(g_code, (size_t)g_code_len, h);
        h[6] = (uint8_t)((h[6] & 0x0f) | 0x30), h[8] = (uint8_t)((h[8] & 0x3f) | 0x80); // a name-based UUID
        for (int i = 0; i < 16; i++) w8(h[i]);
    }
    w32(0x32), w32(24); // LC_BUILD_VERSION
    w32(1);             // PLATFORM_MACOS
    w32(0x000b0000);    // minimum macOS 11.0 (the first with arm64)
    w32(0x000b0000);    // sdk 11.0
    w32(0);             // no tools
    w32(0x80000028), w32(24); // LC_MAIN
    w64((uint64_t)text_off);  // entry: the stub at the start of the code
    w64(0);                   // default stack size
    w32(0xc), w32((uint32_t)dylib_cmd); // LC_LOAD_DYLIB
    w32(24), w32(2), w32(0x051f0000), w32(0x00010000); // name offset, timestamp, current 1311.0.0, compatibility 1.0.0
    wstr_padded(libsystem, dylib_cmd - 24);
    w32(0x26), w32(16); // LC_FUNCTION_STARTS
    w32((uint32_t)fstarts_off), w32((uint32_t)fstarts.n);
    w32(0x1d), w32(16); // LC_CODE_SIGNATURE
    w32((uint32_t)sig_off), w32((uint32_t)sig_size);
    if (wpos != hdr) fatal("internal error: Mach-O header size mismatch (%lld vs %lld)", (long long)wpos, (long long)hdr);

    // ---- the signature (big endian), over everything before it
    int64_t sb = sig_off, cd = sig_off + 20;
    be32(sb, 0xfade0cc0);             // CSMAGIC_EMBEDDED_SIGNATURE
    be32(sb + 4, (uint32_t)sig_len);
    be32(sb + 8, 1);                  // one blob
    be32(sb + 12, 0);                 // CSSLOT_CODEDIRECTORY
    be32(sb + 16, 20);                // at offset 20
    be32(cd, 0xfade0c02);             // CSMAGIC_CODEDIRECTORY
    be32(cd + 4, (uint32_t)cd_len);
    be32(cd + 8, 0x20400);            // version (with exec segment fields)
    be32(cd + 12, 0x20002);           // CS_ADHOC | CS_LINKER_SIGNED
    be32(cd + 16, (uint32_t)(cd_hdr + ident_len)); // hashOffset
    be32(cd + 20, (uint32_t)cd_hdr);  // identOffset
    be32(cd + 24, 0);                 // nSpecialSlots
    be32(cd + 28, (uint32_t)ncode);   // nCodeSlots
    be32(cd + 32, (uint32_t)sig_off); // codeLimit
    out[cd + 36] = 32;                // hashSize
    out[cd + 37] = 2;                 // CS_HASHTYPE_SHA256
    out[cd + 38] = 0;                 // platform
    out[cd + 39] = 12;                // log2 page size: 4 KiB
    // spare2, scatterOffset, teamOffset, spare3, codeLimit64 stay zero
    be64(cd + 64, 0);                         // execSegBase: __TEXT's file offset
    be64(cd + 72, (uint64_t)text_size);       // execSegLimit
    be64(cd + 80, 1);                         // CS_EXECSEG_MAIN_BINARY
    memcpy(out + cd + cd_hdr, ident, (size_t)ident_len);
    for (int64_t i = 0; i < ncode; i++) {
        int64_t from = i * 4096, n = sig_off - from < 4096 ? sig_off - from : 4096;
        sha256(out + from, (size_t)n, out + cd + cd_hdr + ident_len + 32 * i);
    }

    const char *dump = getenv("MAGNESIUM_DUMP_TEXT"); // raw code bytes, for checking the encoder
    if (dump) {
        FILE *df = fopen(dump, "wb");
        if (df) fwrite(out + text_off, 1, (size_t)g_code_len, df), fclose(df);
    }
    FILE *f = fopen(path, "wb");
    if (!f) fatal("cannot write `%s`", path);
    fwrite(out, 1, (size_t)file_size, f);
    fclose(f);
    chmod(path, 0755);
    free(has_ptr);
    free(rebase.p), free(fstarts.p), free(strtab.p);
}
