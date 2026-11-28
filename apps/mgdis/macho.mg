// mgdis - Mach-O 64-bit reader.
//
// Fills the tables of image.mg from a little-endian 64-bit Mach-O file (or
// the x86-64 slice of a universal file): LC_SEGMENT_64 commands give the
// segments and sections, LC_SYMTAB the symbols, LC_UNIXTHREAD or LC_MAIN the
// entry point, and LC_FUNCTION_STARTS the function boundaries, which name
// functions that have no symbol.

const DMACHO_LC_SEGMENT_64 = 0x19;
const DMACHO_LC_SYMTAB = 0x2;
const DMACHO_LC_UNIXTHREAD = 0x5;
const DMACHO_LC_FUNCTION_STARTS = 0x26;
const DMACHO_LC_MAIN = 0x80000028;
const DMACHO_LC_DATA_IN_CODE = 0x29;
const DMACHO_LC_DYSYMTAB = 0xb;

// where LC_SYMTAB put things (checked to be inside the file), for the import tables
var dmacho_symoff: u64;
var dmacho_nsyms: u64;
var dmacho_stroff: u64;
var dmacho_strsize: u64;

fn dmacho_cmd_name(cmd: u64) *u8 {
    match cmd {
        0x1 => { return "LC_SEGMENT"; }
        0x2 => { return "LC_SYMTAB"; }
        0x4 => { return "LC_THREAD"; }
        0x5 => { return "LC_UNIXTHREAD"; }
        0xb => { return "LC_DYSYMTAB"; }
        0xc => { return "LC_LOAD_DYLIB"; }
        0xd => { return "LC_ID_DYLIB"; }
        0xe => { return "LC_LOAD_DYLINKER"; }
        0x19 => { return "LC_SEGMENT_64"; }
        0x1b => { return "LC_UUID"; }
        0x1d => { return "LC_CODE_SIGNATURE"; }
        0x22 => { return "LC_DYLD_INFO"; }
        0x80000022 => { return "LC_DYLD_INFO_ONLY"; }
        0x24 => { return "LC_VERSION_MIN_MACOSX"; }
        0x26 => { return "LC_FUNCTION_STARTS"; }
        0x80000028 => { return "LC_MAIN"; }
        0x29 => { return "LC_DATA_IN_CODE"; }
        0x2a => { return "LC_SOURCE_VERSION"; }
        0x32 => { return "LC_BUILD_VERSION"; }
        0x80000033 => { return "LC_DYLD_EXPORTS_TRIE"; }
        0x80000034 => { return "LC_DYLD_CHAINED_FIXUPS"; }
        else => { return "LC_?"; }
    }
}

fn dmacho_sect_kind(flags: u64) *u8 {
    match flags & 0xff {
        0x0 => {
            if flags & 0x02000000 != 0 { return "debug"; }
            if flags & 0x80000400 != 0 { return "code"; }
            return "regular";
        }
        0x1 => { return "zerofill"; }
        0x2 => { return "cstrings"; }
        0x3 => { return "literal4"; }
        0x4 => { return "literal8"; }
        0x5 => { return "literal ptrs"; }
        0x6 => { return "got"; }
        0x7 => { return "lazy ptrs"; }
        0x8 => { return "stubs"; }
        0x9 => { return "init ptrs"; }
        0xc => { return "zerofill"; }
        0xe => { return "literal16"; }
        0x11 => { return "tls data"; }
        0x12 => { return "tls zerofill"; }
        else => { return "other"; }
    }
}

// Copy a 16-byte, zero-padded name field.
fn dmacho_name16(off: u64) *u8 { return dimg_name(off, 16); }

// One LC_SEGMENT_64 command at `off`, `size` bytes long.
fn dmacho_segment(off: u64, size: u64) bool {
    if size < 72 { return dimg_fail("Mach-O segment command is smaller than 72 bytes"); }
    var g: DisSeg;
    g.name = dmacho_name16(off + 8);
    g.vaddr = dimg_u64(off + 24);
    g.vsize = dimg_u64(off + 32);
    g.off = dimg_u64(off + 40);
    g.fsize = dimg_u64(off + 48);
    let prot = dimg_u32(off + 60);
    g.prot = (prot & 7) as i64; // VM_PROT_READ 1, WRITE 2, EXECUTE 4: the same bits
    let nsects = dimg_u32(off + 64);
    if nsects > (size - 72) / 80 { return dimg_fail("Mach-O segment command has more sections than fit in it"); }
    dimg_add_seg(g);
    for j in 0..nsects as i64 {
        let so = off + 72 + j as u64 * 80;
        let flags = dimg_u32(so + 64);
        let typ = flags & 0xff;
        var s: DisSect;
        s.name = dmacho_name16(so);
        s.seg = dmacho_name16(so + 16);
        s.kind = dmacho_sect_kind(flags);
        s.addr = dimg_u64(so + 32);
        s.size = dimg_u64(so + 40);
        s.off = dimg_u32(so + 48);
        s.filled = typ != 0x1 && typ != 0xc && typ != 0x12;
        s.alloc = flags & 0x02000000 == 0;
        s.write = g.prot & 2 != 0;
        s.exec = flags & 0x80000400 != 0;
        s.cstr = typ == 0x2;
        s.debug = flags & 0x02000000 != 0;
        s.mtype = typ;
        s.aux1 = dimg_u32(so + 68);
        s.aux2 = dimg_u32(so + 72);
        dimg_add_sect(s);
    }
    return true;
}

fn dmacho_symtab(off: u64, size: u64) bool {
    if size < 24 { return dimg_fail("Mach-O LC_SYMTAB command is smaller than 24 bytes"); }
    let symoff = dimg_u32(off + 8);
    let nsyms = dimg_u32(off + 12);
    let stroff = dimg_u32(off + 16);
    let strsize = dimg_u32(off + 20);
    if !dimg_ok(symoff, nsyms * 16) { return dimg_fail("Mach-O symbol table extends past the end of the file"); }
    if !dimg_ok(stroff, strsize) { return dimg_fail("Mach-O string table extends past the end of the file"); }
    dimg_symtab_count = nsyms as i64;
    dmacho_symoff = symoff;
    dmacho_nsyms = nsyms;
    dmacho_stroff = stroff;
    dmacho_strsize = strsize;
    for i in 0..nsyms as i64 {
        let e = symoff + i as u64 * 16;
        let strx = dimg_u32(e);
        let typ = dimg_u8(e + 4);
        let sect = dimg_u8(e + 5);
        if typ & 0xe0 != 0 { continue; }                 // debugger (stab) entry
        if typ & 0x0e != 0x0e { continue; }              // not defined in a section
        if sect == 0 || sect as i64 > dimg_nsects { continue; }
        if strx == 0 || strx >= strsize { continue; }
        var s: DisSym;
        s.name = dimg_name(stroff + strx, strsize - strx);
        if s.name[0] == 0 { continue; }
        s.addr = dimg_u64(e + 8);
        s.size = 0; // Mach-O symbols have no size
        s.sect = sect as i64 - 1;
        s.kind = DIS_SYM_OBJECT;
        if dimg_sects[s.sect].exec { s.kind = DIS_SYM_FUNC; }
        s.global = typ & 1 != 0;
        dimg_add_sym(s);
    }
    return true;
}

// LC_FUNCTION_STARTS: ULEB128 deltas between function addresses, starting at
// the address of __TEXT. A function without a symbol gets the name func_<address>.
fn dmacho_function_starts(dataoff: u64, datasize: u64, text_base: u64) bool {
    if !dimg_ok(dataoff, datasize) { return dimg_fail("Mach-O function starts table extends past the end of the file"); }
    dimg_sort_syms(); // dimg_sym_lower needs the order
    let known = dimg_nsyms;
    var addr = text_base;
    var pos: u64 = 0;
    dimg_fstarts = 0;
    while pos < datasize {
        var delta: u64 = 0;
        var shift: u64 = 0;
        loop {
            if pos >= datasize { return true; } // ran off the end in the middle of a number
            let b = dimg_u8(dataoff + pos);
            pos += 1;
            if shift < 64 { delta |= (b & 0x7f) << shift; }
            shift += 7;
            if b & 0x80 == 0 { break; }
        }
        if delta == 0 { break; } // terminator
        addr += delta;
        dimg_fstarts += 1;
        // the first `known` entries are sorted; anything added below is not searched
        var lo = 0;
        var hi = known;
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            if dimg_syms[mid].addr < addr { lo = mid + 1; } else { hi = mid; }
        }
        if lo < known && dimg_syms[lo].addr == addr { continue; }
        let si = dimg_sect_at(addr);
        if si < 0 { continue; }
        var s: DisSym;
        s.name = dimg_hex_name("func_", addr);
        s.addr = addr;
        s.sect = si;
        s.kind = DIS_SYM_FUNC;
        s.synth = true;
        dimg_add_sym(s);
    }
    return true;
}

fn dmacho_join(a: *u8, b: *u8) *u8 {
    let na = strlen(a);
    let nb = strlen(b);
    let s: *u8 = alloc(na + nb + 1);
    mem_copy(s, a, na);
    mem_copy(s + na, b, nb + 1);
    return s;
}

// Imported functions are reached through stubs (in __stubs) that jump through
// pointers (in __la_symbol_ptr / __got). The indirect symbol table says which
// import each stub and each pointer belongs to; name them after it:
// `_printf$stub`, `_printf$ptr`.
fn dmacho_imports(indoff: u64, nind: u64) {
    if dmacho_nsyms == 0 || !dimg_ok(indoff, nind * 4) { return; }
    let nsects = dimg_nsects;
    for si in 0..nsects {
        let s = &dimg_sects[si];
        var entsize: u64 = 8;
        var suffix = "$ptr";
        var kind = DIS_SYM_OBJECT;
        if s.mtype == 0x8 {
            entsize = s.aux2;
            suffix = "$stub";
            kind = DIS_SYM_FUNC;
        } else if s.mtype != 0x6 && s.mtype != 0x7 {
            continue;
        }
        if entsize == 0 { continue; }
        let count = s.size / entsize;
        for k in 0..count as i64 {
            let slot = s.aux1 + k as u64;
            if slot >= nind { break; }
            let symi = dimg_u32(indoff + slot * 4);
            if symi >= dmacho_nsyms { continue; } // also skips the "local" and "absolute" markers
            let strx = dimg_u32(dmacho_symoff + symi * 16);
            if strx == 0 || strx >= dmacho_strsize { continue; }
            let name = dimg_name(dmacho_stroff + strx, dmacho_strsize - strx);
            if name[0] == 0 { continue; }
            var y: DisSym;
            y.name = dmacho_join(name, suffix);
            y.addr = s.addr + k as u64 * entsize;
            y.size = entsize;
            y.sect = si;
            y.kind = kind;
            y.synth = true;
            dimg_add_sym(y);
        }
    }
}

// LC_DATA_IN_CODE: (file offset, length, kind) for every piece of data the
// compiler placed between functions. Without it, jump tables would be
// decoded as nonsense instructions.
fn dmacho_data_in_code(dataoff: u64, datasize: u64) bool {
    if !dimg_ok(dataoff, datasize) { return dimg_fail("Mach-O data-in-code table extends past the end of the file"); }
    for i in 0..(datasize / 8) as i64 {
        let e = dataoff + i as u64 * 8;
        let off = dimg_u32(e);
        let len = dimg_u16(e + 4);
        let kind = dimg_u16(e + 6);
        if len == 0 { continue; }
        // the offset is a file offset; find the section it falls in
        for si in 0..dimg_nsects {
            let s = &dimg_sects[si];
            if !s.filled || off < s.off || off - s.off >= s.size { continue; }
            var d: DisData;
            d.addr = s.addr + (off - s.off);
            d.len = len;
            d.unit = 1;
            if kind == 3 { d.unit = 2; } else if kind == 4 || kind == 5 { d.unit = 4; }
            dimg_add_dic(d);
            break;
        }
    }
    return true;
}

fn dmacho_parse() bool {
    dimg_format = DIS_FMT_MACHO;
    dimg_format_name = "mach-o 64-bit x86-64";
    dimg_fstarts = -1;
    if !dimg_ok(0, 8) { return dimg_fail("truncated Mach-O header"); }
    var magic = dimg_u32(0);
    if magic == 0xbebafeca || magic == 0xbfbafeca {
        // universal file: big-endian table of slices; take the x86-64 one
        let wide = magic == 0xbfbafeca;
        let narch = dimg_be32(4);
        var entry: u64 = 20;
        if wide { entry = 32; }
        if !dimg_ok(8, narch * entry) { return dimg_fail("universal Mach-O header extends past the end of the file"); }
        var found = false;
        for i in 0..narch as i64 {
            let a = 8 + i as u64 * entry;
            if dimg_be32(a) != 0x01000007 { continue; }
            var off = dimg_be32(a + 8);
            var size = dimg_be32(a + 12);
            if wide {
                off = (dimg_be32(a + 8) << 32) | dimg_be32(a + 12);
                size = (dimg_be32(a + 16) << 32) | dimg_be32(a + 20);
            }
            if !dimg_ok(off, size) { return dimg_fail("universal Mach-O slice extends past the end of the file"); }
            dimg_data = dimg_data + off as i64;
            dimg_len = size;
            found = true;
            break;
        }
        if !found { return dimg_fail("universal Mach-O file has no x86-64 slice"); }
        dimg_note = "universal file: showing the x86-64 slice (offsets are relative to it)";
        magic = dimg_u32(0);
    }
    if magic == 0xfeedface { return dimg_fail("32-bit Mach-O files are not supported"); }
    if magic != 0xfeedfacf { return dimg_fail("unrecognized Mach-O header"); }
    if !dimg_ok(0, 32) { return dimg_fail("truncated Mach-O header"); }
    let cputype = dimg_u32(4);
    dimg_x86_64 = cputype == 0x01000007;
    dimg_machine = "x86-64";
    if !dimg_x86_64 {
        dimg_format_name = "mach-o 64-bit";
        dimg_machine = "not x86-64";
        if cputype == 0x0100000c { dimg_machine = "arm64"; }
    }
    match dimg_u32(12) {
        1 => { dimg_type_name = "relocatable object (MH_OBJECT)"; }
        2 => { dimg_type_name = "executable (MH_EXECUTE)"; }
        6 => { dimg_type_name = "dynamic library (MH_DYLIB)"; }
        8 => { dimg_type_name = "bundle (MH_BUNDLE)"; }
        else => { dimg_type_name = "unknown"; }
    }
    let ncmds = dimg_u32(16);
    let sizeofcmds = dimg_u32(20);
    if !dimg_ok(32, sizeofcmds) { return dimg_fail("Mach-O load commands extend past the end of the file"); }
    let end = 32 + sizeofcmds;

    var off: u64 = 32;
    var text_base: u64 = 0;
    var have_text = false;
    var entry_off: u64 = 0;
    var have_main = false;
    var fs_off: u64 = 0;
    var fs_size: u64 = 0;
    var have_fs = false;
    var sym_off: u64 = 0;
    var sym_size: u64 = 0;
    var dic_off: u64 = 0;
    var dic_size: u64 = 0;
    var ind_off: u64 = 0;
    var ind_count: u64 = 0;
    for i in 0..ncmds as i64 {
        if end - off < 8 { return dimg_fail("Mach-O load command table is shorter than the header says"); }
        let cmd = dimg_u32(off);
        let size = dimg_u32(off + 4);
        if size < 8 || size > end - off { return dimg_fail("Mach-O load command has an impossible size"); }
        dimg_add_cmd(DisCmd { cmd: cmd, size: size, off: off });
        match cmd {
            DMACHO_LC_SEGMENT_64 => {
                if !dmacho_segment(off, size) { return false; }
                let g = &dimg_segs[dimg_nsegs - 1];
                if !have_text && str_eq(g.name, "__TEXT") {
                    text_base = g.vaddr;
                    have_text = true;
                }
            }
            DMACHO_LC_SYMTAB => {
                sym_off = off;
                sym_size = size;
            }
            DMACHO_LC_FUNCTION_STARTS => {
                if size < 16 { return dimg_fail("Mach-O LC_FUNCTION_STARTS command is smaller than 16 bytes"); }
                fs_off = dimg_u32(off + 8);
                fs_size = dimg_u32(off + 12);
                have_fs = true;
            }
            DMACHO_LC_UNIXTHREAD => {
                // flavor, count, then the registers; x86_THREAD_STATE64 has rip as its 17th
                if size >= 16 + 21 * 8 && dimg_u32(off + 8) == 4 {
                    dimg_entry = dimg_u64(off + 16 + 16 * 8);
                    dimg_has_entry = true;
                }
            }
            DMACHO_LC_DYSYMTAB => {
                if size >= 64 {
                    ind_off = dimg_u32(off + 56);
                    ind_count = dimg_u32(off + 60);
                }
            }
            DMACHO_LC_DATA_IN_CODE => {
                if size < 16 { return dimg_fail("Mach-O LC_DATA_IN_CODE command is smaller than 16 bytes"); }
                dic_off = dimg_u32(off + 8);
                dic_size = dimg_u32(off + 12);
            }
            DMACHO_LC_MAIN => {
                if size < 24 { return dimg_fail("Mach-O LC_MAIN command is smaller than 24 bytes"); }
                entry_off = dimg_u64(off + 8);
                have_main = true;
            }
            else => { }
        }
        off += size;
    }
    if have_main && have_text {
        dimg_entry = text_base + entry_off;
        dimg_has_entry = true;
    }
    // symbols refer to sections by number, so they are read once all segments are known
    if sym_size != 0 {
        if !dmacho_symtab(sym_off, sym_size) { return false; }
    }
    if ind_count != 0 { dmacho_imports(ind_off, ind_count); }
    if dic_size != 0 {
        if !dmacho_data_in_code(dic_off, dic_size) { return false; }
    }
    if have_fs && have_text {
        if !dmacho_function_starts(fs_off, fs_size, text_base) { return false; }
    }
    dimg_finish_syms();
    return true;
}
