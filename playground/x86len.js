// Magnesium playground - x86-64 instruction lengths.
//
// The compiler's listing has one line per instruction but no addresses; walking the
// machine code with this length decoder gives every listing line its bytes. It knows
// the general instruction format (prefixes, REX, opcode maps, ModRM/SIB, displacement,
// immediate), not instruction meanings. playground/test checks that the lengths add up
// exactly for every program in examples/ and tests/cases/.

// one-byte opcodes: does it have a ModRM byte, and what immediate follows
// immediate kinds: 0 none, 1 imm8, 2 imm16, 3 imm16/32 (by operand size), 4 imm16/32/64 (mov r, imm),
// 5 imm16+imm8 (enter), 6 moffs (address size), 7 rel32
const ONE = new Array(256);
function set(list, modrm, imm) {
    for (const op of list) ONE[op] = [modrm, imm];
}
function range(a, b) {
    const r = [];
    for (let i = a; i <= b; i++) r.push(i);
    return r;
}
// ALU blocks: op r/m,r  op r,r/m (ModRM); op al,imm8; op eax,imm32
for (let base = 0x00; base <= 0x38; base += 8) {
    set(range(base, base + 3), 1, 0);
    set([base + 4], 0, 1);
    set([base + 5], 0, 3);
}
set(range(0x50, 0x5f), 0, 0); // push/pop r
set([0x63], 1, 0); // movsxd
set([0x68], 0, 3);
set([0x69], 1, 3);
set([0x6a], 0, 1);
set([0x6b], 1, 1);
set(range(0x6c, 0x6f), 0, 0);
set(range(0x70, 0x7f), 0, 1); // jcc rel8
set([0x80, 0x82, 0x83], 1, 1);
set([0x81], 1, 3);
set(range(0x84, 0x8f), 1, 0);
set(range(0x90, 0x9f), 0, 0);
set(range(0xa0, 0xa3), 0, 6);
set(range(0xa4, 0xa7), 0, 0);
set([0xa8], 0, 1);
set([0xa9], 0, 3);
set(range(0xaa, 0xaf), 0, 0);
set(range(0xb0, 0xb7), 0, 1);
set(range(0xb8, 0xbf), 0, 4);
set([0xc0, 0xc1], 1, 1);
set([0xc2, 0xca], 0, 2);
set([0xc3, 0xc9, 0xcb, 0xcc, 0xce, 0xcf], 0, 0);
set([0xc6], 1, 1);
set([0xc7], 1, 3);
set([0xc8], 0, 5);
set([0xcd], 0, 1);
set(range(0xd0, 0xd3), 1, 0);
set([0xd7], 0, 0);
set(range(0xd8, 0xdf), 1, 0); // x87
set(range(0xe0, 0xe7), 0, 1);
set([0xe8, 0xe9], 0, 7);
set([0xeb], 0, 1);
set(range(0xec, 0xef), 0, 0);
set([0xf1, 0xf4, 0xf5], 0, 0);
set([0xf6, 0xf7], 1, -1); // test r/m, imm has an immediate; the others (not, neg, mul, div...) do not
set(range(0xf8, 0xfd), 0, 0);
set([0xfe, 0xff], 1, 0);

// two-byte opcodes (0F xx): most have ModRM and no immediate
const TWO_NO_MODRM = new Set([0x05, 0x06, 0x07, 0x08, 0x09, 0x0b, 0x0e, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x37,
    0x77, 0xa0, 0xa1, 0xa2, 0xa8, 0xa9, 0xaa, ...range(0xc8, 0xcf)]);
const TWO_IMM8 = new Set([0x70, 0x71, 0x72, 0x73, 0xa4, 0xac, 0xba, 0xc2, 0xc4, 0xc5, 0xc6]);

const LEGACY = new Set([0x66, 0x67, 0xf0, 0xf2, 0xf3, 0x2e, 0x36, 0x3e, 0x26, 0x64, 0x65]);

// Length in bytes of the instruction at code[at], or 0 if it cannot be decoded.
export function insnLength(code, at) {
    let p = at, opsize = 4, addr32 = false, rexW = false;
    const end = Math.min(code.length, at + 15);
    while (p < end && LEGACY.has(code[p])) {
        if (code[p] === 0x66) opsize = 2;
        if (code[p] === 0x67) addr32 = true;
        p++;
    }
    if (p < end && (code[p] & 0xf0) === 0x40) {
        rexW = (code[p] & 8) !== 0;
        p++;
    }
    if (p >= end) return 0;
    let modrm, imm;
    const op = code[p++];
    if (op === 0x0f) {
        if (p >= end) return 0;
        const op2 = code[p++];
        if (op2 === 0x38) {
            p++;
            modrm = 1, imm = 0;
        } else if (op2 === 0x3a) {
            p++;
            modrm = 1, imm = 1;
        } else if (op2 >= 0x80 && op2 <= 0x8f) {
            modrm = 0, imm = 7; // jcc rel32
        } else {
            modrm = TWO_NO_MODRM.has(op2) ? 0 : 1;
            imm = TWO_IMM8.has(op2) ? 1 : 0;
        }
    } else {
        const e = ONE[op];
        if (!e) return 0;
        [modrm, imm] = e;
        if (imm === -1) imm = p < end && ((code[p] >> 3) & 7) <= 1 ? (op === 0xf6 ? 1 : 3) : 0;
    }
    if (modrm) {
        if (p >= end) return 0;
        const m = code[p++], mod = m >> 6, rm = m & 7;
        if (mod !== 3) {
            if (rm === 4) {
                if (p >= end) return 0;
                const sib = code[p++];
                if (mod === 0 && (sib & 7) === 5) p += 4;
            } else if (mod === 0 && rm === 5) p += 4; // rip-relative
            if (mod === 1) p += 1;
            else if (mod === 2) p += 4;
        }
    }
    switch (imm) {
        case 1: p += 1; break;
        case 2: p += 2; break;
        case 3: p += opsize === 2 ? 2 : 4; break;
        case 4: p += rexW ? 8 : opsize === 2 ? 2 : 4; break;
        case 5: p += 3; break;
        case 6: p += addr32 ? 4 : 8; break;
        case 7: p += 4; break;
    }
    return p > code.length ? 0 : p - at;
}
