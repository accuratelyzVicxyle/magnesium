// Branchy integer code: a register-machine interpreter dispatching on opcodes with `match`.
// The interpreted program counts primes below LIMIT by trial division.
const LIMIT = 400_000;

const OP_HALT = 0;
const OP_LOADI = 1; // r[a] = b
const OP_MOV = 2;   // r[a] = r[b]
const OP_ADD = 3;   // r[a] = r[b] + r[c]
const OP_SUB = 4;
const OP_MUL = 5;
const OP_MOD = 6;
const OP_ADDI = 7;  // r[a] = r[b] + c
const OP_AND = 8;
const OP_XOR = 9;
const OP_SHL = 10;
const OP_SHR = 11;
const OP_JMP = 12;  // pc = a
const OP_JLT = 13;  // if r[a] < r[b] goto c
const OP_JGE = 14;
const OP_JEQ = 15;
const OP_JNE = 16;
const OP_JGT = 17;

var code: [256]i64;
var ncode: i64;

fn emit(op: i64, a: i64, b: i64, c: i64) i64 {
    let at = ncode;
    code[at * 4] = op;
    code[at * 4 + 1] = a;
    code[at * 4 + 2] = b;
    code[at * 4 + 3] = c;
    ncode += 1;
    return at;
}

fn run(regs: *i64) i64 {
    var pc = 0;
    var steps = 0;
    loop {
        let ins = &code[pc * 4];
        let a = ins[1];
        let b = ins[2];
        let c = ins[3];
        pc += 1;
        steps += 1;
        match ins[0] {
            OP_HALT => { return steps; }
            OP_LOADI => { regs[a] = b; }
            OP_MOV => { regs[a] = regs[b]; }
            OP_ADD => { regs[a] = regs[b] + regs[c]; }
            OP_SUB => { regs[a] = regs[b] - regs[c]; }
            OP_MUL => { regs[a] = regs[b] * regs[c]; }
            OP_MOD => { regs[a] = regs[b] % regs[c]; }
            OP_ADDI => { regs[a] = regs[b] + c; }
            OP_AND => { regs[a] = regs[b] & regs[c]; }
            OP_XOR => { regs[a] = regs[b] ^ regs[c]; }
            OP_SHL => { regs[a] = regs[b] << (regs[c] & 63); }
            OP_SHR => { regs[a] = regs[b] >> (regs[c] & 63); }
            OP_JMP => { pc = a; }
            OP_JLT => { if regs[a] < regs[b] { pc = c; } }
            OP_JGE => { if regs[a] >= regs[b] { pc = c; } }
            OP_JEQ => { if regs[a] == regs[b] { pc = c; } }
            OP_JNE => { if regs[a] != regs[b] { pc = c; } }
            OP_JGT => { if regs[a] > regs[b] { pc = c; } }
            else => { panic("bad opcode"); }
        }
    }
}

fn main() {
    // r0 = n, r1 = count, r2 = d, r3 = scratch, r4 = LIMIT, r5 = 0, r6 = checksum, r7 = 1
    emit(OP_LOADI, 0, 2, 0);
    emit(OP_LOADI, 1, 0, 0);
    emit(OP_LOADI, 4, LIMIT, 0);
    emit(OP_LOADI, 5, 0, 0);
    emit(OP_LOADI, 6, 0, 0);
    emit(OP_LOADI, 7, 1, 0);
    let loop_n = emit(OP_JGE, 0, 4, 0);      // -> end (patched)
    emit(OP_LOADI, 2, 2, 0);
    let loop_d = emit(OP_MUL, 3, 2, 2);
    let to_prime = emit(OP_JGT, 3, 0, 0);    // -> prime (patched)
    emit(OP_MOD, 3, 0, 2);
    let to_next = emit(OP_JEQ, 3, 5, 0);     // -> next (patched)
    emit(OP_ADDI, 2, 2, 1);
    emit(OP_JMP, loop_d, 0, 0);
    let prime = emit(OP_ADDI, 1, 1, 1);
    emit(OP_SHL, 3, 6, 7);
    emit(OP_XOR, 6, 3, 0);
    emit(OP_AND, 6, 6, 4);
    let next = emit(OP_ADDI, 0, 0, 1);
    emit(OP_JMP, loop_n, 0, 0);
    let end = emit(OP_HALT, 0, 0, 0);
    code[loop_n * 4 + 3] = end;
    code[to_prime * 4 + 3] = prime;
    code[to_next * 4 + 3] = next;

    var regs: [8]i64;
    let steps = run(&regs);
    println(regs[1], " ", regs[6], " ", steps);
}
