// mgdis - source line information from DWARF .debug_line (-l).
//
// Runs the line-number program of every unit in the section (DWARF versions
// 2 to 4, 32-bit format: what `magnesium build -g` and most compilers
// write) and collects rows of (address, file, line). The disassembler then
// prints `; file:line` above the first instruction of each row.

import "out";
import "image";

struct DisLine {
    addr: u64,
    file: *u8,
    line: i64,   // 0 marks the end of a sequence: no line information from here on
    order: i64,  // position in the table as read, to keep the sort stable
}

var dlines_rows: *DisLine;
var dlines_n: i64;
var dlines_cap: i64;
var dlines_cur: i64;       // row the disassembler is at
var dlines_last_file: *u8; // what was printed last
var dlines_last_line: i64;

// reading cursor: file offsets, limited to the section
var dlines_pos: u64;
var dlines_end: u64;
var dlines_fail: bool;

fn dlines_u8() u64 {
    if dlines_pos >= dlines_end {
        dlines_fail = true;
        return 0;
    }
    let b = dimg_u8(dlines_pos);
    dlines_pos += 1;
    return b;
}

fn dlines_u16() u64 {
    let lo = dlines_u8();
    return lo | (dlines_u8() << 8);
}

fn dlines_u32() u64 {
    let lo = dlines_u16();
    return lo | (dlines_u16() << 16);
}

fn dlines_u64() u64 {
    let lo = dlines_u32();
    return lo | (dlines_u32() << 32);
}

fn dlines_uleb() u64 {
    var v: u64 = 0;
    var shift: u64 = 0;
    loop {
        let b = dlines_u8();
        if shift < 64 { v |= (b & 0x7f) << shift; }
        shift += 7;
        if b & 0x80 == 0 || dlines_fail { break; }
    }
    return v;
}

fn dlines_sleb() i64 {
    var v: u64 = 0;
    var shift: u64 = 0;
    var b: u64 = 0;
    loop {
        b = dlines_u8();
        if shift < 64 { v |= (b & 0x7f) << shift; }
        shift += 7;
        if b & 0x80 == 0 || dlines_fail { break; }
    }
    if shift < 64 && b & 0x40 != 0 { v |= 0xffffffffffffffff << shift; }
    return v as i64;
}

// A NUL-terminated string at the cursor; the cursor moves past it.
fn dlines_str() *u8 {
    let start = dlines_pos;
    while dlines_pos < dlines_end && dimg_u8(dlines_pos) != 0 { dlines_pos += 1; }
    let s = dimg_name(start, dlines_pos - start);
    if dlines_pos >= dlines_end { dlines_fail = true; } else { dlines_pos += 1; }
    return s;
}

fn dlines_add(addr: u64, file: *u8, line: i64) {
    if dlines_n == dlines_cap {
        dlines_cap = dlines_cap * 2 + 256;
        dlines_rows = realloc(dlines_rows, dlines_cap * sizeof(DisLine));
    }
    dlines_rows[dlines_n] = DisLine { addr: addr, file: file, line: line, order: dlines_n };
    dlines_n += 1;
}

// One unit starting at the cursor. Returns false when the table is damaged.
fn dlines_unit() bool {
    let unit_len = dlines_u32();
    if unit_len == 0xffffffff || unit_len > dlines_end - dlines_pos { return false; }
    let unit_end = dlines_pos + unit_len;
    let section_end = dlines_end;
    dlines_end = unit_end; // nothing in this unit may read past it
    let version = dlines_u16();
    if version < 2 || version > 4 {
        dlines_pos = unit_end;
        dlines_end = section_end;
        return true; // a version this reader does not know: skip the unit
    }
    let header_len = dlines_u32();
    if header_len > dlines_end - dlines_pos { return false; }
    let program = dlines_pos + header_len;
    var min_inst = dlines_u8();
    if version >= 4 { dlines_u8(); }
    dlines_u8(); // default is_stmt
    let line_base = dlines_u8() as i8 as i64;
    let line_range = dlines_u8();
    let opcode_base = dlines_u8();
    if line_range == 0 || opcode_base == 0 { return false; }
    var oplens: [256]u8;
    for k in 1..opcode_base as i64 { oplens[k] = dlines_u8() as u8; }
    // include directories: not needed, the file names are shown as written
    while !dlines_fail && dlines_pos < program && dimg_u8(dlines_pos) != 0 { dlines_str(); }
    dlines_pos += 1;
    var files: [256]*u8;
    var nfiles = 0;
    while !dlines_fail && dlines_pos < program && dimg_u8(dlines_pos) != 0 {
        let name = dlines_str();
        dlines_uleb();
        dlines_uleb();
        dlines_uleb();
        if nfiles < 255 {
            nfiles += 1;
            files[nfiles] = name; // file numbers start at 1
        }
    }
    if dlines_fail { return false; }
    dlines_pos = program;

    var addr: u64 = 0;
    var file: u64 = 1;
    var line = 1;
    while dlines_pos < unit_end && !dlines_fail {
        let op = dlines_u8();
        var emit = false;
        var end_seq = false;
        if op >= opcode_base {
            let adj = op - opcode_base;
            addr += (adj / line_range) * min_inst;
            line += line_base + (adj % line_range) as i64;
            emit = true;
        } else if op == 0 {
            let len = dlines_uleb();
            if len == 0 || len > unit_end - dlines_pos { return false; }
            let next = dlines_pos + len;
            let sub = dlines_u8();
            if sub == 1 {
                emit = true;
                end_seq = true;
            } else if sub == 2 && len == 9 {
                addr = dlines_u64();
            }
            dlines_pos = next;
        } else {
            match op {
                1 => { emit = true; }
                2 => { addr += dlines_uleb() * min_inst; }
                3 => { line += dlines_sleb(); }
                4 => { file = dlines_uleb(); }
                8 => { addr += ((255 - opcode_base) / line_range) * min_inst; }
                9 => { addr += dlines_u16(); }
                else => {
                    for k in 0..oplens[op as i64] as i64 { dlines_uleb(); }
                }
            }
        }
        if emit {
            var name = "?";
            if file >= 1 && file <= nfiles as u64 { name = files[file as i64]; }
            if end_seq {
                dlines_add(addr, name, 0);
                addr = 0;
                file = 1;
                line = 1;
            } else {
                dlines_add(addr, name, line);
            }
        }
    }
    dlines_pos = unit_end;
    dlines_end = section_end;
    return !dlines_fail;
}

fn dlines_less(a: *DisLine, b: *DisLine) bool {
    if a.addr != b.addr { return a.addr < b.addr; }
    return a.order < b.order;
}

// Shell sort: line tables are already sorted or nearly so.
fn dlines_sort() {
    var gap = dlines_n / 2;
    while gap > 0 {
        for i in gap..dlines_n {
            let t = dlines_rows[i];
            var j = i;
            while j >= gap && dlines_less(&t, &dlines_rows[j - gap]) {
                dlines_rows[j] = dlines_rows[j - gap];
                j -= gap;
            }
            dlines_rows[j] = t;
        }
        gap /= 2;
    }
}

// Read the line table of the loaded file, if it has one.
fn dlines_load() {
    var si = dimg_sect_named(".debug_line");
    if si < 0 { si = dimg_sect_named("__debug_line"); }
    if si < 0 {
        eprint("mgdis: no line information in this file (build it with -g)\n");
        return;
    }
    let s = &dimg_sects[si];
    if !dimg_ok(s.off, s.size) {
        eprint("mgdis: the line table extends past the end of the file\n");
        return;
    }
    dlines_pos = s.off;
    dlines_end = s.off + s.size;
    dlines_fail = false;
    while dlines_pos < dlines_end {
        if !dlines_unit() {
            eprint("mgdis: the line table is damaged; using the part that could be read\n");
            break;
        }
    }
    dlines_sort();
}

// Position the cursor for a disassembly starting at `addr`.
fn dlines_seek(addr: u64) {
    var lo = 0;
    var hi = dlines_n;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if dlines_rows[mid].addr < addr { lo = mid + 1; } else { hi = mid; }
    }
    dlines_cur = lo;
    dlines_last_file = null;
    dlines_last_line = 0;
}

// Called before the instruction at `addr` is printed: prints the source
// position if a new one starts here.
fn dlines_show(addr: u64) {
    var row = -1;
    while dlines_cur < dlines_n && dlines_rows[dlines_cur].addr <= addr {
        row = dlines_cur;
        dlines_cur += 1;
    }
    if row < 0 { return; }
    let r = &dlines_rows[row];
    if r.line == 0 { return; }
    if r.line == dlines_last_line && dlines_last_file != null && str_eq(r.file, dlines_last_file) { return; }
    dlines_last_file = r.file;
    dlines_last_line = r.line;
    dout_s("; ");
    dout_s(r.file);
    dout_c(':');
    dout_dec(r.line);
    dout_nl();
}
