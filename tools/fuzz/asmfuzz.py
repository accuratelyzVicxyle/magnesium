#!/usr/bin/env python3
"""asmfuzz: random inline-assembly blocks under register pressure.

Every generated program has functions that keep many values alive across an `asm` block with a
random mix of operands: inputs, outputs and in/out operands, in registers the compiler chooses
(`reg`) or in fixed registers (any register but the stack pointer, the compiler's scratch
registers included), plus random clobbers that the block really destroys. The block computes its
outputs with plain moves and additions, so Python knows what it must produce; it also overwrites
every register it clobbers. The program prints the results and a checksum of the values that
lived across the block: any constraint the compiler gets wrong (an operand in a clobbered
register, two operands sharing one, a value kept in a destroyed register, a callee-saved register
not saved, a wrong parallel move) changes the output.

    python3 tools/fuzz/asmfuzz.py --count 300 --seed 1           # x86-64, native, -g and --no-inline too
    python3 tools/fuzz/asmfuzz.py --count 100 --seed 1 --aarch64 # AArch64 under Docker (linux/arm64)

The exit status is 0 when every program printed what Python expected.
"""
import argparse
import os
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
MASK = (1 << 64) - 1

X86 = ["rax", "rcx", "rdx", "rbx", "rsi", "rdi", "rbp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]
A64 = ["x%d" % i for i in range(29) if i not in (18,)]


def s64(v):
    v &= MASK
    return v - (1 << 64) if v >> 63 else v


class Prog:
    def __init__(self, rnd, arch):
        self.rnd = rnd
        self.arch = arch
        self.regs = X86 if arch == "x86_64" else A64
        self.lines = []
        self.expect = []

    def gen_fn(self, k):
        r = self.rnd
        nparams = r.randint(1, 6)
        args = [r.randint(-1000, 1000) for _ in range(nparams)]
        nlive = r.randint(0, 18)
        live = [(r.randrange(nparams), r.randint(-50, 50), r.randint(-9, 9)) for _ in range(nlive)]
        nops = r.randint(1, 7)
        ops = []  # (dir, where, name)
        used_in, used_out = set(), set()
        for i in range(nops):
            d = r.choice(["in", "in", "out", "inout"])
            if r.random() < 0.5:
                where = "reg"
            else:
                cands = [x for x in self.regs if x not in used_in and x not in used_out]
                if not cands:
                    where = "reg"
                else:
                    where = r.choice(cands)
                    if d != "out":
                        used_in.add(where)
                    if d != "in":
                        used_out.add(where)
            ops.append([d, where, "o%d" % i])
        fixed = {o[1] for o in ops if o[1] != "reg"}
        nclob = r.randint(0, 6)
        clob = []
        for x in r.sample(self.regs, min(nclob, len(self.regs))):
            if x not in fixed:
                clob.append(x)
        # the block also overwrites its fixed input-only registers, so it declares them destroyed
        clob_decl = clob + [o[1] for o in ops if o[0] == "in" and o[1] != "reg"]
        # values: inputs come from parameters and constants
        src = {}
        lines = []
        decl = []
        for i, (d, where, name) in enumerate(ops):
            if d in ("in", "inout"):
                pi = r.randrange(nparams)
                c = r.randint(-100, 100)
                src[name] = (pi, c)
                decl.append("    var %s: i64 = p%d + %d;" % (name, pi, c))
            else:
                decl.append("    var %s: i64 = 0;" % name)
        ins = [o for o in ops if o[0] in ("in", "inout")]
        # the block: every output = sum of two inputs (or a constant); in/out += an input
        # Inputs are read before any output is written: outputs may not share registers with
        # inputs, but a fixed `in` and `out` may (they never do here: names are distinct per kind).
        x86 = self.arch == "x86_64"
        body = []
        want = {}
        val = {name: s64(args[src[name][0]] + src[name][1]) for name in src}
        # first compute every output into its own register, from inputs only
        for d, where, name in ops:
            if d == "out":
                if ins:
                    a = r.choice(ins)[2]
                    b = r.choice(ins)[2]
                    if x86:
                        body += ["mov {%s}, {%s}" % (name, a), "add {%s}, {%s}" % (name, b)]
                    else:
                        body += ["add {%s}, {%s}, {%s}" % (name, a, b)]
                    want[name] = s64(val[a] + val[b])
                else:
                    c = r.randint(0, 4000)
                    body += ["mov {%s}, %d" % (name, c)] if x86 else ["mov {%s}, #%d" % (name, c)]
                    want[name] = c
        for d, where, name in ops:
            if d == "inout":
                c = r.randint(1, 4000)
                body += ["add {%s}, %d" % (name, c)] if x86 else ["add {%s}, {%s}, #%d" % (name, name, c)]
                want[name] = s64(val[name] + c)
        # destroy the clobbered registers and the fixed input-only registers
        for x in clob:
            body += ["mov %s, -1" % x] if x86 else ["mov %s, #-1" % x]
        for d, where, name in ops:
            if d == "in" and where != "reg":
                body += ["mov %s, 7" % where] if x86 else ["mov %s, #7" % where]
        opl = ", ".join("%s(%s) %s" % (d, w, n) for d, w, n in ops)
        if clob_decl:
            opl += ", clobber(%s)" % ", ".join(clob_decl)
        lines.append("fn f%d(%s) i64 {" % (k, ", ".join("p%d: i64" % i for i in range(nparams))))
        for j, (pi, m, c) in enumerate(live):
            lines.append("    let l%d = p%d * %d + %d;" % (j, pi, m, c))
        lines += decl
        lines.append("    asm %s (%s) {" % (self.arch, opl))
        for b in body:
            lines.append('        "%s"' % b)
        lines.append("    }")
        res = "0"
        total = 0
        for name in want:
            res += " + %s" % name
            total += want[name]
        for j, (pi, m, c) in enumerate(live):
            res += " + l%d * %d" % (j, j + 1)
            total += (args[pi] * m + c) * (j + 1)
        lines.append("    return %s;" % res)
        lines.append("}")
        self.lines += lines
        self.expect.append(s64(total))
        return "f%d(%s)" % (k, ", ".join(str(a) for a in args))

    def build(self, nfns):
        calls = [self.gen_fn(k) for k in range(nfns)]
        self.lines.append("fn main() {")
        for c in calls:
            self.lines.append("    println(%s);" % c)
        self.lines.append("}")
        return "\n".join(self.lines) + "\n", "".join("%d\n" % e for e in self.expect)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--seed", default="1")
    ap.add_argument("--fns", type=int, default=8, help="functions per program")
    ap.add_argument("--aarch64", action="store_true", help="AArch64 blocks, run under Docker")
    ap.add_argument("--magnesium", default=os.path.join(ROOT, "magnesium"))
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()
    arch = "aarch64" if a.aarch64 else "x86_64"
    tmp = tempfile.mkdtemp(prefix="asmfuzz")
    fails = 0
    progs = []
    for i in range(a.count):
        rnd = random.Random("%s/%d/%s" % (a.seed, i, arch))
        src, want = Prog(rnd, arch).build(a.fns)
        path = os.path.join(tmp, "p%d.mg" % i)
        open(path, "w").write(src)
        progs.append((i, path, want))
    variants = [[], ["-g"], ["--no-inline"]]
    runs = []
    for i, path, want in progs:
        for v in variants:
            exe = os.path.join(tmp, "p%d%s" % (i, "".join(x.strip("-")[0] for x in v)))
            cmd = [a.magnesium, "build"] + v + (["--arch", "aarch64", "--target", "linux"] if a.aarch64 else []) + [path, "-o", exe]
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                print("FAIL program %d %s: does not build: %s" % (i, " ".join(v), r.stderr.strip().splitlines()[0] if r.stderr else ""))
                fails += 1
                continue
            runs.append((i, v, exe, want, path))
    if a.aarch64:
        script = os.path.join(tmp, "run.sh")
        open(script, "w").write("cd /t\nfor e in %s; do ./$e > $e.out 2>&1; done\n" % " ".join(os.path.basename(e) for _, _, e, _, _ in runs))
        subprocess.run(["docker", "run", "--rm", "--platform", "linux/arm64", "-v", "%s:/t" % tmp, "arm64v8/alpine:latest", "sh", "/t/run.sh"], check=True)
    for i, v, exe, want, path in runs:
        if a.aarch64:
            got = open(exe + ".out").read()
        else:
            got = subprocess.run([exe], capture_output=True, text=True, timeout=30).stdout
        if got != want:
            fails += 1
            print("FAIL program %d %s (%s): expected %r, got %r" % (i, " ".join(v), path, want[:80], got[:80]))
    print("%d programs x %d builds (%s), %d blocks: %d failures" % (a.count, len(variants), arch, a.count * a.fns, fails))
    if not a.keep and not fails:
        shutil.rmtree(tmp)
    else:
        print("programs kept in", tmp)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
