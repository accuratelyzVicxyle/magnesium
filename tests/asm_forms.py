#!/usr/bin/env python3
"""Generate the inline-assembly forms for tests/check_asm_forms.sh and compare the results.

  asm_forms.py gen x86_64|aarch64 FILE        write the test lines (blocks separated by empty lines)
  asm_forms.py cmp OURS.bin THEIRS.bin MAP IN  compare, naming the input line of a difference

Every instruction form the inline assemblers accept appears with many register, size, memory
and immediate combinations. The checks: the compiler's listing of these lines and the lines
themselves, both assembled by the reference assembler (NASM / clang), give exactly the bytes the
compiler produced.
"""
import random
import sys

R64 = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]
R32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi", "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d"]
R16 = ["ax", "cx", "dx", "bx", "sp", "bp", "si", "di", "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w"]
R8 = ["al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil", "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b"]
REGS = {1: R8, 2: R16, 4: R32, 8: R64}
SIZEW = {1: "byte", 2: "word", 4: "dword", 8: "qword"}
XMM = ["xmm%d" % i for i in range(16)]


def disp(prefix, d):
    return "%s%s%d]" % (prefix, "+" if d >= 0 else "-", abs(d)) if d else prefix + "]"


def x86_mems(rnd, n):
    """Memory operands: every base, index, scale and displacement size, including the special
    cases (rsp/r12 base, rbp/r13 base without displacement, no base)."""
    out = []
    for b in R64:
        out.append("[%s]" % b)
        out.append(disp("[%s" % b, rnd.choice([1, 8, 127, -128, -1])))
        out.append(disp("[%s" % b, rnd.choice([128, 4096, -129, 0x7fffffff, -0x80000000])))
    for i in R64:
        if i == "rsp":
            continue
        b = rnd.choice(R64)
        s = rnd.choice([1, 2, 4, 8])
        out.append("[%s+%s*%d]" % (b, i, s))
        out.append(disp("[%s+%s*%d" % (b, i, s), rnd.choice([1, -5, 300, -70000])))
        out.append(disp("[%s*%d" % (i, rnd.choice([4, 8])), rnd.choice([0, 16, -8, 100000])))
        out.append("[%s*2]" % i)
        out.append("[%s+%s]" % (b, i))
    out.append("[rbp+rbx]")
    out.append("[r13+rax*1]")
    out.append("[rax+rsp]")
    out.append("[rsp+rax+8]")
    rnd.shuffle(out)
    return out[:n] if n else out


def x86_imm(rnd, size):
    lim = {1: [0, 1, 127, -128, 255, -1, 100], 2: [0, 1, 127, 128, -129, 0x7fff, -0x8000, 0xffff, 1000],
           4: [0, 1, 127, 128, -128, -129, 0x7fffffff, -0x80000000, 0xffffffff, 100000],
           8: [0, 1, 127, 128, -128, -129, 0x7fffffff, -0x80000000, 4096]}[size]
    return rnd.choice(lim)


def gen_x86(out):
    rnd = random.Random(20261203)
    L = []
    mems = x86_mems(rnd, 0)

    def m():
        return rnd.choice(mems)

    alu = ["add", "or", "adc", "sbb", "and", "sub", "xor", "cmp"]
    for op in alu + ["test", "mov"]:
        for size in (1, 2, 4, 8):
            regs = REGS[size]
            for i in range(16):
                a, b = regs[i], regs[rnd.randrange(16)]
                L.append("%s %s, %s" % (op, a, b))
                L.append("%s %s, %s" % (op, m(), b))
                if op != "test":
                    L.append("%s %s, %s" % (op, a, m()))
                else:
                    L.append("%s %s, %s" % (op, a, m()))
                L.append("%s %s, %d" % (op, a, x86_imm(rnd, size)))
                L.append("%s %s %s, %d" % (op, SIZEW[size], m(), x86_imm(rnd, size)))
            edge = {1: [0, 1, 127, -128, 255], 2: [0, 1, 127, 128, -128, -129, 0x7fff, -0x8000, 0xffff],
                    4: [0, 1, 127, 128, -128, -129, 0x7fffffff, -0x80000000, 0xffffffff],
                    8: [0, 1, 127, 128, -128, -129, 0x7fffffff, -0x80000000]}[size]
            for v in edge:
                L.append("%s %s, %d" % (op, regs[0], v))
                L.append("%s %s, %d" % (op, regs[rnd.randrange(16)], v))
    for r in R64:
        for v in [0, 1, -1, 0x7fffffff, 0x80000000, 0xffffffff, -0x80000000, 0x100000000, -0x80000001,
                  0x7fffffffffffffff, -0x8000000000000000, 0x123456789abcdef]:
            L.append("mov %s, %d" % (r, v))
        L.append("mov %s, 0x%x" % (r, 0xfedcba9876543210))
    for r in R8 + R16 + R32:
        L.append("mov %s, %d" % (r, 1))
    for d in (2, 4, 8):
        for s in (1, 2):
            if s >= d:
                continue
            for i in range(16):
                for op in ("movzx", "movsx"):
                    L.append("%s %s, %s" % (op, REGS[d][i], REGS[s][rnd.randrange(16)]))
                    L.append("%s %s, %s %s" % (op, REGS[d][i], SIZEW[s], m()))
    for i in range(16):
        L.append("movsxd %s, %s" % (R64[i], R32[rnd.randrange(16)]))
        L.append("movsxd %s, dword %s" % (R64[i], m()))
        for size in (2, 4, 8):
            L.append("lea %s, %s" % (REGS[size][i], m()))
    for size in (1, 2, 4, 8):
        regs = REGS[size]
        for i in range(16):
            L.append("xchg %s, %s" % (regs[i], regs[rnd.randrange(16)]))
            L.append("xchg %s, %s" % (regs[0], regs[i]))
            L.append("xchg %s, %s" % (regs[i], regs[0]))
            L.append("xchg %s, %s" % (m(), regs[i]))
            L.append("xchg %s, %s" % (regs[i], m()))
    for i in range(16):
        L.append("push %s" % R64[i])
        L.append("pop %s" % R64[i])
        L.append("push %s" % R16[i])
        L.append("pop %s" % R16[i])
    for v in (0, 1, 127, -128, 128, -129, 0x7fffffff, -0x80000000):
        L.append("push %d" % v)
    L.append("push qword %s" % m())
    L.append("pop qword %s" % m())
    for op in ("inc", "dec", "not", "neg", "mul", "imul", "div", "idiv"):
        for size in (1, 2, 4, 8):
            for i in range(16):
                L.append("%s %s" % (op, REGS[size][i]))
            L.append("%s %s %s" % (op, SIZEW[size], m()))
    for size in (2, 4, 8):
        for i in range(16):
            L.append("imul %s, %s" % (REGS[size][i], REGS[size][rnd.randrange(16)]))
            L.append("imul %s, %s" % (REGS[size][i], m()))
            L.append("imul %s, %s, %d" % (REGS[size][i], REGS[size][rnd.randrange(16)], rnd.choice([0, 1, 127, -128, 128, 1000, -1000])))
            L.append("imul %s, %s, %d" % (REGS[size][i], m(), rnd.choice([3, -3, 300])))
    for op in ("rol", "ror", "rcl", "rcr", "shl", "sal", "shr", "sar"):
        for size in (1, 2, 4, 8):
            for i in range(16):
                r = REGS[size][i]
                L.append("%s %s, 1" % (op, r))
                L.append("%s %s, %d" % (op, r, rnd.choice([0, 2, 7, 31, 63])))
                L.append("%s %s, cl" % (op, r))
            L.append("%s %s %s, 1" % (op, SIZEW[size], m()))
            L.append("%s %s %s, 5" % (op, SIZEW[size], m()))
            L.append("%s %s %s, cl" % (op, SIZEW[size], m()))
    for op in ("shld", "shrd"):
        for size in (2, 4, 8):
            for i in range(16):
                a, b = REGS[size][i], REGS[size][rnd.randrange(16)]
                L.append("%s %s, %s, %d" % (op, a, b, rnd.choice([1, 7, 31])))
                L.append("%s %s, %s, cl" % (op, a, b))
                L.append("%s %s, %s, 3" % (op, m(), b))
    for op in ("popcnt", "lzcnt", "tzcnt", "bsf", "bsr"):
        for size in (2, 4, 8):
            for i in range(16):
                L.append("%s %s, %s" % (op, REGS[size][i], REGS[size][rnd.randrange(16)]))
                L.append("%s %s, %s" % (op, REGS[size][i], m()))
    for op in ("bt", "bts", "btr", "btc"):
        for size in (2, 4, 8):
            for i in range(16):
                L.append("%s %s, %s" % (op, REGS[size][i], REGS[size][rnd.randrange(16)]))
                L.append("%s %s, %d" % (op, REGS[size][i], rnd.choice([0, 5, 31, 63])))
            L.append("%s %s, %s" % (op, m(), REGS[size][rnd.randrange(16)]))
            L.append("%s %s %s, 9" % (op, SIZEW[size], m()))
    for op in ("xadd", "cmpxchg"):
        for size in (1, 2, 4, 8):
            for i in range(16):
                L.append("%s %s, %s" % (op, REGS[size][rnd.randrange(16)], REGS[size][i]))
                L.append("%s %s, %s" % (op, m(), REGS[size][i]))
                L.append("lock %s %s, %s" % (op, m(), REGS[size][i]))
    for op in alu[:-1]:
        for size in (1, 2, 4, 8):
            L.append("lock %s %s, %s" % (op, m(), REGS[size][rnd.randrange(16)]))
            L.append("lock %s %s %s, %d" % (op, SIZEW[size], m(), x86_imm(rnd, size)))
    for op in ("inc", "dec", "not", "neg"):
        for size in (1, 2, 4, 8):
            L.append("lock %s %s %s" % (op, SIZEW[size], m()))
    for op in ("bts", "btr", "btc"):
        L.append("lock %s %s, %s" % (op, m(), R64[rnd.randrange(16)]))
        L.append("lock %s qword %s, 5" % (op, m()))
    L.append("lock xchg %s, rax" % m())
    for i in range(4):
        L.append("cmpxchg8b %s" % m())
        L.append("cmpxchg16b %s" % m())
        L.append("lock cmpxchg8b %s" % m())
        L.append("lock cmpxchg16b oword %s" % m())
        L.append("cmpxchg8b qword %s" % m())
    cc = ["o", "no", "b", "c", "nae", "ae", "nb", "nc", "e", "z", "ne", "nz", "be", "na", "a", "nbe", "s", "ns", "p",
          "pe", "np", "po", "l", "nge", "ge", "nl", "le", "ng", "g", "nle"]
    for c in cc:
        for size in (2, 4, 8):
            L.append("cmov%s %s, %s" % (c, REGS[size][rnd.randrange(16)], REGS[size][rnd.randrange(16)]))
            L.append("cmov%s %s, %s" % (c, REGS[size][rnd.randrange(16)], m()))
        L.append("set%s %s" % (c, R8[rnd.randrange(16)]))
        L.append("set%s byte %s" % (c, m()))
    for i in range(16):
        L.append("bswap %s" % R32[i])
        L.append("bswap %s" % R64[i])
    for f in ("syscall", "rdtsc", "rdtscp", "rdpmc", "cpuid", "pause", "mfence", "lfence", "sfence", "int3", "ud2",
              "hlt", "cld", "std", "cbw", "cwde", "cdqe", "cwd", "cdq", "cqo", "clc", "stc", "cmc", "nop"):
        L.append(f)
    for size in (2, 4):
        for i in range(8):
            L.append("nop %s" % REGS[size][rnd.randrange(16)])
        L.append("nop %s %s" % (SIZEW[size], m()))
    for v in (0, 3, 0x80, 255):
        L.append("int %d" % v)
    for op in ("rdrand", "rdseed"):
        for size in (2, 4, 8):
            for i in range(16):
                L.append("%s %s" % (op, REGS[size][i]))
    for op in ("clflush", "prefetchnta", "prefetcht0", "prefetcht1", "prefetcht2"):
        L.append("%s byte %s" % (op, m()))
        L.append("%s %s" % (op, m()))
    for s in ("movsb", "movsw", "movsd", "movsq", "stosb", "stosw", "stosd", "stosq", "lodsb", "lodsw", "lodsd",
              "lodsq", "scasb", "scasw", "scasd", "scasq", "cmpsb", "cmpsw", "cmpsd", "cmpsq"):
        L.append(s)
        L.append("rep " + s)
        if s[:4] in ("scas", "cmps"):
            L.append("repe " + s)
            L.append("repne " + s)
            L.append("repz " + s)
            L.append("repnz " + s)
    sse = ["addss", "addsd", "subss", "subsd", "mulss", "mulsd", "divss", "divsd", "sqrtss", "sqrtsd", "minss", "minsd",
           "maxss", "maxsd", "ucomiss", "ucomisd", "comiss", "comisd", "cvtss2sd", "cvtsd2ss", "xorps", "xorpd", "andps",
           "andpd", "andnps", "orps", "orpd", "pxor", "pand", "pandn", "por", "paddb", "paddw", "paddd", "paddq",
           "psubb", "psubw", "psubd", "psubq", "pcmpeqb", "pcmpeqw", "pcmpeqd",
           "movss", "movsd", "movaps", "movups", "movdqa", "movdqu", "movapd", "movupd"]
    for op in sse:
        for i in range(16):
            L.append("%s %s, %s" % (op, XMM[i], XMM[rnd.randrange(16)]))
            L.append("%s %s, %s" % (op, XMM[i], m()))
        if op in ("movss", "movsd", "movaps", "movups", "movdqa", "movdqu", "movapd", "movupd"):
            for i in range(16):
                L.append("%s %s, %s" % (op, m(), XMM[i]))
    for i in range(16):
        L.append("movd %s, %s" % (XMM[i], R32[rnd.randrange(16)]))
        L.append("movd %s, %s" % (R32[rnd.randrange(16)], XMM[i]))
        L.append("movd %s, %s" % (XMM[i], m()))
        L.append("movd %s, %s" % (m(), XMM[i]))
        L.append("movq %s, %s" % (XMM[i], R64[rnd.randrange(16)]))
        L.append("movq %s, %s" % (R64[rnd.randrange(16)], XMM[i]))
        L.append("movq %s, %s" % (XMM[i], XMM[rnd.randrange(16)]))
        L.append("movq %s, %s" % (XMM[i], m()))
        L.append("movq %s, %s" % (m(), XMM[i]))
        for op in ("cvtsi2ss", "cvtsi2sd"):
            L.append("%s %s, %s" % (op, XMM[i], R32[rnd.randrange(16)]))
            L.append("%s %s, %s" % (op, XMM[i], R64[rnd.randrange(16)]))
            L.append("%s %s, dword %s" % (op, XMM[i], m()))
            L.append("%s %s, qword %s" % (op, XMM[i], m()))
        for op in ("cvttss2si", "cvttsd2si", "cvtss2si", "cvtsd2si"):
            L.append("%s %s, %s" % (op, R32[rnd.randrange(16)], XMM[i]))
            L.append("%s %s, %s" % (op, R64[rnd.randrange(16)], XMM[i]))
            L.append("%s %s, %s" % (op, R64[rnd.randrange(16)], m()))
        L.append("pmovmskb %s, %s" % (R32[rnd.randrange(16)], XMM[i]))
        L.append("crc32 %s, %s" % (R32[i], R8[rnd.randrange(16)]))
        L.append("crc32 %s, %s" % (R32[i], R16[rnd.randrange(16)]))
        L.append("crc32 %s, %s" % (R32[i], R32[rnd.randrange(16)]))
        L.append("crc32 %s, %s" % (R64[i], R8[rnd.randrange(16)]))
        L.append("crc32 %s, %s" % (R64[i], R64[rnd.randrange(16)]))
        L.append("crc32 %s, byte %s" % (R32[i], m()))
        L.append("crc32 %s, word %s" % (R32[i], m()))
        L.append("crc32 %s, dword %s" % (R32[i], m()))
        L.append("crc32 %s, qword %s" % (R64[i], m()))
    # spelling variations: upper case, spaces, comments
    L.append("MOV RAX, [RBX + RCX*4 + 16]")
    L.append("add   rax ,  rbx   ; a comment")
    L.append("lea rax, [ 8 + rbx ]")
    L.append("lea rax, [4*rcx + rbx]")
    L.append("lea rax, [rbx - 8]")
    L.append("mov eax, 0x7fffffff")
    L.append("mov eax, 0b1010")
    L.append("mov eax, 1_000")
    out.write("\n".join(L) + "\n")
    # jumps and labels: listing check only (NASM picks short forward jumps itself)
    out.write("\n")
    J = ["top:", "nop"]
    for c in cc:
        J.append("j%s top" % c)
        J.append("j%s fwd" % c)
    J.append("jmp top")
    J.append("jmp fwd")
    J += ["nop"] * 3
    J.append("fwd:")
    J.append("jmp short fwd")
    J.append("jmp near top")
    out.write("\n" + "\n".join(J) + "\n")


def a64_bitmask(v, bits):
    """Is v a logical immediate for a `bits`-bit operation (a repeated, rotated run of ones)?"""
    v &= (1 << bits) - 1
    if v == 0 or v == (1 << bits) - 1:
        return False
    size = bits
    while size > 2:
        half = size // 2
        if (v & ((1 << half) - 1)) != ((v >> half) & ((1 << half) - 1)):
            break
        size = half
    e = v & ((1 << size) - 1)
    ones = bin(e).count("1")
    pat = (1 << ones) - 1
    for r in range(size):
        if ((pat >> r) | (pat << (size - r))) & ((1 << size) - 1) == e:
            return True
    return False


def a64_mov_ok(v, bits):
    m = (1 << bits) - 1
    v &= m
    for sh in range(0, bits, 16):
        if v & ~(0xffff << sh) & m == 0 or (~v & m) & ~(0xffff << sh) == 0:
            return True
    return a64_bitmask(v, bits)


def gen_a64(out):
    rnd = random.Random(20261204)
    L = []

    def X(i=None):
        return "x%d" % (rnd.randrange(31) if i is None else i)

    def W(i=None):
        return "w%d" % (rnd.randrange(31) if i is None else i)

    def R(sz, i=None):
        return X(i) if sz == 8 else W(i)

    def V(i=None):
        return rnd.randrange(32) if i is None else i

    conds = ["eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "cs", "cc"]
    # moves
    for sz in (4, 8):
        bits = sz * 8
        vals = [0, 1, 0xffff, 0x10000, 0xffff0000, -1, -2, 0x12340000, 0x5555, 0xff, 0xff00ff00, 0x0f0f0f0f,
                0xaaaaaaaa, -0x10000, 0x7fffffff, -0x80000000, 0xfffffffe]
        if sz == 8:
            vals += [0x123400000000, 0xffff000000000000, -0x123400000001, 0x5555555555555555, 0x00ff00ff00ff00ff,
                     0xfffffffffffffffe, 0x7fffffffffffffff, 0xffffffff, 0x100000000]
        for v in vals:
            if sz == 4 and not (-0x80000000 <= v <= 0xffffffff):
                continue
            if not a64_mov_ok(v, sz * 8):
                continue
            L.append("mov %s, #%d" % (R(sz), v))
        for i in range(31):
            L.append("mov %s, %s" % (R(sz, i), R(sz)))
        L.append("mov %s, %s" % ("sp" if sz == 8 else "wsp", R(sz)))
        L.append("mov %s, %s" % (R(sz), "sp" if sz == 8 else "wsp"))
        L.append("mov %s, %s" % (R(sz), "xzr" if sz == 8 else "wzr"))
        for op in ("movz", "movn", "movk"):
            for sh in range(0, bits, 16):
                L.append("%s %s, #%d, lsl #%d" % (op, R(sz), rnd.randrange(65536), sh))
            L.append("%s %s, #%d" % (op, R(sz), rnd.randrange(65536)))
    # add / sub
    for sz in (4, 8):
        rn = "sp" if sz == 8 else "wsp"
        for op in ("add", "adds", "sub", "subs"):
            for k in range(12):
                d = R(sz) if op.endswith("s") else rnd.choice([R(sz), rn])
                L.append("%s %s, %s, #%d" % (op, d, rnd.choice([R(sz), rn]), rnd.choice([0, 1, 4095, 100, 2048])))
            L.append("%s %s, %s, #%d, lsl #12" % (op, R(sz), R(sz), rnd.randrange(4096)))
            L.append("%s %s, %s, #%d" % (op, R(sz), R(sz), 4096 * rnd.randrange(1, 4096)))
            for k in range(10):
                L.append("%s %s, %s, %s" % (op, R(sz), R(sz), R(sz)))
                L.append("%s %s, %s, %s, %s #%d" % (op, R(sz), R(sz), R(sz), rnd.choice(["lsl", "lsr", "asr"]), rnd.randrange(sz * 8)))
            for ext in ("uxtb", "uxth", "uxtw", "sxtb", "sxth", "sxtw") + (("uxtx", "sxtx") if sz == 8 else ()):
                m = X() if ext in ("uxtx", "sxtx") else W()
                d = R(sz) if op.endswith("s") else rnd.choice([R(sz), rn])
                L.append("%s %s, %s, %s, %s" % (op, d, R(sz), m, ext))
                L.append("%s %s, %s, %s, %s #%d" % (op, d, rnd.choice([R(sz), rn]), m, ext, rnd.randrange(5)))
            if not op.endswith("s"):
                L.append("%s %s, %s, %s" % (op, rn, R(sz), R(sz)))
                L.append("%s %s, %s, %s, lsl #2" % (op, R(sz), rn, R(sz)))
        for op in ("cmp", "cmn"):
            L.append("%s %s, #%d" % (op, R(sz), rnd.randrange(4096)))
            L.append("%s %s, #%d, lsl #12" % (op, R(sz), rnd.randrange(4096)))
            L.append("%s %s, %s" % (op, R(sz), R(sz)))
            L.append("%s %s, %s, lsl #%d" % (op, R(sz), R(sz), rnd.randrange(sz * 8)))
            L.append("%s %s, %s, uxtw" % (op, R(sz), W()))
            L.append("%s %s, #3" % (op, rn))
        for op in ("neg", "negs"):
            L.append("%s %s, %s" % (op, R(sz), R(sz)))
            L.append("%s %s, %s, asr #%d" % (op, R(sz), R(sz), rnd.randrange(sz * 8)))
    # logical
    bitmasks = {4: [0xff, 0xff00, 0x0f0f0f0f, 0xaaaaaaaa, 0x7fffffff, 0x80000000, 0xfffffffe, 0x3c, 1, 0xffff0000],
                8: [0xff, 0xff00ff00ff00ff00, 0x5555555555555555, 0x00000000ffffffff, 0x7fffffffffffffff, 1,
                    0x8000000000000000, 0xfffffffffffffffe, 0x3c3c3c3c3c3c3c3c, 0xffff0000ffff0000]}
    for sz in (4, 8):
        for op in ("and", "orr", "eor", "ands", "bic", "bics", "orn", "eon"):
            for k in range(8):
                L.append("%s %s, %s, %s" % (op, R(sz), R(sz), R(sz)))
                L.append("%s %s, %s, %s, %s #%d" % (op, R(sz), R(sz), R(sz), rnd.choice(["lsl", "lsr", "asr", "ror"]), rnd.randrange(sz * 8)))
            if op in ("and", "orr", "eor", "ands"):
                for v in bitmasks[sz]:
                    L.append("%s %s, %s, #0x%x" % (op, R(sz), R(sz), v))
                if op != "ands":
                    L.append("%s %s, %s, #0x%x" % (op, "sp" if sz == 8 else "wsp", R(sz), bitmasks[sz][0]))
        for v in bitmasks[sz]:
            L.append("tst %s, #0x%x" % (R(sz), v))
        L.append("tst %s, %s" % (R(sz), R(sz)))
        L.append("tst %s, %s, ror #%d" % (R(sz), R(sz), rnd.randrange(sz * 8)))
        L.append("mvn %s, %s" % (R(sz), R(sz)))
        L.append("mvn %s, %s, lsl #%d" % (R(sz), R(sz), rnd.randrange(sz * 8)))
        for op in ("adc", "adcs", "sbc", "sbcs", "mul", "mneg", "sdiv", "udiv", "lsl", "lsr", "asr", "ror"):
            for k in range(4):
                L.append("%s %s, %s, %s" % (op, R(sz), R(sz), R(sz)))
        for op in ("lsl", "lsr", "asr", "ror"):
            for k in range(6):
                L.append("%s %s, %s, #%d" % (op, R(sz), R(sz), rnd.randrange(sz * 8)))
            L.append("%s %s, %s, #0" % (op, R(sz), R(sz)))
            L.append("%s %s, %s, #%d" % (op, R(sz), R(sz), sz * 8 - 1))
        for op in ("madd", "msub"):
            L.append("%s %s, %s, %s, %s" % (op, R(sz), R(sz), R(sz), R(sz)))
        for op in ("clz", "cls", "rbit", "rev", "rev16") + (("rev32",) if sz == 8 else ()):
            for k in range(3):
                L.append("%s %s, %s" % (op, R(sz), R(sz)))
        for op in ("csel", "csinc", "csinv", "csneg"):
            for c in conds + ["al", "nv"]:
                L.append("%s %s, %s, %s, %s" % (op, R(sz), R(sz), R(sz), c))
        for c in conds:
            L.append("cset %s, %s" % (R(sz), c))
            L.append("csetm %s, %s" % (R(sz), c))
            L.append("cinc %s, %s, %s" % (R(sz), R(sz), c))
            L.append("cinv %s, %s, %s" % (R(sz), R(sz), c))
            L.append("cneg %s, %s, %s" % (R(sz), R(sz), c))
        bits = sz * 8
        for op in ("ubfx", "sbfx", "bfxil", "ubfiz", "sbfiz", "bfi"):
            for k in range(8):
                lsb = rnd.randrange(bits)
                w = rnd.randrange(1, bits - lsb + 1)
                L.append("%s %s, %s, #%d, #%d" % (op, R(sz), R(sz), lsb, w))
        for op in ("sbfm", "bfm", "ubfm"):
            L.append("%s %s, %s, #%d, #%d" % (op, R(sz), R(sz), rnd.randrange(bits), rnd.randrange(bits)))
        L.append("extr %s, %s, %s, #%d" % (R(sz), R(sz), R(sz), rnd.randrange(bits)))
        L.append("sxtb %s, %s" % (R(sz), W()))
        L.append("sxth %s, %s" % (R(sz), W()))
        for op in ("ccmp", "ccmn"):
            for c in conds[:6]:
                L.append("%s %s, %s, #%d, %s" % (op, R(sz), R(sz), rnd.randrange(16), c))
                L.append("%s %s, #%d, #%d, %s" % (op, R(sz), rnd.randrange(32), rnd.randrange(16), c))
    L.append("sxtw %s, %s" % (X(), W()))
    L.append("uxtb %s, %s" % (W(), W()))
    L.append("uxth %s, %s" % (W(), W()))
    for op in ("smull", "umull", "smnegl", "umnegl"):
        L.append("%s %s, %s, %s" % (op, X(), W(), W()))
    for op in ("smaddl", "umaddl", "smsubl", "umsubl"):
        L.append("%s %s, %s, %s, %s" % (op, X(), W(), W(), X()))
    for op in ("smulh", "umulh"):
        L.append("%s %s, %s, %s" % (op, X(), X(), X()))
    # loads and stores
    def base():
        return rnd.choice([X(), "sp"])
    def t_not(b):
        while True:
            r = rnd.randrange(31)
            if "x%d" % r != b:
                return r
    gp_ls = [("ldr", 8, 8), ("ldr", 4, 4), ("str", 8, 8), ("str", 4, 4), ("ldrb", 4, 1), ("strb", 4, 1), ("ldrh", 4, 2),
             ("strh", 4, 2), ("ldrsb", 4, 1), ("ldrsb", 8, 1), ("ldrsh", 4, 2), ("ldrsh", 8, 2), ("ldrsw", 8, 4)]
    for name, rsz, size in gp_ls:
        for k in range(4):
            L.append("%s %s, [%s]" % (name, R(rsz), base()))
            L.append("%s %s, [%s, #%d]" % (name, R(rsz), base(), size * rnd.randrange(4096)))
            L.append("%s %s, [%s, #%d]" % (name, R(rsz), base(), rnd.randrange(-256, 256)))
            b = base()
            L.append("%s %s, [%s, #%d]!" % (name, R(rsz, t_not(b)), b, rnd.randrange(-256, 256)))
            b = base()
            L.append("%s %s, [%s], #%d" % (name, R(rsz, t_not(b)), b, rnd.randrange(-256, 256)))
            lg = {1: 0, 2: 1, 4: 2, 8: 3}[size]
            L.append("%s %s, [%s, %s]" % (name, R(rsz), base(), X()))
            L.append("%s %s, [%s, %s, lsl #%d]" % (name, R(rsz), base(), X(), lg))
            L.append("%s %s, [%s, %s, uxtw]" % (name, R(rsz), base(), W()))
            L.append("%s %s, [%s, %s, sxtw #%d]" % (name, R(rsz), base(), W(), lg))
            L.append("%s %s, [%s, %s, sxtx]" % (name, R(rsz), base(), X()))
        uname = name[:2] + "u" + name[2:]
        L.append("%s %s, [%s, #%d]" % (uname, R(rsz), base(), rnd.randrange(-256, 256)))
        L.append("%s %s, [%s, #%d]" % (uname, R(rsz), base(), size))
    for c, size in (("b", 1), ("h", 2), ("s", 4), ("d", 8), ("q", 16)):
        for name in ("ldr", "str"):
            L.append("%s %s%d, [%s, #%d]" % (name, c, V(), base(), size * rnd.randrange(4096)))
            L.append("%s %s%d, [%s, #%d]" % (name, c, V(), base(), rnd.randrange(-256, 256)))
            L.append("%s %s%d, [%s, #%d]!" % (name, c, V(), base(), rnd.randrange(-256, 256)))
            L.append("%s %s%d, [%s], #%d" % (name, c, V(), base(), rnd.randrange(-256, 256)))
            L.append("%s %s%d, [%s, %s, lsl #%d]" % (name, c, V(), base(), X(), {1: 0, 2: 1, 4: 2, 8: 3, 16: 4}[size]))
            L.append("%s %s%d, [%s, %s, uxtw]" % (name, c, V(), base(), W()))
            L.append("%sur %s%d, [%s, #%d]" % (name[:2], c, V(), base(), rnd.randrange(-256, 256)))
    for name in ("ldp", "stp"):
        for sz in (4, 8):
            for mode in range(3):
                b = base()
                t1 = t_not(b)
                t2 = t_not(b)
                while t2 == t1:
                    t2 = t_not(b)
                off = sz * rnd.randrange(-64, 64)
                if mode == 0:
                    L.append("%s %s, %s, [%s, #%d]" % (name, R(sz, t1), R(sz, t2), b, off))
                elif mode == 1:
                    L.append("%s %s, %s, [%s, #%d]!" % (name, R(sz, t1), R(sz, t2), b, off))
                else:
                    L.append("%s %s, %s, [%s], #%d" % (name, R(sz, t1), R(sz, t2), b, off))
            L.append("%s %s, %s, [%s]" % (name, R(sz, 1), R(sz, 2), base()))
        for c, size in (("s", 4), ("d", 8), ("q", 16)):
            L.append("%s %s%d, %s%d, [%s, #%d]" % (name, c, 1, c, 2, base(), size * rnd.randrange(-64, 64)))
            L.append("%s %s%d, %s%d, [%s, #%d]!" % (name, c, 3, c, 4, base(), size * rnd.randrange(-64, 64)))
            L.append("%s %s%d, %s%d, [%s], #%d" % (name, c, 5, c, 6, base(), size * rnd.randrange(-64, 64)))
    L.append("ldpsw x1, x2, [x3, #-256]")
    L.append("ldpsw x1, x2, [sp], #8")
    # exclusive, ordered and atomic
    for suf, rs in (("", 8), ("", 4), ("b", 4), ("h", 4)):
        for name in ("ldxr", "ldaxr", "ldar"):
            L.append("%s%s %s, [%s]" % (name, suf, R(rs, 1), base()))
        for name in ("stlr",):
            L.append("%s%s %s, [%s]" % (name, suf, R(rs, 1), base()))
        for name in ("stxr", "stlxr"):
            L.append("%s%s w5, %s, [x7]" % (name, suf, R(rs, 6)))
    for rs in (4, 8):
        L.append("ldxp %s, %s, [x3]" % (R(rs, 1), R(rs, 2)))
        L.append("ldaxp %s, %s, [sp]" % (R(rs, 1), R(rs, 2)))
        L.append("stxp w9, %s, %s, [x3]" % (R(rs, 1), R(rs, 2)))
        L.append("stlxp w9, %s, %s, [x3]" % (R(rs, 1), R(rs, 2)))
    for b in ("ldadd", "ldclr", "ldeor", "ldset", "ldsmax", "ldsmin", "ldumax", "ldumin", "swp", "cas"):
        for order in ("", "a", "l", "al"):
            for size in ("", "b", "h"):
                rs = 4 if size else rnd.choice([4, 8])
                L.append("%s%s%s %s, %s, [%s]" % (b, order, size, R(rs), R(rs), base()))
    for b in ("stadd", "stclr", "steor", "stset", "stsmax", "stsmin", "stumax", "stumin"):
        for order in ("", "l"):
            for size in ("", "b", "h"):
                rs = 4 if size else rnd.choice([4, 8])
                L.append("%s%s%s %s, [%s]" % (b, order, size, R(rs), base()))
    # system
    for o in ("sy", "ish", "ishld", "ishst", "osh", "oshld", "oshst", "nsh", "nshld", "nshst", "ld", "st"):
        L.append("dmb " + o)
        L.append("dsb " + o)
    L += ["isb", "isb sy", "nop", "yield", "wfe", "wfi", "sev", "sevl", "clrex"]
    for v in (0, 1, 0x80, 0xffff):
        L.append("svc #%d" % v)
        L.append("brk #%d" % v)
        L.append("udf #%d" % v)
    for r in ("nzcv", "fpcr", "fpsr", "tpidr_el0", "tpidrro_el0", "cntfrq_el0", "cntpct_el0", "cntvct_el0", "ctr_el0",
              "dczid_el0", "midr_el1", "mpidr_el1", "revidr_el1", "id_aa64isar0_el1", "id_aa64pfr0_el1"):
        L.append("mrs %s, %s" % (X(), r))
    for r in ("nzcv", "fpcr", "fpsr", "tpidr_el0"):
        L.append("msr %s, %s" % (r, X()))
    for op in ("zva", "civac", "cvac", "cvau"):
        L.append("dc %s, %s" % (op, X()))
    L.append("ic ivau, %s" % X())
    for c in ("", "c"):
        for s, rs in (("b", 4), ("h", 4), ("w", 4), ("x", 8)):
            L.append("crc32%s%s %s, %s, %s" % (c, s, W(), W(), R(rs)))
    # floating point
    for c, size in (("s", 4), ("d", 8)):
        L.append("fmov %s%d, %s%d" % (c, V(), c, V()))
        L.append("fmov %s, %s%d" % (R(size), c, V()))
        L.append("fmov %s%d, %s" % (c, V(), R(size)))
        for f in ("1.0", "-2.5", "0.125", "31.0", "1.9375", "-0.1875"):
            L.append("fmov %s%d, #%s" % (c, V(), f))
        for op in ("fadd", "fsub", "fmul", "fdiv", "fmax", "fmin", "fmaxnm", "fminnm", "fnmul"):
            L.append("%s %s%d, %s%d, %s%d" % (op, c, V(), c, V(), c, V()))
        for op in ("fabs", "fneg", "fsqrt", "frintn", "frintp", "frintm", "frintz", "frinta", "frintx", "frinti"):
            L.append("%s %s%d, %s%d" % (op, c, V(), c, V()))
        for op in ("fcmp", "fcmpe"):
            L.append("%s %s%d, %s%d" % (op, c, V(), c, V()))
            L.append("%s %s%d, #0.0" % (op, c, V()))
        L.append("fccmp %s%d, %s%d, #%d, %s" % (c, V(), c, V(), rnd.randrange(16), rnd.choice(conds)))
        L.append("fcsel %s%d, %s%d, %s%d, %s" % (c, V(), c, V(), c, V(), rnd.choice(conds)))
        for op in ("fmadd", "fmsub", "fnmadd", "fnmsub"):
            L.append("%s %s%d, %s%d, %s%d, %s%d" % (op, c, V(), c, V(), c, V(), c, V()))
        for isz in (4, 8):
            for op in ("scvtf", "ucvtf"):
                L.append("%s %s%d, %s" % (op, c, V(), R(isz)))
            for op in ("fcvtzs", "fcvtzu", "fcvtns", "fcvtnu", "fcvtps", "fcvtpu", "fcvtms", "fcvtmu", "fcvtas", "fcvtau"):
                L.append("%s %s, %s%d" % (op, R(isz), c, V()))
    for a, b in (("s", "d"), ("d", "s"), ("h", "s"), ("s", "h"), ("h", "d"), ("d", "h")):
        L.append("fcvt %s%d, %s%d" % (a, V(), b, V()))
    # SIMD
    arrs = ["8b", "16b", "4h", "8h", "2s", "4s", "2d"]
    for op, kind in (("add", 0), ("sub", 0), ("mul", 1), ("mla", 1), ("mls", 1), ("and", 2), ("orr", 2), ("eor", 2),
                     ("bic", 2), ("orn", 2), ("bsl", 2), ("bit", 2), ("bif", 2), ("cmeq", 0), ("cmgt", 0), ("cmge", 0),
                     ("cmhi", 0), ("cmhs", 0), ("smax", 1), ("smin", 1), ("umax", 1), ("umin", 1), ("addp", 0),
                     ("sshl", 0), ("ushl", 0), ("fadd", 3), ("fsub", 3), ("fmul", 3), ("fdiv", 3), ("fmax", 3),
                     ("fmin", 3), ("fmaxnm", 3), ("fminnm", 3), ("fmla", 3), ("fmls", 3), ("faddp", 3), ("fcmeq", 3),
                     ("fcmge", 3), ("fcmgt", 3), ("zip1", 0), ("zip2", 0), ("uzp1", 0), ("uzp2", 0), ("trn1", 0), ("trn2", 0)):
        ok = {0: arrs, 1: arrs[:6], 2: arrs[:2], 3: ["2s", "4s", "2d"]}[kind]
        for a in ok:
            L.append("%s v%d.%s, v%d.%s, v%d.%s" % (op, V(), a, V(), a, V(), a))
    for op, kind in (("neg", 0), ("abs", 0), ("mvn", 1), ("not", 1), ("cnt", 1), ("fneg", 2), ("fabs", 2), ("fsqrt", 2),
                     ("scvtf", 2), ("ucvtf", 2), ("fcvtzs", 2), ("fcvtzu", 2), ("rev64", 3)):
        ok = {0: arrs, 1: arrs[:2], 2: ["2s", "4s", "2d"], 3: arrs[:6]}[kind]
        for a in ok:
            L.append("%s v%d.%s, v%d.%s" % (op, V(), a, V(), a))
    for a in arrs:
        L.append("cmeq v%d.%s, v%d.%s, #0" % (V(), a, V(), a))
    for op in ("addv", "smaxv", "sminv", "umaxv", "uminv"):
        for a, c in (("8b", "b"), ("16b", "b"), ("4h", "h"), ("8h", "h"), ("4s", "s")):
            L.append("%s %s%d, v%d.%s" % (op, c, V(), V(), a))
    for a, c in (("8b", "h"), ("16b", "h"), ("4h", "s"), ("8h", "s"), ("4s", "d")):
        L.append("uaddlv %s%d, v%d.%s" % (c, V(), V(), a))
    for a in arrs:
        e = {"8b": "b", "16b": "b", "4h": "h", "8h": "h", "2s": "s", "4s": "s", "2d": "d"}[a]
        n = {"b": 16, "h": 8, "s": 4, "d": 2}[e]
        L.append("dup v%d.%s, %s" % (V(), a, X() if e == "d" else W()))
        L.append("dup v%d.%s, v%d.%s[%d]" % (V(), a, V(), e, rnd.randrange(n)))
    for e, n in (("b", 16), ("h", 8), ("s", 4), ("d", 2)):
        L.append("umov %s, v%d.%s[%d]" % (X() if e == "d" else W(), V(), e, rnd.randrange(n)))
        if e != "d":
            L.append("smov %s, v%d.%s[%d]" % (X(), V(), e, rnd.randrange(n)))
        L.append("ins v%d.%s[%d], %s" % (V(), e, rnd.randrange(n), X() if e == "d" else W()))
        L.append("mov v%d.%s[%d], v%d.%s[%d]" % (V(), e, rnd.randrange(n), V(), e, rnd.randrange(n)))
        if e in ("s", "d"):
            L.append("mov %s, v%d.%s[%d]" % (X() if e == "d" else W(), V(), e, rnd.randrange(n)))
    L.append("mov v1.16b, v2.16b")
    L.append("mov v3.8b, v4.8b")
    L.append("movi v5.2d, #0")
    L.append("movi d6, #0")
    for a in arrs:
        bits = {"8b": 8, "16b": 8, "4h": 16, "8h": 16, "2s": 32, "4s": 32, "2d": 64}[a]
        L.append("shl v%d.%s, v%d.%s, #%d" % (V(), a, V(), a, rnd.randrange(bits)))
        L.append("ushr v%d.%s, v%d.%s, #%d" % (V(), a, V(), a, rnd.randrange(1, bits + 1)))
        L.append("sshr v%d.%s, v%d.%s, #%d" % (V(), a, V(), a, rnd.randrange(1, bits + 1)))
    L.append("ext v1.16b, v2.16b, v3.16b, #7")
    L.append("ext v1.8b, v2.8b, v3.8b, #3")
    # spelling variations
    L.append("ADD X0, X1, #1")
    L.append("add   x0 ,x1,  x2   // a comment")
    L.append("ldr x0, [x1, #0]")
    L.append("mov x0, 5")
    out.write("\n".join(L) + "\n")
    # branches and labels inside a block (fixed sizes on AArch64: the input text is checked too)
    J = ["top:", "nop"]
    for c in conds:
        J.append("b.%s top" % c)
        J.append("b.%s fwd" % c)
    for r in ("x3", "w4"):
        J += ["cbz %s, top" % r, "cbnz %s, fwd" % r]
    J += ["tbz x5, #63, top", "tbnz w6, #3, fwd", "tbz x7, #0, fwd", "b top", "b fwd", "adr x0, top", "adr x1, fwd", "nop", "fwd:", "nop"]
    out.write("\n" + "\n".join(J) + "\n")


def elf_text(obj, outf):
    import struct
    d = open(obj, "rb").read()
    shoff, = struct.unpack_from("<Q", d, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", d, 0x3a)
    secs = [struct.unpack_from("<IIQQQQIIQQ", d, shoff + i * shentsize) for i in range(shnum)]
    def name(s):
        o = secs[shstrndx][4] + s[0]
        return d[o:d.index(b"\0", o)].decode()
    for s in secs:
        if name(s) == ".rela.text" and s[5]:
            print("note: the object has relocations")
    t = next(s for s in secs if name(s) == ".text")
    open(outf, "wb").write(d[t[4]:t[4] + t[5]])


def cmp(ours, theirs, mapf, inf):
    a = open(ours, "rb").read()
    b = open(theirs, "rb").read()
    lines = open(inf).read().split("\n")
    offs = []
    for ln in open(mapf):
        o, n = ln.split()
        offs.append((int(o), int(n)))
    if a == b:
        print("%d instructions, %d bytes: identical" % (len(offs), len(a)))
        return 0
    bad = 0
    for k, (o, n) in enumerate(offs):
        end = offs[k + 1][0] if k + 1 < len(offs) else len(a)
        if a[o:end] != b[o:end]:
            bad += 1
            if bad <= 30:
                print("DIFF line %d `%s`: ours %s theirs %s" % (n, lines[n - 1], a[o:end].hex(), b[o:end + 4].hex()))
            if len(a) != len(b):
                break
    if len(a) != len(b):
        print("sizes differ: ours %d, theirs %d" % (len(a), len(b)))
    return 1


def shape(line, arch):
    """A coarse description of an instruction's form: the mnemonic and the kind of each operand."""
    import re
    line = line.split(";")[0].split("//")[0].strip().lower()
    if not line or line.endswith(":"):
        return None
    parts = line.split(None, 1)
    mnem = parts[0]
    if mnem in ("lock", "rep", "repe", "repne", "repz", "repnz") and len(parts) > 1:
        sub = parts[1].split(None, 1)
        mnem += " " + sub[0]
        parts = [mnem] + sub[1:]
    ops = []
    if len(parts) > 1:
        depth, cur = 0, ""
        for ch in parts[1]:
            if ch == "[":
                depth += 1
            elif ch == "]":
                depth -= 1
            if ch == "," and depth == 0:
                ops.append(cur.strip())
                cur = ""
            else:
                cur += ch
        ops.append(cur.strip())
    kinds = []
    for o in ops:
        if "[" in o:
            k = "m" + o.split("[")[0].strip()
            inner = o[o.index("[") + 1:o.index("]")] if "]" in o else ""
            k += "+i" if "*" in inner or ("," in inner and re.search(r"[xw]\d", inner.split(",", 1)[1])) else ""
            k += "!" if o.endswith("!") else ""
            kinds.append(k)
        elif re.match(r"^#?-?(0x[0-9a-f]+|\d+(\.\d+)?)$", o):
            v = o.lstrip("#")
            try:
                n = int(v, 0)
                kinds.append("i8" if -128 <= n <= 255 else "i32" if -2**31 <= n < 2**32 else "i64")
            except ValueError:
                kinds.append("f")
        else:
            w = o.split()[0]
            if arch == "x86_64":
                for size, regs in REGS.items():
                    if w in regs:
                        w = "r%d%s" % (size * 8, "x" if w in ("spl", "bpl", "sil", "dil") else "")
                        break
                if w.startswith("xmm"):
                    w = "xmm"
            else:
                w = re.sub(r"^([xwbhsdqv])\d+", r"\1", w)
            kinds.append(w)
    return (mnem, tuple(kinds))


def program(out):
    """tests/cases/asm_forms.mg: a few instances of every form, never executed (for the listing,
    encoder and disassembler checks that run over all test programs)."""
    import io
    blocks = {}
    for arch, gen in (("x86_64", gen_x86), ("aarch64", gen_a64)):
        buf = io.StringIO()
        gen(buf)
        text = buf.getvalue()
        main_part, jumps = text.split("\n\n", 1)
        seen = {}
        keep = []
        for line in main_part.split("\n"):
            sh = shape(line, arch)
            if sh is None:
                continue
            seen[sh] = seen.get(sh, 0) + 1
            if seen[sh] <= 2:
                keep.append(line)
        keep += [l for l in jumps.strip().split("\n")]
        blocks[arch] = keep
    def lit(line):
        return '"' + line.replace("\\", "\\\\").replace('"', '\\"') + '"'
    out.write("// Generated by `python3 tests/asm_forms.py program tests/cases/asm_forms.mg`: two instances of every\n")
    out.write("// instruction form the inline assemblers accept (tests/check_asm_forms.sh checks all of them\n")
    out.write("// against NASM and clang). The blocks never run: they are here for the listing, encoder and\n")
    out.write("// disassembler checks that go over every test program.\n\n")
    for arch, name in (("x86_64", "x86_forms"), ("aarch64", "a64_forms")):
        out.write("fn %s() {\n    asm %s {\n" % (name, arch))
        for line in blocks[arch]:
            out.write("        %s\n" % lit(line))
        out.write("    }\n}\n\n")
    out.write("fn main(argc: i64, argv: **u8) i64 {\n")
    out.write("    if argc > 1000 {\n        x86_forms();\n        a64_forms();\n    }\n")
    out.write('    println("%d x86-64 and %d AArch64 forms assembled");\n' % (len(blocks["x86_64"]), len(blocks["aarch64"])))
    out.write("    return 0;\n}\n")


if __name__ == "__main__":
    if sys.argv[1] == "program":
        with open(sys.argv[2], "w") as f:
            program(f)
        sys.exit(0)
    if sys.argv[1] == "gen":
        with open(sys.argv[3], "w") as f:
            (gen_x86 if sys.argv[2] == "x86_64" else gen_a64)(f)
    elif sys.argv[1] == "elftext":
        elf_text(sys.argv[2], sys.argv[3])
    else:
        sys.exit(cmp(*sys.argv[2:6]))
