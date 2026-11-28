#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define LIMIT 400000

enum { OP_HALT, OP_LOADI, OP_MOV, OP_ADD, OP_SUB, OP_MUL, OP_MOD, OP_ADDI, OP_AND, OP_XOR, OP_SHL, OP_SHR,
       OP_JMP, OP_JLT, OP_JGE, OP_JEQ, OP_JNE, OP_JGT };

static int64_t code[256];
static int64_t ncode;

static int64_t emit(int64_t op, int64_t a, int64_t b, int64_t c) {
    int64_t at = ncode;
    code[at * 4] = op;
    code[at * 4 + 1] = a;
    code[at * 4 + 2] = b;
    code[at * 4 + 3] = c;
    ncode++;
    return at;
}

static int64_t run(int64_t *regs) {
    int64_t pc = 0, steps = 0;
    for (;;) {
        const int64_t *ins = &code[pc * 4];
        int64_t a = ins[1], b = ins[2], c = ins[3];
        pc++;
        steps++;
        switch (ins[0]) {
        case OP_HALT: return steps;
        case OP_LOADI: regs[a] = b; break;
        case OP_MOV: regs[a] = regs[b]; break;
        case OP_ADD: regs[a] = regs[b] + regs[c]; break;
        case OP_SUB: regs[a] = regs[b] - regs[c]; break;
        case OP_MUL: regs[a] = regs[b] * regs[c]; break;
        case OP_MOD: regs[a] = regs[b] % regs[c]; break;
        case OP_ADDI: regs[a] = regs[b] + c; break;
        case OP_AND: regs[a] = regs[b] & regs[c]; break;
        case OP_XOR: regs[a] = regs[b] ^ regs[c]; break;
        case OP_SHL: regs[a] = (int64_t)((uint64_t)regs[b] << (regs[c] & 63)); break;
        case OP_SHR: regs[a] = regs[b] >> (regs[c] & 63); break;
        case OP_JMP: pc = a; break;
        case OP_JLT: if (regs[a] < regs[b]) pc = c; break;
        case OP_JGE: if (regs[a] >= regs[b]) pc = c; break;
        case OP_JEQ: if (regs[a] == regs[b]) pc = c; break;
        case OP_JNE: if (regs[a] != regs[b]) pc = c; break;
        case OP_JGT: if (regs[a] > regs[b]) pc = c; break;
        default: abort();
        }
    }
}

int main(void) {
    emit(OP_LOADI, 0, 2, 0);
    emit(OP_LOADI, 1, 0, 0);
    emit(OP_LOADI, 4, LIMIT, 0);
    emit(OP_LOADI, 5, 0, 0);
    emit(OP_LOADI, 6, 0, 0);
    emit(OP_LOADI, 7, 1, 0);
    int64_t loop_n = emit(OP_JGE, 0, 4, 0);
    emit(OP_LOADI, 2, 2, 0);
    int64_t loop_d = emit(OP_MUL, 3, 2, 2);
    int64_t to_prime = emit(OP_JGT, 3, 0, 0);
    emit(OP_MOD, 3, 0, 2);
    int64_t to_next = emit(OP_JEQ, 3, 5, 0);
    emit(OP_ADDI, 2, 2, 1);
    emit(OP_JMP, loop_d, 0, 0);
    int64_t prime = emit(OP_ADDI, 1, 1, 1);
    emit(OP_SHL, 3, 6, 7);
    emit(OP_XOR, 6, 3, 0);
    emit(OP_AND, 6, 6, 4);
    int64_t next = emit(OP_ADDI, 0, 0, 1);
    emit(OP_JMP, loop_n, 0, 0);
    int64_t end = emit(OP_HALT, 0, 0, 0);
    code[loop_n * 4 + 3] = end;
    code[to_prime * 4 + 3] = prime;
    code[to_next * 4 + 3] = next;

    int64_t regs[8] = {0};
    int64_t steps = run(regs);
    printf("%lld %lld %lld\n", (long long)regs[1], (long long)regs[6], (long long)steps);
    return 0;
}
