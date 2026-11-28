// mgdis - x86-64 instruction decoder.
//
// dx_decode() turns the bytes at one address into a DisInsn: a mnemonic and
// up to four operands (registers, memory references, immediates, branch
// targets). Printing is separate (fmt.mg).
//
// Coverage: the whole one-byte opcode map as it exists in 64-bit mode, the
// two-byte (0F) map for general-purpose instructions, MMX and SSE through
// SSE4.2/AES-NI (0F, 0F 38 and 0F 3A maps with their 66/F3/F2 forms), and
// the x87 escapes. VEX/EVEX-encoded instructions (AVX and later) are not
// decoded, only measured: they come out as `(avx)` / `(avx512)` with the
// right length, so the code after them is still read correctly.
//
// The decoder never reads past the `avail` bytes it is given; an
// instruction cut short by the end of the buffer is reported as bad.

const DX_NONE = 0;
const DX_REG = 1;
const DX_MEM = 2;
const DX_IMM = 3;
const DX_REL = 4; // branch target, already resolved to an absolute address

// register classes
const DX_GPR = 0;
const DX_GPR8H = 1; // ah ch dh bh
const DX_XMM = 2;
const DX_MM = 3;
const DX_SEG = 4;
const DX_CR = 5;
const DX_DR = 6;
const DX_ST = 7;    // x87 stack register; size 1 marks the implicit top, printed `st`

const DX_RIP = 16; // `base` of a RIP-relative memory operand

const DX_IMM_SIGNED = 0;   // -0x10
const DX_IMM_UNSIGNED = 1; // 0xfffffff0, masked to the operand size
const DX_IMM_DEC = 2;      // 3 (shift counts)

const DX_FLOW_NONE = 0;
const DX_FLOW_JMP = 1;
const DX_FLOW_JCC = 2;
const DX_FLOW_CALL = 3;
const DX_FLOW_RET = 4;

struct DisOp {
    kind: i64,
    size: i64,   // bytes; for memory, the size of what is pointed at (0: no size keyword)
    rclass: i64,
    reg: i64,
    base: i64,   // -1 none, DX_RIP for rip
    index: i64,  // -1 none
    scale: i64,
    disp: i64,
    seg: i64,    // segment override (index into es cs ss ds fs gs), or -1
    a32: bool,   // 32-bit address registers (67 prefix)
    imm: i64,    // immediate value, or the absolute target of a DX_REL operand
    style: i64,  // DX_IMM_*
}

struct DisInsn {
    addr: u64,
    len: i64,
    bad: bool,
    mnem: [24]u8,
    mlen: i64,
    pfx: *u8,          // "rep", "lock", ... or null
    nops: i64,
    ops: [4]DisOp,
    flow: i64,         // DX_FLOW_*
    has_target: bool,  // direct branch or call
    target: u64,
    rip_ref: bool,     // has a RIP-relative memory operand
    rip_addr: u64,     // the address it refers to
    rip_size: i64,     // size of that operand
}

var dx_alu_names: [8]*u8 = ["add", "or", "adc", "sbb", "and", "sub", "xor", "cmp"];
var dx_shift_names: [8]*u8 = ["rol", "ror", "rcl", "rcr", "shl", "shr", "sal", "sar"];
var dx_cc_names: [16]*u8 = ["o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g"];
var dx_grp3_names: [8]*u8 = ["test", "test", "not", "neg", "mul", "imul", "div", "idiv"];
var dx_sse_names: [16]*u8 = ["", "sqrt", "rsqrt", "rcp", "and", "andn", "or", "xor",
                              "add", "mul", "", "", "sub", "min", "div", "max"];
var dx_cmp_names: [8]*u8 = ["eq", "lt", "le", "unord", "neq", "nlt", "nle", "ord"];
var dx_x87_arith: [8]*u8 = ["fadd", "fmul", "fcom", "fcomp", "fsub", "fsubr", "fdiv", "fdivr"];
var dx_x87_iarith: [8]*u8 = ["fiadd", "fimul", "ficom", "ficomp", "fisub", "fisubr", "fidiv", "fidivr"];
var dx_x87_d9: [32]*u8 = ["fchs", "fabs", "", "", "ftst", "fxam", "", "",
                           "fld1", "fldl2t", "fldl2e", "fldpi", "fldlg2", "fldln2", "fldz", "",
                           "f2xm1", "fyl2x", "fptan", "fpatan", "fxtract", "fprem1", "fdecstp", "fincstp",
                           "fprem", "fyl2xp1", "fsqrt", "fsincos", "frndint", "fscale", "fsin", "fcos"];

// ---------------------------------------------------------------- decoder state (one instruction)

var dx_code: *u8;
var dx_avail: i64;
var dx_pos: i64;
var dx_fail: bool;
var dx_addr: u64;

var dx_rex: i64;    // the REX byte, 0 if none
var dx_rexw: bool;
var dx_r: i64;      // REX.R, REX.X, REX.B as 0 or 8
var dx_x: i64;
var dx_b: i64;
var dx_o16: bool;   // 66 prefix
var dx_a32: bool;   // 67 prefix
var dx_rep: i64;    // 0, 0xf2 or 0xf3 (the last one seen)
var dx_lock: bool;
var dx_seg: i64;    // segment override, -1 if none

var dx_mod: i64;
var dx_reg: i64;    // ModRM.reg with REX.R
var dx_rm: i64;     // ModRM.rm with REX.B (register form only)
var dx_mem: DisOp;  // the memory operand, when dx_mod != 3

fn dx_u8() i64 {
    if dx_pos >= dx_avail {
        dx_fail = true;
        return 0;
    }
    let b = dx_code[dx_pos];
    dx_pos += 1;
    return b as i64;
}

fn dx_i8() i64 { return dx_u8() as i8 as i64; }

fn dx_i16() i64 {
    let lo = dx_u8();
    let hi = dx_u8();
    return (lo | (hi << 8)) as i16 as i64;
}

fn dx_i32() i64 {
    var v = 0;
    for k in 0..4 { v |= dx_u8() << (k * 8); }
    return v as i32 as i64;
}

fn dx_i64() i64 {
    var v = 0;
    for k in 0..8 { v |= dx_u8() << (k * 8); }
    return v;
}

// Operand size of an ordinary instruction: 8 with REX.W, 2 with 66, else 4.
fn dx_vsize() i64 {
    if dx_rexw { return 8; }
    if dx_o16 { return 2; }
    return 4;
}

// Operand size of instructions that default to 64 bits (push, pop, near branches).
fn dx_stack_size() i64 {
    if dx_o16 { return 2; }
    return 8;
}

// An immediate of 2 or 4 bytes (sign-extended), as the operand size asks.
fn dx_immz(size: i64) i64 {
    if size == 2 { return dx_i16(); }
    return dx_i32();
}

// Mandatory-prefix selector for SSE opcodes: 0 none, 1 = 66, 2 = F3, 3 = F2.
fn dx_sse_pfx() i64 {
    if dx_rep == 0xf3 { return 2; }
    if dx_rep == 0xf2 { return 3; }
    if dx_o16 { return 1; }
    return 0;
}

// ---------------------------------------------------------------- building the instruction

fn dx_m(i: *DisInsn, s: *u8) {
    var k = 0;
    while s[k] != 0 && k < 23 {
        i.mnem[k] = s[k];
        k += 1;
    }
    i.mnem[k] = 0;
    i.mlen = k;
}

fn dx_madd(i: *DisInsn, s: *u8) {
    var k = 0;
    while s[k] != 0 && i.mlen < 23 {
        i.mnem[i.mlen] = s[k];
        i.mlen += 1;
        k += 1;
    }
    i.mnem[i.mlen] = 0;
}

fn dx_new_op(i: *DisInsn, kind: i64) *DisOp {
    var n = i.nops;
    if n >= 4 { n = 3; } else { i.nops += 1; }
    let o = &i.ops[n];
    o.kind = kind;
    o.base = -1;
    o.index = -1;
    o.seg = -1;
    return o;
}

fn dx_op_reg(i: *DisInsn, rclass: i64, reg: i64, size: i64) {
    let o = dx_new_op(i, DX_REG);
    o.rclass = rclass;
    o.reg = reg;
    o.size = size;
}

// A general-purpose register. Without REX, 8-bit registers 4-7 are ah ch dh bh.
fn dx_op_gpr(i: *DisInsn, reg: i64, size: i64) {
    if size == 1 && dx_rex == 0 && reg >= 4 && reg < 8 {
        dx_op_reg(i, DX_GPR8H, reg, 1);
    } else {
        dx_op_reg(i, DX_GPR, reg, size);
    }
}

fn dx_op_mem(i: *DisInsn, size: i64) {
    if dx_mod == 3 {
        dx_fail = true;
        return;
    }
    let o = dx_new_op(i, DX_MEM);
    *o = dx_mem;
    o.kind = DX_MEM;
    o.size = size;
}

// The ModRM r/m operand: a general-purpose register, or memory of the same size.
fn dx_op_rm(i: *DisInsn, size: i64) {
    if dx_mod == 3 { dx_op_gpr(i, dx_rm, size); } else { dx_op_mem(i, size); }
}

// The ModRM r/m operand where the register and memory forms differ in size.
fn dx_op_rm2(i: *DisInsn, regsize: i64, memsize: i64) {
    if dx_mod == 3 { dx_op_gpr(i, dx_rm, regsize); } else { dx_op_mem(i, memsize); }
}

// The ModRM r/m operand as a vector register or memory.
fn dx_op_xm(i: *DisInsn, rclass: i64, memsize: i64) {
    if dx_mod == 3 {
        var r = dx_rm;
        if rclass == DX_MM { r &= 7; }
        dx_op_reg(i, rclass, r, 0);
    } else {
        dx_op_mem(i, memsize);
    }
}

fn dx_op_xreg(i: *DisInsn, rclass: i64) {
    var r = dx_reg;
    if rclass == DX_MM { r &= 7; }
    dx_op_reg(i, rclass, r, 0);
}

fn dx_op_imm(i: *DisInsn, v: i64, size: i64, style: i64) {
    let o = dx_new_op(i, DX_IMM);
    o.imm = v;
    o.size = size;
    o.style = style;
}

// An immediate for an ALU-style instruction: bit masks read best unsigned,
// offsets and comparisons signed.
fn dx_op_alu_imm(i: *DisInsn, aluop: i64, v: i64, size: i64) {
    var style = DX_IMM_SIGNED;
    if size == 1 || aluop == 1 || aluop == 4 || aluop == 6 { style = DX_IMM_UNSIGNED; }
    dx_op_imm(i, v, size, style);
}

fn dx_op_rel(i: *DisInsn, rel: i64, flow: i64) {
    let o = dx_new_op(i, DX_REL);
    let target = dx_addr + (dx_pos + rel) as u64;
    o.imm = target as i64;
    i.has_target = true;
    i.target = target;
    i.flow = flow;
}

// Read ModRM (and SIB and displacement). Sets dx_mod, dx_reg, dx_rm, dx_mem.
fn dx_modrm() {
    let m = dx_u8();
    dx_mod = m >> 6;
    dx_reg = ((m >> 3) & 7) | dx_r;
    dx_rm = (m & 7) | dx_b;
    dx_mem.kind = DX_MEM;
    dx_mem.base = -1;
    dx_mem.index = -1;
    dx_mem.scale = 1;
    dx_mem.disp = 0;
    dx_mem.seg = dx_seg;
    dx_mem.a32 = dx_a32;
    if dx_mod == 3 { return; }
    let rm = m & 7;
    if rm == 4 {
        let sib = dx_u8();
        let idx = ((sib >> 3) & 7) | dx_x;
        let base = sib & 7;
        if idx != 4 {
            dx_mem.index = idx;
            dx_mem.scale = 1 << (sib >> 6);
        }
        if base == 5 && dx_mod == 0 {
            dx_mem.disp = dx_i32();
        } else {
            dx_mem.base = base | dx_b;
        }
    } else if rm == 5 && dx_mod == 0 {
        dx_mem.base = DX_RIP;
        dx_mem.disp = dx_i32();
    } else {
        dx_mem.base = rm | dx_b;
    }
    if dx_mod == 1 { dx_mem.disp = dx_i8(); } else if dx_mod == 2 { dx_mem.disp = dx_i32(); }
}

// ---------------------------------------------------------------- common shapes

// op r/m, reg   (or reg, r/m when `to_reg`)
fn dx_rm_reg(i: *DisInsn, name: *u8, size: i64, to_reg: bool) {
    dx_m(i, name);
    dx_modrm();
    if to_reg {
        dx_op_gpr(i, dx_reg, size);
        dx_op_rm(i, size);
    } else {
        dx_op_rm(i, size);
        dx_op_gpr(i, dx_reg, size);
    }
}

// xmm, xmm/mem
fn dx_x_xm(i: *DisInsn, name: *u8, memsize: i64) {
    dx_m(i, name);
    dx_modrm();
    dx_op_xreg(i, DX_XMM);
    dx_op_xm(i, DX_XMM, memsize);
}

// xmm/mem, xmm
fn dx_xm_x(i: *DisInsn, name: *u8, memsize: i64) {
    dx_m(i, name);
    dx_modrm();
    dx_op_xm(i, DX_XMM, memsize);
    dx_op_xreg(i, DX_XMM);
}

// One of four names by mandatory prefix; an empty name means "no such form".
fn dx_pick(pfx: i64, a: *u8, b: *u8, c: *u8, d: *u8) *u8 {
    var s = a;
    if pfx == 1 { s = b; } else if pfx == 2 { s = c; } else if pfx == 3 { s = d; }
    if s[0] == 0 { dx_fail = true; }
    return s;
}

// A packed-integer instruction: mm, mm/m64 without prefix; xmm, xmm/m128 with 66.
fn dx_packed(i: *DisInsn, name: *u8) {
    let pfx = dx_sse_pfx();
    if pfx > 1 {
        dx_fail = true;
        return;
    }
    dx_m(i, name);
    dx_modrm();
    if pfx == 1 {
        dx_op_xreg(i, DX_XMM);
        dx_op_xm(i, DX_XMM, 16);
    } else {
        dx_op_xreg(i, DX_MM);
        dx_op_xm(i, DX_MM, 8);
    }
}

// String instruction: name plus b/w/d/q, with its rep prefix.
fn dx_string(i: *DisInsn, name: *u8, byte_form: bool, compares: bool) {
    dx_m(i, name);
    if byte_form {
        dx_madd(i, "b");
    } else {
        match dx_vsize() {
            2 => { dx_madd(i, "w"); }
            4 => { dx_madd(i, "d"); }
            else => { dx_madd(i, "q"); }
        }
    }
    if dx_rep == 0xf3 {
        if compares { i.pfx = "repe"; } else { i.pfx = "rep"; }
    } else if dx_rep == 0xf2 {
        i.pfx = "repne";
    }
}

// ---------------------------------------------------------------- x87

fn dx_x87(i: *DisInsn, op: i64) {
    dx_modrm();
    let r = dx_reg & 7;
    if dx_mod != 3 {
        var name = "";
        var size = 0;
        match op {
            0xd8 => { name = dx_x87_arith[r]; size = 4; }
            0xdc => { name = dx_x87_arith[r]; size = 8; }
            0xda => { name = dx_x87_iarith[r]; size = 4; }
            0xde => { name = dx_x87_iarith[r]; size = 2; }
            0xd9 => {
                size = 4;
                match r {
                    0 => { name = "fld"; }
                    2 => { name = "fst"; }
                    3 => { name = "fstp"; }
                    4 => { name = "fldenv"; size = 0; }
                    5 => { name = "fldcw"; size = 2; }
                    6 => { name = "fnstenv"; size = 0; }
                    7 => { name = "fnstcw"; size = 2; }
                    else => { }
                }
            }
            0xdb => {
                size = 4;
                match r {
                    0 => { name = "fild"; }
                    1 => { name = "fisttp"; }
                    2 => { name = "fist"; }
                    3 => { name = "fistp"; }
                    5 => { name = "fld"; size = 10; }
                    7 => { name = "fstp"; size = 10; }
                    else => { }
                }
            }
            0xdd => {
                size = 8;
                match r {
                    0 => { name = "fld"; }
                    1 => { name = "fisttp"; }
                    2 => { name = "fst"; }
                    3 => { name = "fstp"; }
                    4 => { name = "frstor"; size = 0; }
                    6 => { name = "fnsave"; size = 0; }
                    7 => { name = "fnstsw"; size = 2; }
                    else => { }
                }
            }
            else => { // 0xdf
                size = 2;
                match r {
                    0 => { name = "fild"; }
                    1 => { name = "fisttp"; }
                    2 => { name = "fist"; }
                    3 => { name = "fistp"; }
                    4 => { name = "fbld"; size = 10; }
                    5 => { name = "fild"; size = 8; }
                    6 => { name = "fbstp"; size = 10; }
                    else => { name = "fistp"; size = 8; }
                }
            }
        }
        if name[0] == 0 {
            dx_fail = true;
            return;
        }
        dx_m(i, name);
        dx_op_mem(i, size);
        return;
    }
    // register forms; `sti` is the stack register the instruction names
    let sti = dx_rm & 7;
    let low = (r << 3) | sti; // ModRM & 0x3f
    match op {
        0xd8 => {
            dx_m(i, dx_x87_arith[r]);
            if r != 2 && r != 3 { dx_op_reg(i, DX_ST, 0, 1); }
            dx_op_reg(i, DX_ST, sti, 0);
        }
        0xd9 => {
            if r == 0 {
                dx_m(i, "fld");
                dx_op_reg(i, DX_ST, sti, 0);
            } else if r == 1 {
                dx_m(i, "fxch");
                dx_op_reg(i, DX_ST, sti, 0);
            } else if low == 0x10 {
                dx_m(i, "fnop");
            } else if low >= 0x20 && dx_x87_d9[low - 0x20][0] != 0 {
                dx_m(i, dx_x87_d9[low - 0x20]);
            } else {
                dx_fail = true;
            }
        }
        0xda => {
            if r < 4 {
                match r {
                    0 => { dx_m(i, "fcmovb"); }
                    1 => { dx_m(i, "fcmove"); }
                    2 => { dx_m(i, "fcmovbe"); }
                    else => { dx_m(i, "fcmovu"); }
                }
                dx_op_reg(i, DX_ST, 0, 1);
                dx_op_reg(i, DX_ST, sti, 0);
            } else if low == 0x29 {
                dx_m(i, "fucompp");
            } else {
                dx_fail = true;
            }
        }
        0xdb => {
            if r < 4 || r == 5 || r == 6 {
                match r {
                    0 => { dx_m(i, "fcmovnb"); }
                    1 => { dx_m(i, "fcmovne"); }
                    2 => { dx_m(i, "fcmovnbe"); }
                    3 => { dx_m(i, "fcmovnu"); }
                    5 => { dx_m(i, "fucomi"); }
                    else => { dx_m(i, "fcomi"); }
                }
                dx_op_reg(i, DX_ST, 0, 1);
                dx_op_reg(i, DX_ST, sti, 0);
            } else if low == 0x22 {
                dx_m(i, "fnclex");
            } else if low == 0x23 {
                dx_m(i, "fninit");
            } else {
                dx_fail = true;
            }
        }
        0xdc => {
            // the reversed forms swap the roles of sub/subr and div/divr
            match r {
                0 => { dx_m(i, "fadd"); }
                1 => { dx_m(i, "fmul"); }
                4 => { dx_m(i, "fsubr"); }
                5 => { dx_m(i, "fsub"); }
                6 => { dx_m(i, "fdivr"); }
                7 => { dx_m(i, "fdiv"); }
                else => { dx_fail = true; }
            }
            dx_op_reg(i, DX_ST, sti, 0);
            dx_op_reg(i, DX_ST, 0, 1);
        }
        0xdd => {
            match r {
                0 => { dx_m(i, "ffree"); }
                2 => { dx_m(i, "fst"); }
                3 => { dx_m(i, "fstp"); }
                4 => { dx_m(i, "fucom"); }
                5 => { dx_m(i, "fucomp"); }
                else => { dx_fail = true; }
            }
            dx_op_reg(i, DX_ST, sti, 0);
        }
        0xde => {
            if low == 0x19 {
                dx_m(i, "fcompp");
                return;
            }
            match r {
                0 => { dx_m(i, "faddp"); }
                1 => { dx_m(i, "fmulp"); }
                4 => { dx_m(i, "fsubrp"); }
                5 => { dx_m(i, "fsubp"); }
                6 => { dx_m(i, "fdivrp"); }
                7 => { dx_m(i, "fdivp"); }
                else => { dx_fail = true; }
            }
            dx_op_reg(i, DX_ST, sti, 0);
            dx_op_reg(i, DX_ST, 0, 1);
        }
        else => { // 0xdf
            if low == 0x20 {
                dx_m(i, "fnstsw");
                dx_op_reg(i, DX_GPR, 0, 2);
            } else if r == 5 || r == 6 {
                if r == 5 { dx_m(i, "fucomip"); } else { dx_m(i, "fcomip"); }
                dx_op_reg(i, DX_ST, 0, 1);
                dx_op_reg(i, DX_ST, sti, 0);
            } else {
                dx_fail = true;
            }
        }
    }
}

// ---------------------------------------------------------------- 0F 38 and 0F 3A

fn dx_name_0f38(op: i64) *u8 {
    match op {
        0x00 => { return "pshufb"; }
        0x01 => { return "phaddw"; }
        0x02 => { return "phaddd"; }
        0x03 => { return "phaddsw"; }
        0x04 => { return "pmaddubsw"; }
        0x05 => { return "phsubw"; }
        0x06 => { return "phsubd"; }
        0x07 => { return "phsubsw"; }
        0x08 => { return "psignb"; }
        0x09 => { return "psignw"; }
        0x0a => { return "psignd"; }
        0x0b => { return "pmulhrsw"; }
        0x1c => { return "pabsb"; }
        0x1d => { return "pabsw"; }
        0x1e => { return "pabsd"; }
        else => { return ""; }
    }
}

// SSE4.1 and later: xmm only, 66 prefix required. Sets `*memsize`.
fn dx_name_0f38_66(op: i64, memsize: *i64) *u8 {
    *memsize = 16;
    match op {
        0x10 => { return "pblendvb"; }
        0x14 => { return "blendvps"; }
        0x15 => { return "blendvpd"; }
        0x17 => { return "ptest"; }
        0x20 => { *memsize = 8; return "pmovsxbw"; }
        0x21 => { *memsize = 4; return "pmovsxbd"; }
        0x22 => { *memsize = 2; return "pmovsxbq"; }
        0x23 => { *memsize = 8; return "pmovsxwd"; }
        0x24 => { *memsize = 4; return "pmovsxwq"; }
        0x25 => { *memsize = 8; return "pmovsxdq"; }
        0x28 => { return "pmuldq"; }
        0x29 => { return "pcmpeqq"; }
        0x2a => { return "movntdqa"; }
        0x2b => { return "packusdw"; }
        0x30 => { *memsize = 8; return "pmovzxbw"; }
        0x31 => { *memsize = 4; return "pmovzxbd"; }
        0x32 => { *memsize = 2; return "pmovzxbq"; }
        0x33 => { *memsize = 8; return "pmovzxwd"; }
        0x34 => { *memsize = 4; return "pmovzxwq"; }
        0x35 => { *memsize = 8; return "pmovzxdq"; }
        0x37 => { return "pcmpgtq"; }
        0x38 => { return "pminsb"; }
        0x39 => { return "pminsd"; }
        0x3a => { return "pminuw"; }
        0x3b => { return "pminud"; }
        0x3c => { return "pmaxsb"; }
        0x3d => { return "pmaxsd"; }
        0x3e => { return "pmaxuw"; }
        0x3f => { return "pmaxud"; }
        0x40 => { return "pmulld"; }
        0x41 => { return "phminposuw"; }
        0xdb => { return "aesimc"; }
        0xdc => { return "aesenc"; }
        0xdd => { return "aesenclast"; }
        0xde => { return "aesdec"; }
        0xdf => { return "aesdeclast"; }
        else => { return ""; }
    }
}

fn dx_0f38(i: *DisInsn) {
    let op = dx_u8();
    let pfx = dx_sse_pfx();
    if op == 0xf0 || op == 0xf1 {
        if dx_rep == 0xf2 { // crc32 r, r/m
            dx_m(i, "crc32");
            dx_modrm();
            var dsize = 4;
            if dx_rexw { dsize = 8; }
            dx_op_gpr(i, dx_reg, dsize);
            if op == 0xf0 { dx_op_rm(i, 1); } else { dx_op_rm(i, dx_vsize()); }
            return;
        }
        dx_m(i, "movbe");
        dx_modrm();
        if op == 0xf0 {
            dx_op_gpr(i, dx_reg, dx_vsize());
            dx_op_mem(i, dx_vsize());
        } else {
            dx_op_mem(i, dx_vsize());
            dx_op_gpr(i, dx_reg, dx_vsize());
        }
        return;
    }
    if op == 0xf6 && (pfx == 1 || pfx == 2) {
        // multi-precision add with carry (adcx) or overflow (adox) flag
        var size = 4;
        if dx_rexw { size = 8; }
        if pfx == 1 { dx_rm_reg(i, "adcx", size, true); } else { dx_rm_reg(i, "adox", size, true); }
        return;
    }
    if op >= 0xc8 && op <= 0xcd && pfx == 0 {
        match op {
            0xc8 => { dx_x_xm(i, "sha1nexte", 16); }
            0xc9 => { dx_x_xm(i, "sha1msg1", 16); }
            0xca => { dx_x_xm(i, "sha1msg2", 16); }
            0xcb => { dx_x_xm(i, "sha256rnds2", 16); dx_op_reg(i, DX_XMM, 0, 0); }
            0xcc => { dx_x_xm(i, "sha256msg1", 16); }
            else => { dx_x_xm(i, "sha256msg2", 16); }
        }
        return;
    }
    let both = dx_name_0f38(op);
    if both[0] != 0 {
        dx_packed(i, both);
        return;
    }
    var memsize = 16;
    let name = dx_name_0f38_66(op, &memsize);
    if name[0] == 0 || pfx != 1 {
        dx_fail = true;
        return;
    }
    dx_x_xm(i, name, memsize);
    // the variable blends take their mask in xmm0, implicitly
    if op == 0x10 || op == 0x14 || op == 0x15 { dx_op_reg(i, DX_XMM, 0, 0); }
}

fn dx_0f3a(i: *DisInsn) {
    let op = dx_u8();
    if op == 0xcc && dx_sse_pfx() == 0 {
        dx_x_xm(i, "sha1rnds4", 16);
        dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        return;
    }
    if dx_sse_pfx() != 1 && op != 0x0f {
        dx_fail = true;
        return;
    }
    var name = "";
    var memsize = 16;
    match op {
        0x08 => { name = "roundps"; }
        0x09 => { name = "roundpd"; }
        0x0a => { name = "roundss"; memsize = 4; }
        0x0b => { name = "roundsd"; memsize = 8; }
        0x0c => { name = "blendps"; }
        0x0d => { name = "blendpd"; }
        0x0e => { name = "pblendw"; }
        0x0f => {
            dx_packed(i, "palignr");
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
            return;
        }
        0x14, 0x15, 0x16, 0x17 => {
            // extract: r/m, xmm, imm8
            dx_modrm();
            match op {
                0x14 => { dx_m(i, "pextrb"); dx_op_rm2(i, 4, 1); }
                0x15 => { dx_m(i, "pextrw"); dx_op_rm2(i, 4, 2); }
                0x16 => {
                    if dx_rexw { dx_m(i, "pextrq"); dx_op_rm(i, 8); } else { dx_m(i, "pextrd"); dx_op_rm(i, 4); }
                }
                else => { dx_m(i, "extractps"); dx_op_rm(i, 4); }
            }
            dx_op_xreg(i, DX_XMM);
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
            return;
        }
        0x20, 0x22 => {
            // insert: xmm, r/m, imm8
            dx_modrm();
            if op == 0x20 {
                dx_m(i, "pinsrb");
                dx_op_xreg(i, DX_XMM);
                dx_op_rm2(i, 4, 1);
            } else if dx_rexw {
                dx_m(i, "pinsrq");
                dx_op_xreg(i, DX_XMM);
                dx_op_rm(i, 8);
            } else {
                dx_m(i, "pinsrd");
                dx_op_xreg(i, DX_XMM);
                dx_op_rm(i, 4);
            }
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
            return;
        }
        0x21 => { name = "insertps"; memsize = 4; }
        0x40 => { name = "dpps"; }
        0x41 => { name = "dppd"; }
        0x42 => { name = "mpsadbw"; }
        0x44 => { name = "pclmulqdq"; }
        0x60 => { name = "pcmpestrm"; }
        0x61 => { name = "pcmpestri"; }
        0x62 => { name = "pcmpistrm"; }
        0x63 => { name = "pcmpistri"; }
        0xdf => { name = "aeskeygenassist"; }
        else => { }
    }
    if name[0] == 0 {
        dx_fail = true;
        return;
    }
    dx_x_xm(i, name, memsize);
    dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
}

// ---------------------------------------------------------------- 0F xx

// Packed-integer opcodes that exist as both MMX and (with 66) SSE2 instructions.
fn dx_name_packed(op: i64) *u8 {
    match op {
        0x60 => { return "punpcklbw"; }
        0x61 => { return "punpcklwd"; }
        0x62 => { return "punpckldq"; }
        0x63 => { return "packsswb"; }
        0x64 => { return "pcmpgtb"; }
        0x65 => { return "pcmpgtw"; }
        0x66 => { return "pcmpgtd"; }
        0x67 => { return "packuswb"; }
        0x68 => { return "punpckhbw"; }
        0x69 => { return "punpckhwd"; }
        0x6a => { return "punpckhdq"; }
        0x6b => { return "packssdw"; }
        0x74 => { return "pcmpeqb"; }
        0x75 => { return "pcmpeqw"; }
        0x76 => { return "pcmpeqd"; }
        0xd1 => { return "psrlw"; }
        0xd2 => { return "psrld"; }
        0xd3 => { return "psrlq"; }
        0xd4 => { return "paddq"; }
        0xd5 => { return "pmullw"; }
        0xd8 => { return "psubusb"; }
        0xd9 => { return "psubusw"; }
        0xda => { return "pminub"; }
        0xdb => { return "pand"; }
        0xdc => { return "paddusb"; }
        0xdd => { return "paddusw"; }
        0xde => { return "pmaxub"; }
        0xdf => { return "pandn"; }
        0xe0 => { return "pavgb"; }
        0xe1 => { return "psraw"; }
        0xe2 => { return "psrad"; }
        0xe3 => { return "pavgw"; }
        0xe4 => { return "pmulhuw"; }
        0xe5 => { return "pmulhw"; }
        0xe8 => { return "psubsb"; }
        0xe9 => { return "psubsw"; }
        0xea => { return "pminsw"; }
        0xeb => { return "por"; }
        0xec => { return "paddsb"; }
        0xed => { return "paddsw"; }
        0xee => { return "pmaxsw"; }
        0xef => { return "pxor"; }
        0xf1 => { return "psllw"; }
        0xf2 => { return "pslld"; }
        0xf3 => { return "psllq"; }
        0xf4 => { return "pmuludq"; }
        0xf5 => { return "pmaddwd"; }
        0xf6 => { return "psadbw"; }
        0xf8 => { return "psubb"; }
        0xf9 => { return "psubw"; }
        0xfa => { return "psubd"; }
        0xfb => { return "psubq"; }
        0xfc => { return "paddb"; }
        0xfd => { return "paddw"; }
        0xfe => { return "paddd"; }
        else => { return ""; }
    }
}

fn dx_two(i: *DisInsn) {
    let op = dx_u8();
    let pfx = dx_sse_pfx();
    let v = dx_vsize();

    if op >= 0x40 && op <= 0x4f {
        dx_rm_reg(i, "cmov", v, true);
        dx_madd(i, dx_cc_names[op & 15]);
        return;
    }
    if op >= 0x80 && op <= 0x8f {
        dx_m(i, "j");
        dx_madd(i, dx_cc_names[op & 15]);
        dx_op_rel(i, dx_i32(), DX_FLOW_JCC);
        return;
    }
    if op >= 0x90 && op <= 0x9f {
        dx_m(i, "set");
        dx_madd(i, dx_cc_names[op & 15]);
        dx_modrm();
        dx_op_rm(i, 1);
        return;
    }
    if op >= 0xc8 && op <= 0xcf {
        dx_m(i, "bswap");
        var size = 4;
        if dx_rexw { size = 8; }
        dx_op_gpr(i, (op & 7) | dx_b, size);
        return;
    }
    if op >= 0x51 && op <= 0x5f && op != 0x5a && op != 0x5b {
        // sqrt, logic and arithmetic: ps / pd / ss / sd by prefix
        if (op == 0x52 || op == 0x53) && (pfx == 1 || pfx == 3) { dx_fail = true; }
        if op >= 0x54 && op <= 0x57 && pfx > 1 { dx_fail = true; }
        var memsize = 16;
        var suffix = "ps";
        match pfx {
            1 => { suffix = "pd"; }
            2 => { suffix = "ss"; memsize = 4; }
            3 => { suffix = "sd"; memsize = 8; }
            else => { }
        }
        dx_x_xm(i, dx_sse_names[op & 15], memsize);
        dx_madd(i, suffix);
        return;
    }
    let packed = dx_name_packed(op);
    if packed[0] != 0 {
        dx_packed(i, packed);
        return;
    }

    match op {
        0x00 => {
            dx_modrm();
            match dx_reg & 7 {
                0 => { dx_m(i, "sldt"); }
                1 => { dx_m(i, "str"); }
                2 => { dx_m(i, "lldt"); }
                3 => { dx_m(i, "ltr"); }
                4 => { dx_m(i, "verr"); }
                5 => { dx_m(i, "verw"); }
                else => { dx_fail = true; }
            }
            dx_op_rm(i, 2);
        }
        0x01 => {
            dx_modrm();
            if dx_mod == 3 {
                match ((dx_reg & 7) << 3) | (dx_rm & 7) {
                    0x01 => { dx_m(i, "vmcall"); }
                    0x02 => { dx_m(i, "vmlaunch"); }
                    0x03 => { dx_m(i, "vmresume"); }
                    0x04 => { dx_m(i, "vmxoff"); }
                    0x08 => { dx_m(i, "monitor"); }
                    0x09 => { dx_m(i, "mwait"); }
                    0x0a => { dx_m(i, "clac"); }
                    0x0b => { dx_m(i, "stac"); }
                    0x10 => { dx_m(i, "xgetbv"); }
                    0x11 => { dx_m(i, "xsetbv"); }
                    0x15 => { dx_m(i, "xend"); }
                    0x16 => { dx_m(i, "xtest"); }
                    0x38 => { dx_m(i, "swapgs"); }
                    0x39 => { dx_m(i, "rdtscp"); }
                    else => { dx_fail = true; }
                }
            } else {
                match dx_reg & 7 {
                    0 => { dx_m(i, "sgdt"); dx_op_mem(i, 0); }
                    1 => { dx_m(i, "sidt"); dx_op_mem(i, 0); }
                    2 => { dx_m(i, "lgdt"); dx_op_mem(i, 0); }
                    3 => { dx_m(i, "lidt"); dx_op_mem(i, 0); }
                    4 => { dx_m(i, "smsw"); dx_op_mem(i, 2); }
                    6 => { dx_m(i, "lmsw"); dx_op_mem(i, 2); }
                    7 => { dx_m(i, "invlpg"); dx_op_mem(i, 1); }
                    else => { dx_fail = true; }
                }
            }
        }
        0x02 => { dx_rm_reg(i, "lar", v, true); }
        0x03 => { dx_rm_reg(i, "lsl", v, true); }
        0x05 => { dx_m(i, "syscall"); }
        0x06 => { dx_m(i, "clts"); }
        0x07 => { dx_m(i, "sysret"); }
        0x08 => { dx_m(i, "invd"); }
        0x09 => { dx_m(i, "wbinvd"); }
        0x0b => { dx_m(i, "ud2"); }
        0x0d => {
            dx_modrm();
            if dx_reg & 7 == 1 { dx_m(i, "prefetchw"); } else { dx_m(i, "prefetch"); }
            dx_op_mem(i, 1);
        }
        0x10, 0x11 => {
            var memsize = 16;
            if pfx == 2 { memsize = 4; } else if pfx == 3 { memsize = 8; }
            let name = dx_pick(pfx, "movups", "movupd", "movss", "movsd");
            if op == 0x10 { dx_x_xm(i, name, memsize); } else { dx_xm_x(i, name, memsize); }
        }
        0x12 => {
            dx_modrm();
            match pfx {
                0 => { if dx_mod == 3 { dx_m(i, "movhlps"); } else { dx_m(i, "movlps"); } }
                1 => { dx_m(i, "movlpd"); }
                2 => { dx_m(i, "movsldup"); }
                else => { dx_m(i, "movddup"); }
            }
            dx_op_xreg(i, DX_XMM);
            if pfx == 2 { dx_op_xm(i, DX_XMM, 16); } else if pfx == 1 { dx_op_mem(i, 8); } else { dx_op_xm(i, DX_XMM, 8); }
        }
        0x13, 0x17 => {
            if pfx > 1 { dx_fail = true; }
            dx_modrm();
            if op == 0x13 {
                if pfx == 1 { dx_m(i, "movlpd"); } else { dx_m(i, "movlps"); }
            } else {
                if pfx == 1 { dx_m(i, "movhpd"); } else { dx_m(i, "movhps"); }
            }
            dx_op_mem(i, 8);
            dx_op_xreg(i, DX_XMM);
        }
        0x14 => { dx_x_xm(i, dx_pick(pfx, "unpcklps", "unpcklpd", "", ""), 16); }
        0x15 => { dx_x_xm(i, dx_pick(pfx, "unpckhps", "unpckhpd", "", ""), 16); }
        0x16 => {
            dx_modrm();
            match pfx {
                0 => { if dx_mod == 3 { dx_m(i, "movlhps"); } else { dx_m(i, "movhps"); } }
                1 => { dx_m(i, "movhpd"); }
                2 => { dx_m(i, "movshdup"); }
                else => { dx_fail = true; }
            }
            dx_op_xreg(i, DX_XMM);
            if pfx == 2 { dx_op_xm(i, DX_XMM, 16); } else if pfx == 1 { dx_op_mem(i, 8); } else { dx_op_xm(i, DX_XMM, 8); }
        }
        0x18 => {
            dx_modrm();
            match dx_reg & 7 {
                0 => { dx_m(i, "prefetchnta"); }
                1 => { dx_m(i, "prefetcht0"); }
                2 => { dx_m(i, "prefetcht1"); }
                3 => { dx_m(i, "prefetcht2"); }
                else => { dx_m(i, "nop"); }
            }
            if dx_reg & 7 < 4 { dx_op_mem(i, 1); } else { dx_op_rm(i, v); }
        }
        0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f => {
            dx_modrm();
            if op == 0x1e && dx_rep == 0xf3 && dx_mod == 3 && dx_reg & 7 == 7 && dx_rm & 7 == 2 {
                dx_m(i, "endbr64");
            } else if op == 0x1e && dx_rep == 0xf3 && dx_mod == 3 && dx_reg & 7 == 7 && dx_rm & 7 == 3 {
                dx_m(i, "endbr32");
            } else {
                dx_m(i, "nop");
                dx_op_rm(i, v);
            }
        }
        0x20, 0x21, 0x22, 0x23 => {
            dx_modrm();
            dx_m(i, "mov");
            var rclass = DX_CR;
            if op & 1 == 1 { rclass = DX_DR; }
            if op & 2 == 0 {
                dx_op_reg(i, DX_GPR, dx_rm, 8);
                dx_op_reg(i, rclass, dx_reg, 0);
            } else {
                dx_op_reg(i, rclass, dx_reg, 0);
                dx_op_reg(i, DX_GPR, dx_rm, 8);
            }
        }
        0x28 => { dx_x_xm(i, dx_pick(pfx, "movaps", "movapd", "", ""), 16); }
        0x29 => { dx_xm_x(i, dx_pick(pfx, "movaps", "movapd", "", ""), 16); }
        0x2a => {
            dx_m(i, dx_pick(pfx, "cvtpi2ps", "cvtpi2pd", "cvtsi2ss", "cvtsi2sd"));
            dx_modrm();
            dx_op_xreg(i, DX_XMM);
            if pfx < 2 {
                dx_op_xm(i, DX_MM, 8);
            } else if dx_rexw {
                dx_op_rm(i, 8);
            } else {
                dx_op_rm(i, 4);
            }
        }
        0x2b => {
            dx_m(i, dx_pick(pfx, "movntps", "movntpd", "", ""));
            dx_modrm();
            dx_op_mem(i, 16);
            dx_op_xreg(i, DX_XMM);
        }
        0x2c, 0x2d => {
            if op == 0x2c {
                dx_m(i, dx_pick(pfx, "cvttps2pi", "cvttpd2pi", "cvttss2si", "cvttsd2si"));
            } else {
                dx_m(i, dx_pick(pfx, "cvtps2pi", "cvtpd2pi", "cvtss2si", "cvtsd2si"));
            }
            dx_modrm();
            if pfx < 2 {
                dx_op_xreg(i, DX_MM);
                if pfx == 1 { dx_op_xm(i, DX_XMM, 16); } else { dx_op_xm(i, DX_XMM, 8); }
            } else {
                if dx_rexw { dx_op_gpr(i, dx_reg, 8); } else { dx_op_gpr(i, dx_reg, 4); }
                if pfx == 2 { dx_op_xm(i, DX_XMM, 4); } else { dx_op_xm(i, DX_XMM, 8); }
            }
        }
        0x2e, 0x2f => {
            if pfx > 1 { dx_fail = true; }
            var memsize = 4;
            if pfx == 1 { memsize = 8; }
            if op == 0x2e {
                dx_x_xm(i, dx_pick(pfx & 1, "ucomiss", "ucomisd", "", ""), memsize);
            } else {
                dx_x_xm(i, dx_pick(pfx & 1, "comiss", "comisd", "", ""), memsize);
            }
        }
        0x30 => { dx_m(i, "wrmsr"); }
        0x31 => { dx_m(i, "rdtsc"); }
        0x32 => { dx_m(i, "rdmsr"); }
        0x33 => { dx_m(i, "rdpmc"); }
        0x34 => { dx_m(i, "sysenter"); }
        0x35 => { dx_m(i, "sysexit"); }
        0x38 => { dx_0f38(i); }
        0x3a => { dx_0f3a(i); }
        0x50 => {
            dx_m(i, dx_pick(pfx, "movmskps", "movmskpd", "", ""));
            dx_modrm();
            if dx_mod != 3 { dx_fail = true; }
            dx_op_gpr(i, dx_reg, 4);
            dx_op_xm(i, DX_XMM, 0);
        }
        0x5a => {
            match pfx {
                0 => { dx_x_xm(i, "cvtps2pd", 8); }
                1 => { dx_x_xm(i, "cvtpd2ps", 16); }
                2 => { dx_x_xm(i, "cvtss2sd", 4); }
                else => { dx_x_xm(i, "cvtsd2ss", 8); }
            }
        }
        0x5b => { dx_x_xm(i, dx_pick(pfx, "cvtdq2ps", "cvtps2dq", "cvttps2dq", ""), 16); }
        0x6c => { dx_x_xm(i, dx_pick(pfx, "", "punpcklqdq", "", ""), 16); }
        0x6d => { dx_x_xm(i, dx_pick(pfx, "", "punpckhqdq", "", ""), 16); }
        0x6e => {
            if pfx > 1 { dx_fail = true; }
            dx_modrm();
            if dx_rexw { dx_m(i, "movq"); } else { dx_m(i, "movd"); }
            if pfx == 1 { dx_op_xreg(i, DX_XMM); } else { dx_op_xreg(i, DX_MM); }
            if dx_rexw { dx_op_rm(i, 8); } else { dx_op_rm(i, 4); }
        }
        0x6f => {
            match pfx {
                0 => { dx_packed(i, "movq"); }
                1 => { dx_x_xm(i, "movdqa", 16); }
                2 => { dx_x_xm(i, "movdqu", 16); }
                else => { dx_fail = true; }
            }
        }
        0x70 => {
            if pfx == 0 {
                dx_packed(i, "pshufw");
            } else {
                dx_x_xm(i, dx_pick(pfx, "", "pshufd", "pshufhw", "pshuflw"), 16);
            }
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0x71, 0x72, 0x73 => {
            if pfx > 1 { dx_fail = true; }
            dx_modrm();
            if dx_mod != 3 { dx_fail = true; }
            let r = dx_reg & 7;
            var name = "";
            if op == 0x71 {
                if r == 2 { name = "psrlw"; } else if r == 4 { name = "psraw"; } else if r == 6 { name = "psllw"; }
            } else if op == 0x72 {
                if r == 2 { name = "psrld"; } else if r == 4 { name = "psrad"; } else if r == 6 { name = "pslld"; }
            } else {
                if r == 2 { name = "psrlq"; } else if r == 6 { name = "psllq"; }
                if pfx == 1 && r == 3 { name = "psrldq"; }
                if pfx == 1 && r == 7 { name = "pslldq"; }
            }
            if name[0] == 0 { dx_fail = true; }
            dx_m(i, name);
            if pfx == 1 { dx_op_xm(i, DX_XMM, 0); } else { dx_op_xm(i, DX_MM, 0); }
            dx_op_imm(i, dx_u8(), 1, DX_IMM_DEC);
        }
        0x77 => { dx_m(i, "emms"); }
        0x7c => { dx_x_xm(i, dx_pick(pfx, "", "haddpd", "", "haddps"), 16); }
        0x7d => { dx_x_xm(i, dx_pick(pfx, "", "hsubpd", "", "hsubps"), 16); }
        0x7e => {
            if pfx == 2 {
                dx_x_xm(i, "movq", 8);
            } else if pfx == 3 {
                dx_fail = true;
            } else {
                dx_modrm();
                if dx_rexw { dx_m(i, "movq"); dx_op_rm(i, 8); } else { dx_m(i, "movd"); dx_op_rm(i, 4); }
                if pfx == 1 { dx_op_xreg(i, DX_XMM); } else { dx_op_xreg(i, DX_MM); }
            }
        }
        0x7f => {
            match pfx {
                0 => {
                    dx_m(i, "movq");
                    dx_modrm();
                    dx_op_xm(i, DX_MM, 8);
                    dx_op_xreg(i, DX_MM);
                }
                1 => { dx_xm_x(i, "movdqa", 16); }
                2 => { dx_xm_x(i, "movdqu", 16); }
                else => { dx_fail = true; }
            }
        }
        0xa0 => { dx_m(i, "push"); dx_op_reg(i, DX_SEG, 4, 0); }
        0xa1 => { dx_m(i, "pop"); dx_op_reg(i, DX_SEG, 4, 0); }
        0xa2 => { dx_m(i, "cpuid"); }
        0xa3 => { dx_rm_reg(i, "bt", v, false); }
        0xa4, 0xa5, 0xac, 0xad => {
            if op < 0xa8 { dx_rm_reg(i, "shld", v, false); } else { dx_rm_reg(i, "shrd", v, false); }
            if op & 1 == 0 { dx_op_imm(i, dx_u8(), 1, DX_IMM_DEC); } else { dx_op_reg(i, DX_GPR, 1, 1); }
        }
        0xa8 => { dx_m(i, "push"); dx_op_reg(i, DX_SEG, 5, 0); }
        0xa9 => { dx_m(i, "pop"); dx_op_reg(i, DX_SEG, 5, 0); }
        0xab => { dx_rm_reg(i, "bts", v, false); }
        0xae => {
            dx_modrm();
            let r = dx_reg & 7;
            if dx_mod == 3 {
                match r {
                    5 => { dx_m(i, "lfence"); }
                    6 => { dx_m(i, "mfence"); }
                    7 => { dx_m(i, "sfence"); }
                    else => {
                        // F3 0F AE /0-/3: rdfsbase, rdgsbase, wrfsbase, wrgsbase
                        if dx_rep == 0xf3 && r < 4 {
                            match r {
                                0 => { dx_m(i, "rdfsbase"); }
                                1 => { dx_m(i, "rdgsbase"); }
                                2 => { dx_m(i, "wrfsbase"); }
                                else => { dx_m(i, "wrgsbase"); }
                            }
                            if dx_rexw { dx_op_gpr(i, dx_rm, 8); } else { dx_op_gpr(i, dx_rm, 4); }
                        } else {
                            dx_fail = true;
                        }
                    }
                }
            } else {
                var size = 0;
                match r {
                    0 => { dx_m(i, "fxsave"); }
                    1 => { dx_m(i, "fxrstor"); }
                    2 => { dx_m(i, "ldmxcsr"); size = 4; }
                    3 => { dx_m(i, "stmxcsr"); size = 4; }
                    4 => { dx_m(i, "xsave"); }
                    5 => { dx_m(i, "xrstor"); }
                    6 => { dx_m(i, "xsaveopt"); }
                    else => { dx_m(i, "clflush"); size = 1; }
                }
                dx_op_mem(i, size);
            }
        }
        0xaf => { dx_rm_reg(i, "imul", v, true); }
        0xb0 => { dx_rm_reg(i, "cmpxchg", 1, false); }
        0xb1 => { dx_rm_reg(i, "cmpxchg", v, false); }
        0xb3 => { dx_rm_reg(i, "btr", v, false); }
        0xb6, 0xb7, 0xbe, 0xbf => {
            if op < 0xb8 { dx_m(i, "movzx"); } else { dx_m(i, "movsx"); }
            dx_modrm();
            dx_op_gpr(i, dx_reg, v);
            if op & 1 == 0 { dx_op_rm(i, 1); } else { dx_op_rm(i, 2); }
        }
        0xb8 => {
            if dx_rep != 0xf3 { dx_fail = true; }
            dx_rm_reg(i, "popcnt", v, true);
        }
        0xb9 => { dx_rm_reg(i, "ud1", v, true); }
        0xba => {
            dx_modrm();
            match dx_reg & 7 {
                4 => { dx_m(i, "bt"); }
                5 => { dx_m(i, "bts"); }
                6 => { dx_m(i, "btr"); }
                7 => { dx_m(i, "btc"); }
                else => { dx_fail = true; }
            }
            dx_op_rm(i, v);
            dx_op_imm(i, dx_u8(), 1, DX_IMM_DEC);
        }
        0xbb => { dx_rm_reg(i, "btc", v, false); }
        0xbc => { if dx_rep == 0xf3 { dx_rm_reg(i, "tzcnt", v, true); } else { dx_rm_reg(i, "bsf", v, true); } }
        0xbd => { if dx_rep == 0xf3 { dx_rm_reg(i, "lzcnt", v, true); } else { dx_rm_reg(i, "bsr", v, true); } }
        0xc0 => { dx_rm_reg(i, "xadd", 1, false); }
        0xc1 => { dx_rm_reg(i, "xadd", v, false); }
        0xc2 => {
            var memsize = 16;
            var suffix = "ps";
            match pfx {
                1 => { suffix = "pd"; }
                2 => { suffix = "ss"; memsize = 4; }
                3 => { suffix = "sd"; memsize = 8; }
                else => { }
            }
            dx_x_xm(i, "cmp", memsize);
            let pred = dx_u8();
            if pred < 8 {
                dx_madd(i, dx_cmp_names[pred]);
                dx_madd(i, suffix);
            } else {
                dx_madd(i, suffix);
                dx_op_imm(i, pred, 1, DX_IMM_UNSIGNED);
            }
        }
        0xc3 => {
            if pfx != 0 { dx_fail = true; }
            dx_m(i, "movnti");
            dx_modrm();
            if dx_rexw { dx_op_mem(i, 8); dx_op_gpr(i, dx_reg, 8); } else { dx_op_mem(i, 4); dx_op_gpr(i, dx_reg, 4); }
        }
        0xc4 => {
            if pfx > 1 { dx_fail = true; }
            dx_m(i, "pinsrw");
            dx_modrm();
            if pfx == 1 { dx_op_xreg(i, DX_XMM); } else { dx_op_xreg(i, DX_MM); }
            dx_op_rm2(i, 4, 2);
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0xc5 => {
            if pfx > 1 { dx_fail = true; }
            dx_m(i, "pextrw");
            dx_modrm();
            if dx_mod != 3 { dx_fail = true; }
            dx_op_gpr(i, dx_reg, 4);
            if pfx == 1 { dx_op_xm(i, DX_XMM, 0); } else { dx_op_xm(i, DX_MM, 0); }
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0xc6 => {
            dx_x_xm(i, dx_pick(pfx, "shufps", "shufpd", "", ""), 16);
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0xc7 => {
            dx_modrm();
            let r = dx_reg & 7;
            if dx_mod != 3 && r == 1 {
                if dx_rexw { dx_m(i, "cmpxchg16b"); dx_op_mem(i, 16); } else { dx_m(i, "cmpxchg8b"); dx_op_mem(i, 8); }
            } else if dx_mod == 3 && (r == 6 || r == 7) {
                if r == 6 { dx_m(i, "rdrand"); } else { dx_m(i, "rdseed"); }
                dx_op_gpr(i, dx_rm, v);
            } else {
                dx_fail = true;
            }
        }
        0xd0 => { dx_x_xm(i, dx_pick(pfx, "", "addsubpd", "", "addsubps"), 16); }
        0xd6 => {
            dx_modrm();
            match pfx {
                1 => { dx_m(i, "movq"); dx_op_xm(i, DX_XMM, 8); dx_op_xreg(i, DX_XMM); }
                2 => { dx_m(i, "movq2dq"); dx_op_xreg(i, DX_XMM); dx_op_xm(i, DX_MM, 0); }
                3 => { dx_m(i, "movdq2q"); dx_op_xreg(i, DX_MM); dx_op_xm(i, DX_XMM, 0); }
                else => { dx_fail = true; }
            }
            if pfx > 1 && dx_mod != 3 { dx_fail = true; }
        }
        0xd7 => {
            if pfx > 1 { dx_fail = true; }
            dx_m(i, "pmovmskb");
            dx_modrm();
            if dx_mod != 3 { dx_fail = true; }
            dx_op_gpr(i, dx_reg, 4);
            if pfx == 1 { dx_op_xm(i, DX_XMM, 0); } else { dx_op_xm(i, DX_MM, 0); }
        }
        0xe6 => {
            if pfx == 2 { dx_x_xm(i, "cvtdq2pd", 8); } else { dx_x_xm(i, dx_pick(pfx, "", "cvttpd2dq", "", "cvtpd2dq"), 16); }
        }
        0xe7 => {
            if pfx > 1 { dx_fail = true; }
            dx_modrm();
            if pfx == 1 {
                dx_m(i, "movntdq");
                dx_op_mem(i, 16);
                dx_op_xreg(i, DX_XMM);
            } else {
                dx_m(i, "movntq");
                dx_op_mem(i, 8);
                dx_op_xreg(i, DX_MM);
            }
        }
        0xf0 => {
            if pfx != 3 { dx_fail = true; }
            dx_m(i, "lddqu");
            dx_modrm();
            dx_op_xreg(i, DX_XMM);
            dx_op_mem(i, 16);
        }
        0xf7 => {
            if pfx > 1 { dx_fail = true; }
            dx_modrm();
            if dx_mod != 3 { dx_fail = true; }
            if pfx == 1 {
                dx_m(i, "maskmovdqu");
                dx_op_xreg(i, DX_XMM);
                dx_op_xm(i, DX_XMM, 0);
            } else {
                dx_m(i, "maskmovq");
                dx_op_xreg(i, DX_MM);
                dx_op_xm(i, DX_MM, 0);
            }
        }
        0xff => { dx_rm_reg(i, "ud0", 4, true); }
        else => { dx_fail = true; }
    }
}

// ---------------------------------------------------------------- VEX and EVEX

// AVX and AVX-512 instructions are not decoded, but their length is worked
// out so that the listing stays aligned with the code that follows. They
// print as `(avx)` / `(avx512)`.
fn dx_vex(i: *DisInsn, op: i64) {
    var map = 1;
    if op == 0xc5 {
        dx_u8();
    } else if op == 0xc4 {
        map = dx_u8() & 31;
        dx_u8();
    } else {
        map = dx_u8() & 7;
        dx_u8();
        dx_u8();
    }
    if map < 1 || map > 3 {
        dx_fail = true;
        return;
    }
    let opcode = dx_u8();
    if op == 0xc4 || op == 0xc5 { dx_m(i, "(avx)"); } else { dx_m(i, "(avx512)"); }
    if map == 1 && opcode == 0x77 && op != 0x62 {
        // the two AVX instructions without operands are worth naming
        if dx_code[dx_pos - 2] & 4 != 0 { dx_m(i, "vzeroall"); } else { dx_m(i, "vzeroupper"); }
        return;
    }
    dx_modrm();
    var imm = map == 3;
    if map == 1 {
        match opcode {
            0x70, 0x71, 0x72, 0x73, 0xc2, 0xc4, 0xc5, 0xc6 => { imm = true; }
            else => { }
        }
    }
    if imm { dx_u8(); }
}

// ---------------------------------------------------------------- one-byte opcodes

fn dx_one(i: *DisInsn, op: i64) {
    let v = dx_vsize();

    if op == 0x0f {
        dx_two(i);
        return;
    }
    if op < 0x40 {
        // the eight ALU instructions, six forms each
        let alu = op >> 3;
        let form = op & 7;
        if form >= 6 {
            dx_fail = true; // push/pop of segment registers, BCD adjusts: not in 64-bit mode
            return;
        }
        let name = dx_alu_names[alu];
        match form {
            0 => { dx_rm_reg(i, name, 1, false); }
            1 => { dx_rm_reg(i, name, v, false); }
            2 => { dx_rm_reg(i, name, 1, true); }
            3 => { dx_rm_reg(i, name, v, true); }
            4 => {
                dx_m(i, name);
                dx_op_reg(i, DX_GPR, 0, 1);
                dx_op_alu_imm(i, alu, dx_i8(), 1);
            }
            else => {
                dx_m(i, name);
                dx_op_reg(i, DX_GPR, 0, v);
                dx_op_alu_imm(i, alu, dx_immz(v), v);
            }
        }
        return;
    }
    if op >= 0x50 && op <= 0x5f {
        if op < 0x58 { dx_m(i, "push"); } else { dx_m(i, "pop"); }
        dx_op_reg(i, DX_GPR, (op & 7) | dx_b, dx_stack_size());
        return;
    }
    if op >= 0x70 && op <= 0x7f {
        dx_m(i, "j");
        dx_madd(i, dx_cc_names[op & 15]);
        dx_op_rel(i, dx_i8(), DX_FLOW_JCC);
        return;
    }
    if op >= 0x91 && op <= 0x97 {
        dx_m(i, "xchg");
        dx_op_reg(i, DX_GPR, 0, v);
        dx_op_reg(i, DX_GPR, (op & 7) | dx_b, v);
        return;
    }
    if op >= 0xb0 && op <= 0xb7 {
        dx_m(i, "mov");
        dx_op_gpr(i, (op & 7) | dx_b, 1);
        dx_op_imm(i, dx_i8(), 1, DX_IMM_UNSIGNED);
        return;
    }
    if op >= 0xb8 && op <= 0xbf {
        dx_m(i, "mov");
        dx_op_reg(i, DX_GPR, (op & 7) | dx_b, v);
        if v == 8 { dx_op_imm(i, dx_i64(), 8, DX_IMM_UNSIGNED); } else { dx_op_imm(i, dx_immz(v), v, DX_IMM_UNSIGNED); }
        return;
    }
    if op >= 0xd8 && op <= 0xdf {
        dx_x87(i, op);
        return;
    }
    if op == 0xc4 || op == 0xc5 || op == 0x62 {
        dx_vex(i, op);
        return;
    }

    match op {
        0x63 => {
            dx_m(i, "movsxd");
            dx_modrm();
            dx_op_gpr(i, dx_reg, v);
            dx_op_rm(i, 4);
        }
        0x68 => {
            dx_m(i, "push");
            dx_op_imm(i, dx_immz(v), 8, DX_IMM_SIGNED);
        }
        0x69, 0x6b => {
            dx_rm_reg(i, "imul", v, true);
            if op == 0x69 { dx_op_imm(i, dx_immz(v), v, DX_IMM_SIGNED); } else { dx_op_imm(i, dx_i8(), v, DX_IMM_SIGNED); }
        }
        0x6a => {
            dx_m(i, "push");
            dx_op_imm(i, dx_i8(), 8, DX_IMM_SIGNED);
        }
        0x6c => { dx_string(i, "ins", true, false); }
        0x6d => { dx_string(i, "ins", false, false); if dx_rexw { dx_m(i, "insd"); } }
        0x6e => { dx_string(i, "outs", true, false); }
        0x6f => { dx_string(i, "outs", false, false); if dx_rexw { dx_m(i, "outsd"); } }
        0x80, 0x81, 0x83 => {
            dx_modrm();
            let alu = dx_reg & 7;
            dx_m(i, dx_alu_names[alu]);
            if op == 0x80 {
                dx_op_rm(i, 1);
                dx_op_alu_imm(i, alu, dx_i8(), 1);
            } else {
                dx_op_rm(i, v);
                if op == 0x81 { dx_op_alu_imm(i, alu, dx_immz(v), v); } else { dx_op_alu_imm(i, alu, dx_i8(), v); }
            }
        }
        0x84 => { dx_rm_reg(i, "test", 1, false); }
        0x85 => { dx_rm_reg(i, "test", v, false); }
        0x86, 0x87 => {
            // register with register is written reg, r/m (as objdump does); with memory, memory first
            var size = v;
            if op == 0x86 { size = 1; }
            dx_m(i, "xchg");
            dx_modrm();
            if dx_mod == 3 {
                dx_op_gpr(i, dx_reg, size);
                dx_op_gpr(i, dx_rm, size);
            } else {
                dx_op_mem(i, size);
                dx_op_gpr(i, dx_reg, size);
            }
        }
        0x88 => { dx_rm_reg(i, "mov", 1, false); }
        0x89 => { dx_rm_reg(i, "mov", v, false); }
        0x8a => { dx_rm_reg(i, "mov", 1, true); }
        0x8b => { dx_rm_reg(i, "mov", v, true); }
        0x8c => {
            dx_m(i, "mov");
            dx_modrm();
            if dx_reg & 7 > 5 { dx_fail = true; }
            dx_op_rm2(i, v, 2);
            dx_op_reg(i, DX_SEG, dx_reg & 7, 0);
        }
        0x8d => {
            dx_m(i, "lea");
            dx_modrm();
            dx_op_gpr(i, dx_reg, v);
            dx_op_mem(i, 0);
        }
        0x8e => {
            dx_m(i, "mov");
            dx_modrm();
            if dx_reg & 7 > 5 { dx_fail = true; }
            dx_op_reg(i, DX_SEG, dx_reg & 7, 0);
            dx_op_rm2(i, 4, 2);
        }
        0x8f => {
            // 8F /0 is pop; any other encoding is an AMD XOP prefix (measured, not decoded, like VEX)
            if dx_pos < dx_avail && dx_code[dx_pos] & 0x1f >= 8 {
                let map = dx_u8() & 0x1f;
                dx_u8();
                dx_u8();
                dx_m(i, "(xop)");
                dx_modrm();
                if map == 8 { dx_u8(); } else if map == 10 { dx_i32(); } else if map != 9 { dx_fail = true; }
                return;
            }
            dx_modrm();
            if dx_reg & 7 != 0 { dx_fail = true; }
            dx_m(i, "pop");
            dx_op_rm(i, dx_stack_size());
        }
        0x90 => {
            if dx_b != 0 {
                dx_m(i, "xchg");
                dx_op_reg(i, DX_GPR, 0, v);
                dx_op_reg(i, DX_GPR, 8, v);
            } else if dx_rep == 0xf3 {
                dx_m(i, "pause");
            } else {
                dx_m(i, "nop");
            }
        }
        0x98 => { if v == 8 { dx_m(i, "cdqe"); } else if v == 2 { dx_m(i, "cbw"); } else { dx_m(i, "cwde"); } }
        0x99 => { if v == 8 { dx_m(i, "cqo"); } else if v == 2 { dx_m(i, "cwd"); } else { dx_m(i, "cdq"); } }
        0x9b => { dx_m(i, "fwait"); }
        0x9c => { if dx_o16 { dx_m(i, "pushf"); } else { dx_m(i, "pushfq"); } }
        0x9d => { if dx_o16 { dx_m(i, "popf"); } else { dx_m(i, "popfq"); } }
        0x9e => { dx_m(i, "sahf"); }
        0x9f => { dx_m(i, "lahf"); }
        0xa0, 0xa1, 0xa2, 0xa3 => {
            // mov between al/eax/rax and an absolute address
            dx_m(i, "mov");
            var size = v;
            if op & 1 == 0 { size = 1; }
            var addr = 0;
            if dx_a32 { addr = dx_i32() & 0xffffffff; } else { addr = dx_i64(); }
            if op < 0xa2 { dx_op_reg(i, DX_GPR, 0, size); }
            let o = dx_new_op(i, DX_MEM);
            o.size = size;
            o.disp = addr;
            o.scale = 1;
            o.seg = dx_seg;
            if op >= 0xa2 { dx_op_reg(i, DX_GPR, 0, size); }
        }
        0xa4 => { dx_string(i, "movs", true, false); }
        0xa5 => { dx_string(i, "movs", false, false); }
        0xa6 => { dx_string(i, "cmps", true, true); }
        0xa7 => { dx_string(i, "cmps", false, true); }
        0xa8 => {
            dx_m(i, "test");
            dx_op_reg(i, DX_GPR, 0, 1);
            dx_op_imm(i, dx_i8(), 1, DX_IMM_UNSIGNED);
        }
        0xa9 => {
            dx_m(i, "test");
            dx_op_reg(i, DX_GPR, 0, v);
            dx_op_imm(i, dx_immz(v), v, DX_IMM_UNSIGNED);
        }
        0xaa => { dx_string(i, "stos", true, false); }
        0xab => { dx_string(i, "stos", false, false); }
        0xac => { dx_string(i, "lods", true, false); }
        0xad => { dx_string(i, "lods", false, false); }
        0xae => { dx_string(i, "scas", true, true); }
        0xaf => { dx_string(i, "scas", false, true); }
        0xc0, 0xc1, 0xd0, 0xd1, 0xd2, 0xd3 => {
            dx_modrm();
            dx_m(i, dx_shift_names[dx_reg & 7]);
            if op & 1 == 0 { dx_op_rm(i, 1); } else { dx_op_rm(i, v); }
            if op < 0xd0 {
                dx_op_imm(i, dx_u8(), 1, DX_IMM_DEC);
            } else if op < 0xd2 {
                dx_op_imm(i, 1, 1, DX_IMM_DEC);
            } else {
                dx_op_reg(i, DX_GPR, 1, 1); // cl
            }
        }
        0xc2 => {
            dx_m(i, "ret");
            dx_op_imm(i, dx_i16() & 0xffff, 2, DX_IMM_UNSIGNED);
            i.flow = DX_FLOW_RET;
        }
        0xc3 => {
            dx_m(i, "ret");
            i.flow = DX_FLOW_RET;
            if dx_rep == 0xf3 { i.pfx = "rep"; }
        }
        0xc6 => {
            dx_modrm();
            if dx_reg & 7 != 0 { dx_fail = true; }
            dx_m(i, "mov");
            dx_op_rm(i, 1);
            dx_op_imm(i, dx_i8(), 1, DX_IMM_UNSIGNED);
        }
        0xc7 => {
            dx_modrm();
            if dx_reg & 7 != 0 { dx_fail = true; }
            dx_m(i, "mov");
            dx_op_rm(i, v);
            dx_op_imm(i, dx_immz(v), v, DX_IMM_SIGNED);
        }
        0xc8 => {
            dx_m(i, "enter");
            dx_op_imm(i, dx_i16() & 0xffff, 2, DX_IMM_UNSIGNED);
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0xc9 => { dx_m(i, "leave"); }
        0xca => {
            dx_m(i, "retf");
            dx_op_imm(i, dx_i16() & 0xffff, 2, DX_IMM_UNSIGNED);
            i.flow = DX_FLOW_RET;
        }
        0xcb => { dx_m(i, "retf"); i.flow = DX_FLOW_RET; }
        0xcc => { dx_m(i, "int3"); }
        0xcd => {
            dx_m(i, "int");
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0xcf => { if dx_rexw { dx_m(i, "iretq"); } else { dx_m(i, "iretd"); } }
        0xd7 => { dx_m(i, "xlatb"); }
        0xe0, 0xe1, 0xe2, 0xe3 => {
            match op {
                0xe0 => { dx_m(i, "loopne"); }
                0xe1 => { dx_m(i, "loope"); }
                0xe2 => { dx_m(i, "loop"); }
                else => { if dx_a32 { dx_m(i, "jecxz"); } else { dx_m(i, "jrcxz"); } }
            }
            dx_op_rel(i, dx_i8(), DX_FLOW_JCC);
        }
        0xe4, 0xe5 => {
            dx_m(i, "in");
            if op == 0xe4 { dx_op_reg(i, DX_GPR, 0, 1); } else if dx_o16 { dx_op_reg(i, DX_GPR, 0, 2); } else { dx_op_reg(i, DX_GPR, 0, 4); }
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
        }
        0xe6, 0xe7 => {
            dx_m(i, "out");
            dx_op_imm(i, dx_u8(), 1, DX_IMM_UNSIGNED);
            if op == 0xe6 { dx_op_reg(i, DX_GPR, 0, 1); } else if dx_o16 { dx_op_reg(i, DX_GPR, 0, 2); } else { dx_op_reg(i, DX_GPR, 0, 4); }
        }
        0xe8 => {
            dx_m(i, "call");
            dx_op_rel(i, dx_i32(), DX_FLOW_CALL);
        }
        0xe9 => {
            dx_m(i, "jmp");
            dx_op_rel(i, dx_i32(), DX_FLOW_JMP);
        }
        0xeb => {
            dx_m(i, "jmp");
            dx_op_rel(i, dx_i8(), DX_FLOW_JMP);
        }
        0xec, 0xed => {
            dx_m(i, "in");
            if op == 0xec { dx_op_reg(i, DX_GPR, 0, 1); } else if dx_o16 { dx_op_reg(i, DX_GPR, 0, 2); } else { dx_op_reg(i, DX_GPR, 0, 4); }
            dx_op_reg(i, DX_GPR, 2, 2);
        }
        0xee, 0xef => {
            dx_m(i, "out");
            dx_op_reg(i, DX_GPR, 2, 2);
            if op == 0xee { dx_op_reg(i, DX_GPR, 0, 1); } else if dx_o16 { dx_op_reg(i, DX_GPR, 0, 2); } else { dx_op_reg(i, DX_GPR, 0, 4); }
        }
        0xf1 => { dx_m(i, "int1"); }
        0xf4 => { dx_m(i, "hlt"); }
        0xf5 => { dx_m(i, "cmc"); }
        0xf6, 0xf7 => {
            dx_modrm();
            let r = dx_reg & 7;
            var size = v;
            if op == 0xf6 { size = 1; }
            dx_m(i, dx_grp3_names[r]);
            dx_op_rm(i, size);
            if r < 2 {
                if size == 1 { dx_op_imm(i, dx_i8(), 1, DX_IMM_UNSIGNED); } else { dx_op_imm(i, dx_immz(size), size, DX_IMM_UNSIGNED); }
            }
        }
        0xf8 => { dx_m(i, "clc"); }
        0xf9 => { dx_m(i, "stc"); }
        0xfa => { dx_m(i, "cli"); }
        0xfb => { dx_m(i, "sti"); }
        0xfc => { dx_m(i, "cld"); }
        0xfd => { dx_m(i, "std"); }
        0xfe => {
            dx_modrm();
            match dx_reg & 7 {
                0 => { dx_m(i, "inc"); }
                1 => { dx_m(i, "dec"); }
                else => { dx_fail = true; }
            }
            dx_op_rm(i, 1);
        }
        0xff => {
            dx_modrm();
            match dx_reg & 7 {
                0 => { dx_m(i, "inc"); dx_op_rm(i, v); }
                1 => { dx_m(i, "dec"); dx_op_rm(i, v); }
                2 => { dx_m(i, "call"); dx_op_rm(i, 8); i.flow = DX_FLOW_CALL; }
                3 => { dx_m(i, "call"); dx_op_mem(i, 0); i.flow = DX_FLOW_CALL; }
                4 => { dx_m(i, "jmp"); dx_op_rm(i, 8); i.flow = DX_FLOW_JMP; }
                5 => { dx_m(i, "jmp"); dx_op_mem(i, 0); i.flow = DX_FLOW_JMP; }
                6 => { dx_m(i, "push"); dx_op_rm(i, dx_stack_size()); }
                else => { dx_fail = true; }
            }
        }
        else => { dx_fail = true; } // opcodes that do not exist in 64-bit mode
    }
}

// ---------------------------------------------------------------- entry point

// Decode the instruction at `code` (at most `avail` bytes may be read), which
// sits at address `addr`. Always produces an instruction of at least one
// byte: undecodable input gives `bad` set and a length of 1.
fn dx_decode(code: *u8, avail: i64, addr: u64, i: *DisInsn) {
    mem_fill(i as *u8, 0, sizeof(DisInsn));
    i.addr = addr;
    dx_code = code;
    dx_avail = avail;
    if dx_avail > 15 { dx_avail = 15; } // no instruction is longer
    dx_pos = 0;
    dx_fail = false;
    dx_addr = addr;
    dx_rex = 0;
    dx_o16 = false;
    dx_a32 = false;
    dx_rep = 0;
    dx_lock = false;
    dx_seg = -1;

    var op = 0;
    loop {
        op = dx_u8();
        if dx_fail { break; }
        var is_prefix = true;
        match op {
            0x66 => { dx_o16 = true; }
            0x67 => { dx_a32 = true; }
            0xf0 => { dx_lock = true; }
            0xf2, 0xf3 => { dx_rep = op; }
            0x26 => { dx_seg = 0; }
            0x2e => { dx_seg = 1; }
            0x36 => { dx_seg = 2; }
            0x3e => { dx_seg = 3; }
            0x64 => { dx_seg = 4; }
            0x65 => { dx_seg = 5; }
            else => { is_prefix = false; }
        }
        if is_prefix {
            dx_rex = 0; // a REX prefix only counts directly before the opcode
            continue;
        }
        if op >= 0x40 && op <= 0x4f {
            dx_rex = op;
            continue;
        }
        break;
    }
    dx_rexw = dx_rex & 8 != 0;
    dx_r = (dx_rex & 4) << 1;
    dx_x = (dx_rex & 2) << 2;
    dx_b = (dx_rex & 1) << 3;

    if !dx_fail { dx_one(i, op); }
    if dx_fail || i.mlen == 0 {
        mem_fill(i as *u8, 0, sizeof(DisInsn));
        i.addr = addr;
        i.bad = true;
        i.len = 1;
        dx_m(i, "(bad)");
        return;
    }
    i.len = dx_pos;
    if dx_lock { i.pfx = "lock"; }
    for k in 0..i.nops {
        let o = &i.ops[k];
        if o.kind == DX_MEM && o.base == DX_RIP {
            i.rip_ref = true;
            i.rip_addr = addr + (dx_pos + o.disp) as u64;
            i.rip_size = o.size;
        }
    }
}
