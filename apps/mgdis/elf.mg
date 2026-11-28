// mgdis - ELF64 reader.
//
// Fills the tables of image.mg from a little-endian ELF64 file: program
// headers become segments, section headers become sections, and .symtab
// (or .dynsym when there is no .symtab) becomes the symbol table.

const DELF_SHT_PROGBITS = 1;
const DELF_SHT_SYMTAB = 2;
const DELF_SHT_STRTAB = 3;
const DELF_SHT_NOBITS = 8;
const DELF_SHT_DYNSYM = 11;

var delf_shoff: u64;
var delf_shnum: u64;
var delf_shentsize: u64;

fn delf_sect_type_name(t: u64) *u8 {
    match t {
        0 => { return "NULL"; }
        1 => { return "PROGBITS"; }
        2 => { return "SYMTAB"; }
        3 => { return "STRTAB"; }
        4 => { return "RELA"; }
        5 => { return "HASH"; }
        6 => { return "DYNAMIC"; }
        7 => { return "NOTE"; }
        8 => { return "NOBITS"; }
        9 => { return "REL"; }
        11 => { return "DYNSYM"; }
        14 => { return "INIT_ARRAY"; }
        15 => { return "FINI_ARRAY"; }
        0x6ffffff6 => { return "GNU_HASH"; }
        0x6ffffffd => { return "VERDEF"; }
        0x6ffffffe => { return "VERNEED"; }
        0x6fffffff => { return "VERSYM"; }
        else => { return "OTHER"; }
    }
}

fn delf_seg_type_name(t: u64) *u8 {
    match t {
        0 => { return "NULL"; }
        1 => { return "LOAD"; }
        2 => { return "DYNAMIC"; }
        3 => { return "INTERP"; }
        4 => { return "NOTE"; }
        6 => { return "PHDR"; }
        7 => { return "TLS"; }
        0x6474e550 => { return "GNU_EH_FRAME"; }
        0x6474e551 => { return "GNU_STACK"; }
        0x6474e552 => { return "GNU_RELRO"; }
        0x6474e553 => { return "GNU_PROPERTY"; }
        else => { return "OTHER"; }
    }
}

fn delf_name_starts(s: *u8, prefix: *u8) bool {
    var i = 0;
    while prefix[i] != 0 {
        if s[i] != prefix[i] { return false; }
        i += 1;
    }
    return true;
}

// Read one symbol table section (index `si` in the section header table).
fn delf_read_symbols(si: u64) bool {
    let sh = delf_shoff + si * delf_shentsize;
    let off = dimg_u64(sh + 24);
    let size = dimg_u64(sh + 32);
    let link = dimg_u32(sh + 40);
    var entsize = dimg_u64(sh + 56);
    if entsize == 0 { entsize = 24; }
    if entsize < 24 { return dimg_fail("ELF symbol table has entries smaller than 24 bytes"); }
    if !dimg_ok(off, size) { return dimg_fail("ELF symbol table extends past the end of the file"); }
    if link >= delf_shnum { return dimg_fail("ELF symbol table names a string table that does not exist"); }
    let strsh = delf_shoff + link * delf_shentsize;
    let stroff = dimg_u64(strsh + 24);
    let strsize = dimg_u64(strsh + 32);
    if dimg_u32(strsh + 4) != DELF_SHT_STRTAB || !dimg_ok(stroff, strsize) {
        return dimg_fail("ELF symbol string table is missing or extends past the end of the file");
    }
    let count = size / entsize;
    dimg_symtab_count = count as i64;
    for i in 0..count as i64 {
        let e = off + i as u64 * entsize;
        let name = dimg_u32(e);
        let info = dimg_u8(e + 4);
        let shndx = dimg_u16(e + 6);
        let typ = info & 15;
        if typ == 3 || typ == 4 || shndx == 0 { continue; } // section, file, undefined
        if name == 0 || name >= strsize { continue; }
        var s: DisSym;
        s.name = dimg_name(stroff + name, strsize - name);
        if s.name[0] == 0 { continue; }
        s.addr = dimg_u64(e + 8);
        s.size = dimg_u64(e + 16);
        s.kind = DIS_SYM_OTHER;
        if typ == 2 { s.kind = DIS_SYM_FUNC; } else if typ == 1 { s.kind = DIS_SYM_OBJECT; }
        s.sect = -1;
        // section header 0 is the null section and is not in dimg_sects
        if shndx < delf_shnum && shndx < 0xff00 { s.sect = shndx as i64 - 1; }
        s.global = (info >> 4) != 0;
        dimg_add_sym(s);
    }
    return true;
}

fn delf_parse() bool {
    dimg_format = DIS_FMT_ELF;
    dimg_format_name = "elf64-x86-64";
    dimg_fstarts = -1;
    if !dimg_ok(0, 64) { return dimg_fail("truncated ELF header"); }
    if dimg_data[4] != 2 { return dimg_fail("not a 64-bit ELF file (only ELF64 is supported)"); }
    if dimg_data[5] != 1 { return dimg_fail("big-endian ELF files are not supported"); }
    let etype = dimg_u16(16);
    let machine = dimg_u16(18);
    dimg_x86_64 = machine == 62;
    dimg_machine = "x86-64";
    if !dimg_x86_64 {
        dimg_format_name = "elf64";
        dimg_machine = "not x86-64";
        if machine == 183 { dimg_machine = "AArch64"; }
        if machine == 243 { dimg_machine = "RISC-V"; }
    }
    match etype {
        1 => { dimg_type_name = "relocatable object (ET_REL)"; }
        2 => { dimg_type_name = "executable (ET_EXEC)"; }
        3 => { dimg_type_name = "position-independent executable or shared object (ET_DYN)"; }
        4 => { dimg_type_name = "core dump (ET_CORE)"; }
        else => { dimg_type_name = "unknown"; }
    }
    dimg_entry = dimg_u64(24);
    dimg_has_entry = etype == 2 || (etype == 3 && dimg_entry != 0);
    let phoff = dimg_u64(32);
    delf_shoff = dimg_u64(40);
    let phentsize = dimg_u16(54);
    let phnum = dimg_u16(56);
    delf_shentsize = dimg_u16(58);
    delf_shnum = dimg_u16(60);
    let shstrndx = dimg_u16(62);

    // ---- program headers
    if phnum > 0 {
        if phentsize < 56 { return dimg_fail("ELF program headers are smaller than 56 bytes"); }
        if !dimg_ok(phoff, phnum * phentsize) { return dimg_fail("ELF program header table extends past the end of the file"); }
        for i in 0..phnum as i64 {
            let ph = phoff + i as u64 * phentsize;
            let flags = dimg_u32(ph + 4);
            var g: DisSeg;
            g.name = delf_seg_type_name(dimg_u32(ph));
            g.off = dimg_u64(ph + 8);
            g.vaddr = dimg_u64(ph + 16);
            g.fsize = dimg_u64(ph + 32);
            g.vsize = dimg_u64(ph + 40);
            g.prot = 0;
            if flags & 4 != 0 { g.prot |= 1; }
            if flags & 2 != 0 { g.prot |= 2; }
            if flags & 1 != 0 { g.prot |= 4; }
            dimg_add_seg(g);
        }
    }

    // ---- section headers
    if delf_shnum > 0 {
        if delf_shentsize < 64 { return dimg_fail("ELF section headers are smaller than 64 bytes"); }
        if !dimg_ok(delf_shoff, delf_shnum * delf_shentsize) {
            return dimg_fail("ELF section header table extends past the end of the file");
        }
        var stroff: u64 = 0;
        var strsize: u64 = 0;
        if shstrndx < delf_shnum {
            let sh = delf_shoff + shstrndx * delf_shentsize;
            stroff = dimg_u64(sh + 24);
            strsize = dimg_u64(sh + 32);
            if !dimg_ok(stroff, strsize) { return dimg_fail("ELF section name table extends past the end of the file"); }
        }
        for i in 1..delf_shnum as i64 {
            let sh = delf_shoff + i as u64 * delf_shentsize;
            let name = dimg_u32(sh);
            let typ = dimg_u32(sh + 4);
            let flags = dimg_u64(sh + 8);
            var s: DisSect;
            if name < strsize { s.name = dimg_name(stroff + name, strsize - name); } else { s.name = "?"; }
            s.seg = "";
            s.kind = delf_sect_type_name(typ);
            s.addr = dimg_u64(sh + 16);
            s.off = dimg_u64(sh + 24);
            s.size = dimg_u64(sh + 32);
            s.filled = typ != DELF_SHT_NOBITS && typ != 0;
            s.alloc = flags & 2 != 0;
            s.write = flags & 1 != 0;
            s.exec = flags & 4 != 0;
            s.cstr = false;
            s.debug = delf_name_starts(s.name, ".debug");
            dimg_add_sect(s);
        }
        // ---- symbols: .symtab if there is one, else .dynsym
        var symsect: u64 = 0;
        for i in 1..delf_shnum as i64 {
            let typ = dimg_u32(delf_shoff + i as u64 * delf_shentsize + 4);
            if typ == DELF_SHT_SYMTAB { symsect = i as u64; }
            if typ == DELF_SHT_DYNSYM && symsect == 0 { symsect = i as u64; }
        }
        if symsect != 0 {
            if !delf_read_symbols(symsect) { return false; }
        }
    } else {
        // No section table (a stripped Magnesium executable, for one): the best
        // that can be said is that the executable segment holds code from the
        // entry point on. Constants that follow the code will decode as junk.
        for i in 0..dimg_nsegs {
            let g = &dimg_segs[i];
            if g.prot & 4 == 0 || !str_eq(g.name, "LOAD") { continue; }
            if dimg_entry < g.vaddr || dimg_entry - g.vaddr >= g.fsize { continue; }
            if !dimg_ok(g.off, g.fsize) { return dimg_fail("ELF executable segment extends past the end of the file"); }
            var s: DisSect;
            s.name = "LOAD";
            s.seg = "";
            s.kind = "SEGMENT";
            s.addr = dimg_entry;
            s.off = g.off + (dimg_entry - g.vaddr);
            s.size = g.fsize - (dimg_entry - g.vaddr);
            s.filled = true;
            s.alloc = true;
            s.exec = true;
            dimg_add_sect(s);
            dimg_note = "no section table: disassembling the executable segment from the entry point (data after the code decodes as junk)";
        }
    }
    dimg_finish_syms();
    return true;
}
