// mgdis - printing decoded instructions in Intel syntax.
//
//   mov     rdi, qword ptr [rsp+0x8]
//   call    0x40097d <main>
//   lea     rdi, [rip+0x1632]          # 0x4017aa "panic: "
//   mulsd   xmm0, qword ptr [rip+0x269] # 0x400870 (3.141593)
//
// Registers are lower case, memory operands carry their size (`byte ptr`,
// `qword ptr`, ...), numbers are hexadecimal except shift counts, and every
// address that falls inside a known symbol is followed by <symbol+offset>.

import "out";
import "image";
import "x86";

var dfmt_r64: [16]*u8 = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
                          "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"];
var dfmt_r32: [16]*u8 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi",
                          "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d"];
var dfmt_r16: [16]*u8 = ["ax", "cx", "dx", "bx", "sp", "bp", "si", "di",
                          "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w"];
var dfmt_r8: [16]*u8 = ["al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil",
                         "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b"];
var dfmt_r8h: [4]*u8 = ["ah", "ch", "dh", "bh"];
var dfmt_segs: [6]*u8 = ["es", "cs", "ss", "ds", "fs", "gs"];

const DFMT_MNEM_WIDTH = 8;
const DFMT_COMMENT_COL = 40; // columns after the start of the instruction text
const DFMT_STR_MAX = 40;

fn dfmt_gpr(reg: i64, size: i64) {
    let r = reg & 15;
    match size {
        1 => { dout_s(dfmt_r8[r]); }
        2 => { dout_s(dfmt_r16[r]); }
        4 => { dout_s(dfmt_r32[r]); }
        else => { dout_s(dfmt_r64[r]); }
    }
}

fn dfmt_reg(o: *DisOp) {
    match o.rclass {
        DX_GPR => { dfmt_gpr(o.reg, o.size); }
        DX_GPR8H => { dout_s(dfmt_r8h[o.reg & 3]); }
        DX_XMM => { dout_s("xmm"); dout_dec(o.reg); }
        DX_MM => { dout_s("mm"); dout_dec(o.reg); }
        DX_SEG => { dout_s(dfmt_segs[o.reg % 6]); }
        DX_CR => { dout_s("cr"); dout_dec(o.reg); }
        DX_DR => { dout_s("dr"); dout_dec(o.reg); }
        else => {
            if o.size == 1 {
                dout_s("st");
            } else {
                dout_s("st(");
                dout_dec(o.reg);
                dout_c(')');
            }
        }
    }
}

fn dfmt_size_keyword(size: i64) {
    match size {
        1 => { dout_s("byte ptr "); }
        2 => { dout_s("word ptr "); }
        4 => { dout_s("dword ptr "); }
        8 => { dout_s("qword ptr "); }
        10 => { dout_s("tbyte ptr "); }
        16 => { dout_s("xmmword ptr "); }
        else => { }
    }
}

fn dfmt_mem(o: *DisOp) {
    dfmt_size_keyword(o.size);
    if o.seg >= 0 {
        dout_s(dfmt_segs[o.seg]);
        dout_c(':');
    }
    dout_c('[');
    var regsize = 8;
    if o.a32 { regsize = 4; }
    var any = false;
    if o.base == DX_RIP {
        if o.a32 { dout_s("eip"); } else { dout_s("rip"); }
        any = true;
    } else if o.base >= 0 {
        dfmt_gpr(o.base, regsize);
        any = true;
    }
    if o.index >= 0 {
        if any { dout_c('+'); }
        dfmt_gpr(o.index, regsize);
        if o.scale > 1 {
            dout_c('*');
            dout_dec(o.scale);
        }
        any = true;
    }
    if !any {
        dout_0x(o.disp as u64); // absolute address
    } else if o.disp > 0 {
        dout_c('+');
        dout_0x(o.disp as u64);
    } else if o.disp < 0 {
        dout_c('-');
        dout_0x(0 - o.disp as u64);
    }
    dout_c(']');
}

fn dfmt_imm(o: *DisOp) {
    match o.style {
        DX_IMM_DEC => { dout_dec(o.imm); }
        DX_IMM_UNSIGNED => {
            var v = o.imm as u64;
            match o.size {
                1 => { v &= 0xff; }
                2 => { v &= 0xffff; }
                4 => { v &= 0xffffffff; }
                else => { }
            }
            dout_0x(v);
        }
        else => { dout_shex(o.imm); }
    }
}

// " <name>" or " <name+0x12>" when `addr` falls inside a symbol; nothing otherwise.
// Returns whether anything was printed.
fn dfmt_symref(addr: u64) bool {
    let si = dimg_sym_for(addr);
    if si < 0 { return false; }
    let s = &dimg_syms[si];
    dout_s(" <");
    dout_s(s.name);
    if addr != s.addr {
        dout_c('+');
        dout_0x(addr - s.addr);
    }
    dout_c('>');
    return true;
}

// If `addr` points at a printable NUL-terminated string in read-only data,
// print it quoted (after a space; shortened when long) and return true.
fn dfmt_string_at(addr: u64) bool {
    let si = dimg_sect_at(addr);
    if si < 0 { return false; }
    let s = &dimg_sects[si];
    if s.exec || s.write || !s.filled { return false; }
    let bytes = dimg_sect_bytes(si);
    if bytes == null { return false; }
    let start = (addr - s.addr) as i64;
    let size = s.size as i64;
    // measure: printable characters and the common escapes, then a NUL
    var n = 0;
    loop {
        if start + n >= size { return false; }
        let c = bytes[start + n];
        if c == 0 { break; }
        if !(c >= ' ' && c < 127) && c != '\n' && c != '\t' && c != '\r' { return false; }
        n += 1;
        if n > 4096 { return false; }
    }
    if n == 0 { return false; }
    dout_s(" \"");
    var shown = n;
    if shown > DFMT_STR_MAX { shown = DFMT_STR_MAX; }
    for k in 0..shown {
        let c = bytes[start + k];
        match c {
            '\n' => { dout_s("\\n"); }
            '\t' => { dout_s("\\t"); }
            '\r' => { dout_s("\\r"); }
            '"' => { dout_s("\\\""); }
            '\\' => { dout_s("\\\\"); }
            else => { dout_c(c); }
        }
    }
    dout_c('"');
    if shown < n { dout_s("..."); }
    return true;
}

// If `addr` holds a floating-point constant in read-only data, print its value
// in parentheses (after a space). Very small and very large magnitudes are
// left out rather than shown rounded to something misleading.
fn dfmt_float_at(addr: u64, size: i64) {
    let si = dimg_sect_at(addr);
    if si < 0 { return; }
    let s = &dimg_sects[si];
    if s.exec || s.write || !s.filled { return; }
    let bytes = dimg_sect_bytes(si);
    if bytes == null { return; }
    let start = (addr - s.addr) as i64;
    if start + size > s.size as i64 { return; }
    var bits: u64 = 0;
    for k in 0..size { bits |= bytes[start + k] as u64 << (k * 8) as u64; }
    var v = 0.0;
    if size == 8 {
        v = *(&bits as *f64);
    } else {
        var bits32 = bits as u32;
        v = *(&bits32 as *f32) as f64;
    }
    var mag = v;
    if mag < 0.0 { mag = -mag; }
    if v != v || (mag != 0.0 && (mag < 0.0001 || mag >= 1.0e15)) { return; }
    dout_s(" (");
    if mag == 0.0 && bits != 0 { dout_c('-'); } // negative zero: a sign mask
    dfmt_print_float(v);
    dout_c(')');
}

// print_float writes straight to the output buffer; the column count is not
// needed after it (nothing is aligned after a comment), so only the text matters.
fn dfmt_print_float(v: f64) { print_float(v); }

// Print the instruction: [prefix] mnemonic operands [# comment].
fn dfmt_insn(i: *DisInsn) {
    let start = dout_col;
    if i.pfx != null {
        dout_s(i.pfx);
        dout_c(' ');
    }
    dout_s(&i.mnem[0]);
    if i.nops > 0 { dout_pad(start + DFMT_MNEM_WIDTH, 1); }
    for k in 0..i.nops {
        if k > 0 { dout_s(", "); }
        let o = &i.ops[k];
        match o.kind {
            DX_REG => { dfmt_reg(o); }
            DX_MEM => { dfmt_mem(o); }
            DX_IMM => { dfmt_imm(o); }
            DX_REL => {
                dout_0x(o.imm as u64);
                dfmt_symref(o.imm as u64);
            }
            else => { }
        }
    }
    if i.rip_ref {
        dout_pad(start + DFMT_COMMENT_COL, 2);
        dout_s("# ");
        dout_0x(i.rip_addr);
        if !dfmt_symref(i.rip_addr) {
            // an address loaded with lea is often a string literal: show it
            // and the operand of a scalar floating-point instruction is a constant
            if i.rip_size == 0 {
                dfmt_string_at(i.rip_addr);
            } else if (i.rip_size == 8 || i.rip_size == 4) && i.ops[0].kind == DX_REG && i.ops[0].rclass == DX_XMM {
                dfmt_float_at(i.rip_addr, i.rip_size);
            }
        }
    }
}
