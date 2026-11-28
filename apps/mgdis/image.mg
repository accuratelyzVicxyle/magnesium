// mgdis - the format-independent picture of an executable.
//
// The ELF and Mach-O readers both fill in the same tables: segments (what
// the kernel maps), sections (how the file is divided), and symbols (named
// addresses). Everything after the readers works on these tables only.
//
// Every access to the file goes through the bounds-checked readers below, so
// a truncated or hostile file can make a reader give up with an error, but
// never read outside the buffer.

const DIS_FMT_NONE = 0;
const DIS_FMT_ELF = 1;
const DIS_FMT_MACHO = 2;

const DIS_SYM_OTHER = 0;
const DIS_SYM_FUNC = 1;
const DIS_SYM_OBJECT = 2;

const DIS_NAME_MAX = 512;

struct DisSeg {
    name: *u8,     // "LOAD", "__TEXT", ...
    vaddr: u64,
    vsize: u64,
    off: u64,
    fsize: u64,
    prot: i64,     // bit 0 read, bit 1 write, bit 2 execute
}

struct DisSect {
    name: *u8,     // ".text", "__text", ...
    seg: *u8,      // owning Mach-O segment ("" on ELF)
    kind: *u8,     // short description of the section type, for -h
    addr: u64,
    size: u64,
    off: u64,      // file offset of the contents
    filled: bool,  // the file holds the contents (false for .bss and other zero-fill)
    exec: bool,    // contains instructions
    write: bool,
    alloc: bool,   // mapped when the program runs
    cstr: bool,    // holds only C string literals
    debug: bool,
    mtype: u64,    // Mach-O section type (low byte of the flags)
    aux1: u64,     // Mach-O reserved1: first entry in the indirect symbol table
    aux2: u64,     // Mach-O reserved2: size of one stub
}

struct DisSym {
    name: *u8,
    addr: u64,
    size: u64,     // as recorded in the file; 0 when the format has no sizes
    extent: u64,   // size used for lookups: `size`, or the distance to the next symbol
    kind: i64,     // DIS_SYM_*
    sect: i64,     // index into dimg_sects, or -1
    global: bool,
    synth: bool,   // made up by mgdis (function starts, import stubs, call targets), not in the symbol table
    soft: bool,    // a guess: labels code but does not force the decoder to restart there
}

// One Mach-O load command, kept only so -h can list them.
struct DisCmd {
    cmd: u64,
    size: u64,
    off: u64,
}

// A stretch of a code section that holds data (Mach-O LC_DATA_IN_CODE:
// jump tables, mostly). `unit` is the size of one entry: 1, 2 or 4 bytes.
struct DisData {
    addr: u64,
    len: u64,
    unit: i64,
}

var dimg_data: *u8;
var dimg_len: u64;
var dimg_err: *u8;        // why the last reader failed
var dimg_format: i64;
var dimg_format_name: *u8;
var dimg_type_name: *u8;  // "executable", "shared object", ...
var dimg_x86_64: bool;
var dimg_machine: *u8;
var dimg_entry: u64;
var dimg_has_entry: bool;
var dimg_fstarts: i64;    // Mach-O: number of LC_FUNCTION_STARTS entries, -1 if absent
var dimg_symtab_count: i64; // entries in the file's symbol table (before filtering)
var dimg_note: *u8;       // an oddity worth telling the user about, or null

var dimg_segs: *DisSeg;
var dimg_nsegs: i64;
var dimg_segs_cap: i64;
var dimg_sects: *DisSect;
var dimg_nsects: i64;
var dimg_sects_cap: i64;
var dimg_syms: *DisSym;
var dimg_nsyms: i64;
var dimg_syms_cap: i64;
var dimg_dic: *DisData;   // sorted by address
var dimg_ndic: i64;
var dimg_dic_cap: i64;
var dimg_cmds: *DisCmd;
var dimg_ncmds: i64;
var dimg_cmds_cap: i64;

// ---------------------------------------------------------------- checked reads

// Are the `n` bytes at file offset `off` inside the file?
fn dimg_ok(off: u64, n: u64) bool {
    return off <= dimg_len && n <= dimg_len - off;
}

fn dimg_u8(off: u64) u64 {
    if off >= dimg_len { return 0; }
    return dimg_data[off as i64] as u64;
}

fn dimg_u16(off: u64) u64 {
    if !dimg_ok(off, 2) { return 0; }
    let p = dimg_data + off as i64;
    return p[0] as u64 | (p[1] as u64 << 8);
}

fn dimg_u32(off: u64) u64 {
    if !dimg_ok(off, 4) { return 0; }
    let p = dimg_data + off as i64;
    return p[0] as u64 | (p[1] as u64 << 8) | (p[2] as u64 << 16) | (p[3] as u64 << 24);
}

fn dimg_u64(off: u64) u64 {
    if !dimg_ok(off, 8) { return 0; }
    return dimg_u32(off) | (dimg_u32(off + 4) << 32);
}

// Big-endian 32-bit (fat Mach-O headers).
fn dimg_be32(off: u64) u64 {
    if !dimg_ok(off, 4) { return 0; }
    let p = dimg_data + off as i64;
    return p[3] as u64 | (p[2] as u64 << 8) | (p[1] as u64 << 16) | (p[0] as u64 << 24);
}

// Copy a name out of the file: up to `limit` bytes starting at `off`, ending
// at the first NUL or the end of the file. Bytes that are not printable ASCII
// become '?', so a hostile name cannot disturb the terminal.
fn dimg_name(off: u64, limit: u64) *u8 {
    var n: u64 = 0;
    var max = limit;
    if max > DIS_NAME_MAX { max = DIS_NAME_MAX; }
    while n < max && off + n < dimg_len && off + n >= off && dimg_data[(off + n) as i64] != 0 { n += 1; }
    let s: *u8 = alloc(n as i64 + 1);
    for i in 0..n as i64 {
        let c = dimg_data[off as i64 + i];
        if c >= ' ' && c < 127 { s[i] = c; } else { s[i] = '?'; }
    }
    s[n as i64] = 0;
    return s;
}

// A made-up name: prefix followed by the address in hexadecimal.
fn dimg_hex_name(prefix: *u8, v: u64) *u8 {
    let n = strlen(prefix);
    let s: *u8 = alloc(n + 17);
    mem_copy(s, prefix, n);
    var digits = 1;
    while digits < 16 && (v >> (digits * 4) as u64) != 0 { digits += 1; }
    for i in 0..digits {
        let d = (v >> ((digits - 1 - i) * 4) as u64) & 15;
        if d < 10 { s[n + i] = d as u8 + '0'; } else { s[n + i] = (d - 10) as u8 + 'a'; }
    }
    s[n + digits] = 0;
    return s;
}

fn dimg_fail(msg: *u8) bool {
    dimg_err = msg;
    return false;
}

// ---------------------------------------------------------------- tables

fn dimg_add_seg(s: DisSeg) {
    if dimg_nsegs == dimg_segs_cap {
        dimg_segs_cap = dimg_segs_cap * 2 + 16;
        dimg_segs = realloc(dimg_segs, dimg_segs_cap * sizeof(DisSeg));
    }
    dimg_segs[dimg_nsegs] = s;
    dimg_nsegs += 1;
}

fn dimg_add_sect(s: DisSect) {
    if dimg_nsects == dimg_sects_cap {
        dimg_sects_cap = dimg_sects_cap * 2 + 16;
        dimg_sects = realloc(dimg_sects, dimg_sects_cap * sizeof(DisSect));
    }
    dimg_sects[dimg_nsects] = s;
    dimg_nsects += 1;
}

fn dimg_add_sym(s: DisSym) {
    if dimg_nsyms == dimg_syms_cap {
        dimg_syms_cap = dimg_syms_cap * 2 + 64;
        dimg_syms = realloc(dimg_syms, dimg_syms_cap * sizeof(DisSym));
    }
    dimg_syms[dimg_nsyms] = s;
    dimg_nsyms += 1;
}

fn dimg_add_cmd(c: DisCmd) {
    if dimg_ncmds == dimg_cmds_cap {
        dimg_cmds_cap = dimg_cmds_cap * 2 + 16;
        dimg_cmds = realloc(dimg_cmds, dimg_cmds_cap * sizeof(DisCmd));
    }
    dimg_cmds[dimg_ncmds] = c;
    dimg_ncmds += 1;
}

fn dimg_add_dic(d: DisData) {
    if dimg_ndic == dimg_dic_cap {
        dimg_dic_cap = dimg_dic_cap * 2 + 16;
        dimg_dic = realloc(dimg_dic, dimg_dic_cap * sizeof(DisData));
    }
    // keep the table sorted by address (it nearly always arrives that way)
    var i = dimg_ndic;
    while i > 0 && dimg_dic[i - 1].addr > d.addr {
        dimg_dic[i] = dimg_dic[i - 1];
        i -= 1;
    }
    dimg_dic[i] = d;
    dimg_ndic += 1;
}

// Index of the first data-in-code range that ends after `addr` (dimg_ndic if none).
fn dimg_dic_from(addr: u64) i64 {
    var lo = 0;
    var hi = dimg_ndic;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if dimg_dic[mid].addr + dimg_dic[mid].len <= addr { lo = mid + 1; } else { hi = mid; }
    }
    return lo;
}

// Index of the section holding address `addr`, or -1.
fn dimg_sect_at(addr: u64) i64 {
    for i in 0..dimg_nsects {
        let s = &dimg_sects[i];
        if s.alloc && addr >= s.addr && addr - s.addr < s.size { return i; }
    }
    return -1;
}

fn dimg_sect_named(name: *u8) i64 {
    for i in 0..dimg_nsects {
        if str_eq(dimg_sects[i].name, name) { return i; }
    }
    return -1;
}

// Pointer to the file bytes of section `si` (null if the file does not hold them all).
fn dimg_sect_bytes(si: i64) *u8 {
    let s = &dimg_sects[si];
    if !s.filled || !dimg_ok(s.off, s.size) { return null; }
    return dimg_data + s.off as i64;
}

// ---------------------------------------------------------------- symbols

fn dimg_str_less(a: *u8, b: *u8) bool {
    var i = 0;
    while a[i] != 0 && a[i] == b[i] { i += 1; }
    return a[i] < b[i];
}

// Order: by address; at one address functions first, then real symbols before
// made-up ones, then by name, so the order (and so the output) is deterministic.
fn dimg_sym_less(a: *DisSym, b: *DisSym) bool {
    if a.addr != b.addr { return a.addr < b.addr; }
    if a.kind != b.kind { return a.kind == DIS_SYM_FUNC || (a.kind == DIS_SYM_OBJECT && b.kind == DIS_SYM_OTHER); }
    if a.synth != b.synth { return b.synth; }
    return dimg_str_less(a.name, b.name);
}

fn dimg_sift(start: i64, end: i64) {
    var root = start;
    loop {
        var child = root * 2 + 1;
        if child >= end { break; }
        if child + 1 < end && dimg_sym_less(&dimg_syms[child], &dimg_syms[child + 1]) { child += 1; }
        if !dimg_sym_less(&dimg_syms[root], &dimg_syms[child]) { break; }
        let t = dimg_syms[root];
        dimg_syms[root] = dimg_syms[child];
        dimg_syms[child] = t;
        root = child;
    }
}

// Heap sort: in place, and no worst case on already-sorted tables.
fn dimg_sort_syms() {
    let n = dimg_nsyms;
    var i = n / 2 - 1;
    while i >= 0 {
        dimg_sift(i, n);
        i -= 1;
    }
    var end = n - 1;
    while end > 0 {
        let t = dimg_syms[0];
        dimg_syms[0] = dimg_syms[end];
        dimg_syms[end] = t;
        dimg_sift(0, end);
        end -= 1;
    }
}

// Index of the first symbol with address >= addr (dimg_nsyms if none).
fn dimg_sym_lower(addr: u64) i64 {
    var lo = 0;
    var hi = dimg_nsyms;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if dimg_syms[mid].addr < addr { lo = mid + 1; } else { hi = mid; }
    }
    return lo;
}

// Sort the table and give every symbol an extent: its recorded size, or else
// the distance to the next symbol or to the end of its section.
fn dimg_finish_syms() {
    dimg_sort_syms();
    for i in 0..dimg_nsyms {
        let s = &dimg_syms[i];
        s.extent = s.size;
        if s.size != 0 { continue; }
        var limit: u64 = 0;
        if s.sect >= 0 {
            let sc = &dimg_sects[s.sect];
            if s.addr >= sc.addr && s.addr - sc.addr <= sc.size { limit = sc.addr + sc.size - s.addr; }
        }
        var j = i + 1;
        while j < dimg_nsyms && dimg_syms[j].addr == s.addr { j += 1; }
        if j < dimg_nsyms && (limit == 0 || dimg_syms[j].addr - s.addr < limit) && dimg_syms[j].sect == s.sect {
            limit = dimg_syms[j].addr - s.addr;
        }
        s.extent = limit;
    }
}

// The symbol that covers `addr`: index into dimg_syms, or -1. Among several
// symbols at one address the first in sort order wins.
fn dimg_sym_for(addr: u64) i64 {
    var i = dimg_sym_lower(addr);
    if i < dimg_nsyms && dimg_syms[i].addr == addr { return i; }
    // otherwise look at the symbols just below; a few steps cover nested ones
    var tries = 0;
    while i > 0 && tries < 8 {
        i -= 1;
        let s = &dimg_syms[i];
        if addr - s.addr < s.extent {
            // step back to the first symbol at this address
            while i > 0 && dimg_syms[i - 1].addr == s.addr && addr - s.addr < dimg_syms[i - 1].extent { i -= 1; }
            return i;
        }
        tries += 1;
    }
    return -1;
}

fn dimg_sym_named(name: *u8) i64 {
    for i in 0..dimg_nsyms {
        if str_eq(dimg_syms[i].name, name) { return i; }
    }
    // Mach-O names carry a leading underscore; accept the name without it
    for i in 0..dimg_nsyms {
        let n = dimg_syms[i].name;
        if n[0] == '_' && str_eq(n + 1, name) { return i; }
    }
    return -1;
}
