// mgdis - an x86-64 disassembler and binary inspector, written in Magnesium.
//
//   mgdis FILE            disassemble the code sections, with function labels
//   mgdis -h FILE         headers: format, entry point, segments, sections
//   mgdis -s FILE         symbol table
//   mgdis -x FILE         hex dump of the sections
//   mgdis -l FILE         disassemble with source lines (needs a -g build)
//
// Reads ELF64 and Mach-O 64-bit files. See docs/mgdis.md.
import "std/fs";
import "out";
import "image";
import "elf";
import "macho";
import "x86";
import "fmt";
import "lines";

var opt_headers: bool;
var opt_symbols: bool;
var opt_hex: bool;
var opt_disasm: bool;
var opt_lines: bool;
var opt_no_bytes: bool;
var opt_section: *u8;   // -j NAME
var opt_function: *u8;  // -f NAME
var mgdis_path: *u8;
var mgdis_failed: bool;
var mgdis_stripped: bool; // the file has no symbols of its own

// Totals, reported by --stats.
var opt_stats: bool;
var stat_insns: i64;
var stat_bad: i64;
var stat_bytes: i64;
var stat_data: i64;

fn mgdis_usage() {
    eprint("usage: mgdis [options] FILE\n");
    eprint("  (no option)   disassemble the code sections\n");
    eprint("  -d            disassemble (the default; combine with -h, -s, -x)\n");
    eprint("  -h            file header, segments and sections\n");
    eprint("  -s            symbol table\n");
    eprint("  -x            hex dump of section contents\n");
    eprint("  -a            everything: -h -s -d\n");
    eprint("  -l            show source file:line above the code it came from (-g builds)\n");
    eprint("  -j SECTION    only this section (for -d and -x)\n");
    eprint("  -f FUNCTION   only this function (for -d)\n");
    eprint("  --no-bytes    leave out the instruction bytes\n");
    eprint("  --stats       print instruction totals on stderr\n");
    eprint("  --help        this text\n");
}

fn mgdis_error(a: *u8, b: *u8) {
    eprint("mgdis: ");
    eprint(a);
    eprint(b);
    eprint("\n");
    mgdis_failed = true;
}

fn mgdis_prot(prot: i64) {
    if prot & 1 != 0 { dout_c('r'); } else { dout_c('-'); }
    if prot & 2 != 0 { dout_c('w'); } else { dout_c('-'); }
    if prot & 4 != 0 { dout_c('x'); } else { dout_c('-'); }
}

// ---------------------------------------------------------------- -h

fn mgdis_headers() {
    dout_s("format:      ");
    dout_s(dimg_format_name);
    dout_nl();
    dout_s("machine:     ");
    dout_s(dimg_machine);
    dout_nl();
    dout_s("type:        ");
    dout_s(dimg_type_name);
    dout_nl();
    dout_s("file size:   ");
    dout_udec(dimg_len);
    dout_s(" bytes\n");
    dout_s("entry point: ");
    if dimg_has_entry {
        dout_0x(dimg_entry);
        dfmt_symref(dimg_entry);
    } else {
        dout_s("none");
    }
    dout_nl();
    dout_s("symbols:     ");
    dout_dec(dimg_nsyms);
    if mgdis_stripped { dout_s(" (no symbol table: names are guessed from call targets)"); }
    dout_nl();
    if dimg_fstarts >= 0 {
        dout_s("functions:   ");
        dout_dec(dimg_fstarts);
        dout_s(" (LC_FUNCTION_STARTS)\n");
    }
    // what the debug sections offer: line tables (for -l), function descriptions, unwind tables
    var has_lines = false;
    var has_info = false;
    var has_unwind = false;
    for i in 0..dimg_nsects {
        let n = dimg_sects[i].name;
        if str_eq(n, ".debug_line") || str_eq(n, "__debug_line") { has_lines = true; }
        if str_eq(n, ".debug_info") || str_eq(n, "__debug_info") { has_info = true; }
        if str_eq(n, ".debug_frame") || str_eq(n, "__debug_frame") || str_eq(n, ".eh_frame") || str_eq(n, "__eh_frame") {
            has_unwind = true;
        }
    }
    dout_s("debug info:  ");
    if !has_lines && !has_info && !has_unwind { dout_s("none"); }
    if has_info { dout_s("DWARF"); }
    if has_lines {
        if has_info { dout_s(", "); }
        dout_s("source lines");
    }
    if has_unwind {
        if has_info || has_lines { dout_s(", "); }
        dout_s("unwind tables");
    }
    dout_nl();
    if dimg_note != null {
        dout_s("note:        ");
        dout_s(dimg_note);
        dout_nl();
    }

    if dimg_ncmds > 0 {
        dout_s("\nLoad commands:\n");
        dout_s("   # command                  offset    size\n");
        for i in 0..dimg_ncmds {
            let c = &dimg_cmds[i];
            dout_pad(4 - (i >= 10) as i64 - (i >= 100) as i64, 0);
            dout_dec(i);
            dout_c(' ');
            dout_cell(dmacho_cmd_name(c.cmd), 25);
            dout_cell_0x(c.off, 10);
            dout_udec(c.size);
            dout_nl();
        }
    }

    dout_s("\nSegments:\n");
    dout_s("   # name          address             size         file offset  file size   prot\n");
    for i in 0..dimg_nsegs {
        let g = &dimg_segs[i];
        dout_rdec(i, 4);
        dout_c(' ');
        dout_cell(g.name, 14);
        dout_s("0x");
        dout_hexw(g.vaddr, 16);
        dout_s("  ");
        dout_cell_0x(g.vsize, 13);
        dout_cell_0x(g.off, 13);
        dout_cell_0x(g.fsize, 12);
        mgdis_prot(g.prot);
        dout_nl();
    }

    dout_s("\nSections:\n");
    dout_s("   # name              address             size        file offset  type        flags\n");
    for i in 0..dimg_nsects {
        let s = &dimg_sects[i];
        dout_rdec(i, 4);
        dout_c(' ');
        dout_cell(s.name, 18);
        dout_s("0x");
        dout_hexw(s.addr, 16);
        dout_s("  ");
        dout_cell_0x(s.size, 12);
        if s.filled { dout_cell_0x(s.off, 13); } else { dout_cell("-", 13); }
        dout_cell(s.kind, 12);
        if s.alloc { dout_c('a'); } else { dout_c('-'); }
        if s.write { dout_c('w'); } else { dout_c('-'); }
        if s.exec { dout_c('x'); } else { dout_c('-'); }
        if s.seg[0] != 0 {
            dout_s("  ");
            dout_s(s.seg);
        }
        if s.filled && !dimg_ok(s.off, s.size) { dout_s("  (extends past the end of the file)"); }
        dout_nl();
    }
}

// ---------------------------------------------------------------- -s

fn mgdis_symbols() {
    if mgdis_stripped {
        dout_s("Symbol table: 0 symbols (stripped)\n");
        if dimg_nsyms == 0 { return; }
        dout_s("Guessed from call targets: ");
        dout_dec(dimg_nsyms);
        dout_s(" functions\n");
    } else {
        dout_s("Symbol table: ");
        dout_dec(dimg_nsyms);
        dout_s(" symbols\n");
    }
    dout_s("address           size      type    section       name\n");
    for i in 0..dimg_nsyms {
        let s = &dimg_syms[i];
        dout_hexw(s.addr, 16);
        dout_s("  ");
        // Mach-O records no sizes: show the distance to the next symbol instead
        dout_cell_0x(s.extent, 10);
        match s.kind {
            DIS_SYM_FUNC => { dout_cell("func", 8); }
            DIS_SYM_OBJECT => { dout_cell("object", 8); }
            else => { dout_cell("other", 8); }
        }
        if s.sect >= 0 && s.sect < dimg_nsects { dout_cell(dimg_sects[s.sect].name, 14); } else { dout_cell("-", 14); }
        dout_s(s.name);
        if s.soft { dout_s("  (guessed)"); } else if s.synth { dout_s("  (named by mgdis)"); }
        dout_nl();
    }
}

// ---------------------------------------------------------------- -x

fn mgdis_hexdump(si: i64) {
    let s = &dimg_sects[si];
    let bytes = dimg_sect_bytes(si);
    if bytes == null {
        if s.filled { mgdis_error("section extends past the end of the file: ", s.name); }
        return;
    }
    dout_s("Contents of section ");
    dout_s(s.name);
    dout_s(" (");
    dout_udec(s.size);
    dout_s(" bytes at ");
    dout_0x(s.addr);
    dout_s("):\n");
    let size = s.size as i64;
    var off = 0;
    while off < size {
        dout_c(' ');
        dout_hexw(s.addr + off as u64, 8);
        dout_s("  ");
        for k in 0..16 {
            if off + k < size { dout_hexw(bytes[off + k] as u64, 2); } else { dout_s("  "); }
            dout_c(' ');
            if k == 7 { dout_c(' '); }
        }
        dout_s(" |");
        for k in 0..16 {
            if off + k >= size { break; }
            let c = bytes[off + k];
            if c >= ' ' && c < 127 { dout_c(c); } else { dout_c('.'); }
        }
        dout_s("|\n");
        off += 16;
    }
    dout_nl();
}

// ---------------------------------------------------------------- -d

fn mgdis_label(addr: u64, name: *u8) {
    dout_nl();
    dout_hexw(addr, 16);
    dout_s(" <");
    dout_s(name);
    dout_s(">:\n");
}

// The address and byte columns of one line.
fn mgdis_line_start(addr: u64, bytes: *u8, n: i64) {
    var width = 1;
    while width < 16 && (addr >> (width * 4) as u64) != 0 { width += 1; }
    dout_pad(8 - width, 0);
    dout_hexw(addr, 1);
    dout_s(":  ");
    if !opt_no_bytes {
        let col = dout_col;
        for k in 0..n {
            dout_hexw(bytes[k] as u64, 2);
            dout_c(' ');
        }
        dout_pad(col + 31, 1);
    }
}

// One entry of a data-in-code region: `.byte`, `.word` or `.long` with its value.
fn mgdis_data_line(addr: u64, bytes: *u8, n: i64) {
    mgdis_line_start(addr, bytes, n);
    var v: u64 = 0;
    for k in 0..n { v |= bytes[k] as u64 << (k * 8) as u64; }
    if n == 4 { dout_s(".long   "); } else if n == 2 { dout_s(".word   "); } else { dout_s(".byte   "); }
    dout_0x(v);
    dout_nl();
    stat_data += n;
}

// Disassemble `count` bytes of section `si` starting `first` bytes into it.
fn mgdis_disasm_range(si: i64, first: u64, count: u64) {
    let s = &dimg_sects[si];
    let bytes = dimg_sect_bytes(si);
    if bytes == null {
        mgdis_error("section has no contents in the file or extends past its end: ", s.name);
        return;
    }
    let end = first + count; // offset in the section where to stop
    var pos = first;
    var symi = dimg_sym_lower(s.addr + first);
    var labelled = false;
    var insn: DisInsn;
    var dic = dimg_dic_from(s.addr + first);
    dlines_seek(s.addr + first);
    while pos < end {
        let addr = s.addr + pos;
        // labels: every symbol that sits exactly here
        while symi < dimg_nsyms && dimg_syms[symi].addr <= addr {
            let y = &dimg_syms[symi];
            if y.addr == addr && (y.sect == si || y.sect < 0) {
                mgdis_label(addr, y.name);
                labelled = true;
            }
            symi += 1;
        }
        if !labelled {
            mgdis_label(addr, s.name); // code before the first symbol, or no symbols at all
            labelled = true;
        }
        // data in the middle of code (jump tables): print it as data
        while dic < dimg_ndic && dimg_dic[dic].addr + dimg_dic[dic].len <= addr { dic += 1; }
        if dic < dimg_ndic && dimg_dic[dic].addr <= addr {
            let d = &dimg_dic[dic];
            var n = d.unit as u64;
            if n > d.addr + d.len - addr { n = 1; }
            if n > end - pos { n = 1; }
            mgdis_data_line(addr, bytes + pos as i64, n as i64);
            pos += n;
            continue;
        }
        // decoding never runs across the next symbol or into data: that is where it resynchronizes
        var limit = end - pos;
        if dic < dimg_ndic && dimg_dic[dic].addr - addr < limit { limit = dimg_dic[dic].addr - addr; }
        var j = symi;
        while j < dimg_nsyms && (dimg_syms[j].soft || (dimg_syms[j].sect != si && dimg_syms[j].sect >= 0)) { j += 1; }
        if j < dimg_nsyms && dimg_syms[j].addr - addr < limit { limit = dimg_syms[j].addr - addr; }

        dx_decode(bytes + pos as i64, limit as i64, addr, &insn);
        if opt_lines { dlines_show(addr); }
        mgdis_line_start(addr, bytes + pos as i64, insn.len);
        dfmt_insn(&insn);
        dout_nl();

        stat_insns += 1;
        stat_bytes += insn.len;
        if insn.bad { stat_bad += 1; }
        pos += insn.len as u64;
    }
}

fn mgdis_disasm_section(si: i64) {
    let s = &dimg_sects[si];
    if s.size == 0 { return; }
    dout_s("\nDisassembly of section ");
    if s.seg[0] != 0 {
        dout_s(s.seg);
        dout_c(',');
    }
    dout_s(s.name);
    dout_s(":\n");
    mgdis_disasm_range(si, 0, s.size);
}

fn mgdis_disasm_function(name: *u8) {
    let yi = dimg_sym_named(name);
    if yi < 0 {
        mgdis_error("no such symbol: ", name);
        return;
    }
    let y = &dimg_syms[yi];
    let si = dimg_sect_at(y.addr);
    if si < 0 {
        mgdis_error("symbol is not inside any section: ", name);
        return;
    }
    let s = &dimg_sects[si];
    var count = y.extent;
    if count == 0 || count > s.addr + s.size - y.addr { count = s.addr + s.size - y.addr; }
    mgdis_disasm_range(si, y.addr - s.addr, count);
}

// A file without any symbols still has functions: every target of a direct
// call is the start of one. Sweep the code once and give those addresses
// made-up names (sub_<address>), and name the entry point. These are guesses
// (bytes that are not code can look like calls), so they label the listing
// but never make the decoder restart.
fn mgdis_guess_functions() {
    var insn: DisInsn;
    for si in 0..dimg_nsects {
        let s = &dimg_sects[si];
        if !s.exec { continue; }
        let bytes = dimg_sect_bytes(si);
        if bytes == null { continue; }
        var pos: u64 = 0;
        while pos < s.size {
            dx_decode(bytes + pos as i64, (s.size - pos) as i64, s.addr + pos, &insn);
            pos += insn.len as u64;
            if insn.flow != DX_FLOW_CALL || !insn.has_target { continue; }
            let ti = dimg_sect_at(insn.target);
            if ti < 0 || !dimg_sects[ti].exec { continue; }
            var y: DisSym;
            y.name = "";
            y.addr = insn.target;
            y.sect = ti;
            y.kind = DIS_SYM_FUNC;
            y.synth = true;
            y.soft = true;
            dimg_add_sym(y);
        }
    }
    if dimg_has_entry {
        let ei = dimg_sect_at(dimg_entry);
        if ei >= 0 {
            var y: DisSym;
            y.name = "entry";
            y.addr = dimg_entry;
            y.sect = ei;
            y.kind = DIS_SYM_FUNC;
            y.synth = true;
            y.soft = true;
            dimg_add_sym(y);
        }
    }
    // one symbol per address: sort, drop the duplicates, then name the survivors
    dimg_sort_syms();
    var n = 0;
    for i in 0..dimg_nsyms {
        if n > 0 && dimg_syms[n - 1].addr == dimg_syms[i].addr { continue; }
        dimg_syms[n] = dimg_syms[i];
        n += 1;
    }
    dimg_nsyms = n;
    for i in 0..dimg_nsyms {
        if dimg_syms[i].name[0] == 0 { dimg_syms[i].name = dimg_hex_name("sub_", dimg_syms[i].addr); }
    }
    dimg_finish_syms();
}

// ---------------------------------------------------------------- main

fn mgdis_load(path: *u8) bool {
    var len = 0;
    let data = read_file(path, &len);
    if data == null {
        mgdis_error("cannot read ", path);
        return false;
    }
    dimg_data = data;
    dimg_len = len as u64;
    var ok = false;
    if len >= 4 && data[0] == 0x7f && data[1] == 'E' && data[2] == 'L' && data[3] == 'F' {
        ok = delf_parse();
    } else if len >= 4 && (dimg_u32(0) == 0xfeedfacf || dimg_u32(0) == 0xfeedface ||
                           dimg_u32(0) == 0xbebafeca || dimg_u32(0) == 0xbfbafeca) {
        ok = dmacho_parse();
    } else {
        dimg_err = "not an ELF or Mach-O file";
    }
    if !ok {
        eprint("mgdis: ");
        eprint(path);
        eprint(": ");
        eprint(dimg_err);
        eprint("\n");
        mgdis_failed = true;
    }
    return ok;
}

fn main(argc: i64, argv: **u8) i64 {
    var k = 1;
    while k < argc {
        let a = argv[k];
        k += 1;
        if a[0] != '-' || a[1] == 0 {
            if mgdis_path != null {
                mgdis_usage();
                return 2;
            }
            mgdis_path = a;
        } else if str_eq(a, "-h") {
            opt_headers = true;
        } else if str_eq(a, "-s") {
            opt_symbols = true;
        } else if str_eq(a, "-x") {
            opt_hex = true;
        } else if str_eq(a, "-d") {
            opt_disasm = true;
        } else if str_eq(a, "-l") {
            opt_lines = true;
            opt_disasm = true;
        } else if str_eq(a, "-a") {
            opt_headers = true;
            opt_symbols = true;
            opt_disasm = true;
        } else if str_eq(a, "--no-bytes") {
            opt_no_bytes = true;
        } else if str_eq(a, "--stats") {
            opt_stats = true;
        } else if str_eq(a, "-j") && k < argc {
            opt_section = argv[k];
            k += 1;
        } else if str_eq(a, "-f") && k < argc {
            opt_function = argv[k];
            opt_disasm = true;
            k += 1;
        } else if str_eq(a, "--help") {
            mgdis_usage();
            return 0;
        } else {
            mgdis_usage();
            return 2;
        }
    }
    if mgdis_path == null {
        mgdis_usage();
        return 2;
    }
    if !opt_headers && !opt_symbols && !opt_hex { opt_disasm = true; }
    if !mgdis_load(mgdis_path) { return 1; }
    mgdis_stripped = dimg_nsyms == 0;
    if mgdis_stripped && dimg_x86_64 { mgdis_guess_functions(); }

    var only = -1;
    if opt_section != null {
        only = dimg_sect_named(opt_section);
        if only < 0 {
            mgdis_error("no such section: ", opt_section);
            return 1;
        }
    }

    dout_s(mgdis_path);
    dout_s(":     file format ");
    dout_s(dimg_format_name);
    dout_nl();
    if opt_headers {
        dout_nl();
        mgdis_headers();
    }
    if opt_symbols {
        dout_nl();
        mgdis_symbols();
    }
    if opt_hex {
        dout_nl();
        for i in 0..dimg_nsects {
            let s = &dimg_sects[i];
            if only >= 0 && i != only { continue; }
            if only < 0 && (!s.filled || s.size == 0) { continue; }
            mgdis_hexdump(i);
        }
    }
    if opt_disasm {
        if !dimg_x86_64 {
            mgdis_error("cannot disassemble: the file is not x86-64 code: ", mgdis_path);
        } else {
            if opt_lines { dlines_load(); }
            if opt_function != null {
                mgdis_disasm_function(opt_function);
            } else {
                var any = false;
                for i in 0..dimg_nsects {
                    if only >= 0 && i != only { continue; }
                    if only < 0 && !dimg_sects[i].exec { continue; }
                    mgdis_disasm_section(i);
                    any = true;
                }
                if !any { mgdis_error("no code sections found in ", mgdis_path); }
            }
        }
    }
    if opt_stats {
        flush();
        eprint("mgdis: ");
        mgdis_eprint_int(stat_insns);
        eprint(" instructions, ");
        mgdis_eprint_int(stat_bytes);
        eprint(" bytes, ");
        mgdis_eprint_int(stat_bad);
        eprint(" undecodable, ");
        mgdis_eprint_int(stat_data);
        eprint(" bytes of data in code\n");
    }
    if mgdis_failed { return 1; }
    return 0;
}

fn mgdis_eprint_int(v: i64) {
    var buf: [24]u8 = undefined;
    var n = 23;
    buf[n] = 0;
    var x = v;
    loop {
        n -= 1;
        buf[n] = (x % 10) as u8 + '0';
        x /= 10;
        if x == 0 { break; }
    }
    eprint(&buf[n]);
}
