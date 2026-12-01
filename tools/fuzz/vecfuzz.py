#!/usr/bin/env python3
"""vecfuzz: differential testing of the loop vectorizer.

Generates random Magnesium programs made of loops the vectorizer is meant to handle (and
near misses): element-wise maps, fills, copies, reductions, min/max, shifts, over every
element type, through raw pointers (with overlapping arguments at random distances) and
through slices (bounds-checked, sometimes failing), with lengths 0, 1, around the lane
count and random, unaligned starts, `a..b`, `a..=b`, `while` and for-each loops.

Each program is built twice - normally and with --no-vectorize - and both executables must
print the same output and exit the same way. MAGNESIUM_VEC_LOG counts the loops that were
vectorized, to show the programs exercise the pass.

    python3 tools/fuzz/vecfuzz.py --count 300 --seed 1 [--mg ./magnesium] [--keep DIR]
    [--arch aarch64 --docker]   build for Linux/aarch64 and run both in Docker (qemu)

Standard library only.
"""

import argparse
import os
import random
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))

INTS = {"i64": (64, True), "i32": (32, True), "i16": (16, True), "i8": (8, True),
        "u64": (64, False), "u32": (32, False), "u16": (16, False), "u8": (8, False)}
FLOATS = {"f64": 64, "f32": 32}
TYPES = list(INTS) + list(FLOATS)
SIZE = {t: (INTS[t][0] if t in INTS else FLOATS[t]) // 8 for t in TYPES}
BUF = 300


def is_float(t):
    return t in FLOATS


class Gen:
    def __init__(self, rng):
        self.r = rng

    def const(self, t):
        r = self.r
        if is_float(t):
            return f"{r.choice([0.5, 1.5, 2.0, 3.25, 0.125, 10.0, 7.0])}"
        bits, signed = INTS[t]
        lo, hi = (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)
        c = r.choice([0, 1, 2, 3, 7, 255, -1, -128, 1000, lo, hi, r.randint(-50, 50)])
        c = max(lo, min(hi, c))
        if c < 0:
            return f"({c} as {t})"
        return f"({c} as {t})"

    def expr(self, t, leaves, depth):
        r = self.r
        if depth <= 0 or r.random() < 0.3:
            if r.random() < 0.8:
                return r.choice(leaves)
            return self.const(t)
        if is_float(t):
            op = r.choice(["+", "-", "*", "*", "neg", "/"])
            if op == "neg":
                return f"(-{self.expr(t, leaves, depth - 1)})"
            if op == "/":
                return f"({self.expr(t, leaves, depth - 1)} / {r.choice(['2.0', '4.0', '3.0', '0.5'])})"
            return f"({self.expr(t, leaves, depth - 1)} {op} {self.expr(t, leaves, depth - 1)})"
        bits, signed = INTS[t]
        ops = ["+", "-", "*", "&", "|", "^", "<<", ">>", "~"] + (["neg"] if signed else [])
        op = r.choice(ops)
        if op == "neg":
            return f"(-{self.expr(t, leaves, depth - 1)})"
        if op == "~":
            return f"(~{self.expr(t, leaves, depth - 1)})"
        if op in ("<<", ">>"):
            return f"({self.expr(t, leaves, depth - 1)} {op} {r.randint(0, bits - 1)})"
        return f"({self.expr(t, leaves, depth - 1)} {op} {self.expr(t, leaves, depth - 1)})"


def gen_program(seed):
    r = random.Random(seed)
    g = Gen(r)
    out = []
    w = out.append
    types = r.sample(TYPES, r.randint(2, 5))
    w(f"var seed: u64 = {r.randint(1, 2**63)};")
    w("fn rnd() u64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }")
    for t in types:
        w(f"var X_{t}: [{BUF}]{t};")
        w(f"var Y_{t}: [{BUF}]{t};")
        if is_float(t):
            val = f"((rnd() % 2001) as {t} - 1000.0) / 8.0"
        else:
            val = f"rnd() as {t}" if r.random() < 0.5 else f"(rnd() % 300) as {t}"
        w(f"fn fill_{t}() {{ for i in 0..{BUF} {{ X_{t}[i] = {val}; Y_{t}[i] = {val}; }} }}")
        w(f"fn hash_{t}() {{")
        w("    var h: u64 = 1469598103934665603;")
        w(f"    let p = &X_{t}[0] as *u8;")
        w(f"    let q = &Y_{t}[0] as *u8;")
        w(f"    for i in 0..{BUF * SIZE[t]} {{ h = (h ^ p[i] as u64) * 1099511628211; h = (h ^ q[i] as u64) * 1099511628211; }}")
        w("    println(h);")
        w("}")
    calls = []
    may_panic = False
    nfn = r.randint(4, 10)
    for fi in range(nfn):
        t = r.choice(types)
        kind = r.choice(["ptr", "ptr", "ptr_off", "slice", "slice", "red", "red_minmax", "red_minmax", "foreach", "while", "incl",
                         "fill", "copy", "minmax_map", "clamp", "wide_clamp"])
        if kind in ("clamp", "wide_clamp") and is_float(t):
            kind = "ptr"
        name = f"t{fi}"
        leaves_p = ["a[i]", "b[i]", "d[i]", "k"]
        fl = is_float(t)
        if kind in ("ptr", "ptr_off", "fill", "copy", "minmax_map"):
            off = r.choice([0, 0, 1, 2, 3, -1]) if kind == "ptr_off" else 0
            start = max(0, -off) + r.choice([0, 0, 1, 3])
            w(f"fn {name}(d: *{t}, a: *{t}, b: *{t}, n: i64, k: {t}) {{")
            if kind == "fill":
                body = f"d[i] = {r.choice(['k', g.const(t)])};"
            elif kind == "copy":
                body = "d[i] = a[i];"
            elif kind == "minmax_map":
                if fl:
                    body = f"d[i] = {g.expr(t, leaves_p, 2)};"
                else:
                    cmp = r.choice(["<", ">", "<=", ">="])
                    e1, e2 = g.expr(t, leaves_p, 1), g.expr(t, leaves_p, 1)
                    body = f"var m = {e1}; let o = {e2}; if o {cmp} m {{ m = o; }} d[i] = m;"
            else:
                e = g.expr(t, ["a[i]", f"a[i + {off}]" if off else "a[i]", "b[i]", "d[i]", "k"], r.randint(1, 3))
                body = f"d[i] = {e};"
            w(f"    for i in {start}..n {{ {body} }}")
            w("}")
            for _ in range(r.randint(1, 3)):
                n = r.choice([0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 33, r.randint(0, 200)])
                bufs = [r.choice(["X", "Y"]) for _ in range(3)]
                offs = [r.randint(0, 40) for _ in range(3)]
                if r.random() < 0.5:  # aliasing on purpose
                    bufs[1] = bufs[0]
                    offs[1] = max(0, min(40, offs[0] + r.choice([-17, -9, -5, -2, -1, 0, 1, 2, 3, 5, 8, 16])))
                n = min(n, BUF - 45)
                args = ", ".join(f"&{b}_{t}[{o + 2}]" for b, o in zip(bufs, offs))
                calls.append((t, f"{name}({args}, {n}, {g.const(t)});"))
        elif kind in ("clamp", "wide_clamp"):
            # bounds that are parameters: their extension is checked at run time (wide_clamp: an
            # i64 bound against narrow lanes, which only fits sometimes)
            bt = t if kind == "clamp" else "i64"
            w(f"fn {name}(d: *{t}, a: *{t}, n: i64, lo: {bt}, hi: {bt}) {{")
            src = "a[i]" if kind == "clamp" else "a[i] as i64"
            back = "v" if kind == "clamp" else f"v as {t}"
            c1, c2 = r.choice(["<", "<="]), r.choice([">", ">="])
            w(f"    for i in 0..n {{ var v = {src}; if v {c1} lo {{ v = lo; }} if v {c2} hi {{ v = hi; }} d[i] = {back}; }}")
            w("}")
            for _ in range(r.randint(1, 3)):
                n = r.choice([0, 1, 7, 8, 16, 17, 33, r.randint(0, 200)])
                o1, o2 = r.randint(0, 40), r.randint(0, 40)
                if kind == "clamp":
                    lo, hi = g.const(t), g.const(t)
                else:
                    lo = str(r.choice([-5, 0, 3, -200, 100, -40000, 70000, -(1 << 40), (1 << 33)]))
                    hi = str(r.choice([10, 200, 255, 30000, 1 << 31, 1 << 40, -1]))
                calls.append((t, f"{name}(&X_{t}[{o1}], &Y_{t}[{o2}], {n}, {lo}, {hi});"))
        elif kind in ("slice", "while", "incl"):
            w(f"fn {name}(d: []{t}, a: []{t}, b: []{t}, lo: i64, hi: i64, k: {t}) {{")
            e = g.expr(t, leaves_p, r.randint(1, 3))
            if kind == "slice":
                w(f"    for i in lo..hi {{ d[i] = {e}; }}")
            elif kind == "while":
                w(f"    var i = lo; while i < hi {{ d[i] = {e}; i += 1; }}")
            else:
                w(f"    if hi > lo {{ for i in lo..=hi - 1 {{ d[i] = {e}; }} }}")
            w("}")
            for _ in range(r.randint(1, 3)):
                lens = [r.randint(0, 120) for _ in range(3)]
                offs = [r.randint(0, 60) for _ in range(3)]
                bufs = [r.choice(["X", "Y"]) for _ in range(3)]
                lo = r.choice([0, 0, 1, 2, 5])
                hi = min(lens) if r.random() < 0.85 or may_panic else min(lens) + r.randint(1, 5)
                if hi > min(lens):
                    may_panic = True
                args = ", ".join(f"{b}_{t}[{o}..{o + l}]" for b, o, l in zip(bufs, offs, lens))
                calls.append((t, f"{name}({args}, {lo}, {hi}, {g.const(t)});"))
                if may_panic:
                    break
        elif kind in ("red", "red_minmax", "foreach"):
            acc_t = t
            w(f"fn {name}(a: *{t}, b: *{t}, s0: {t}, n: i64) {acc_t} {{")
            w(f"    var s: {acc_t} = s0;")
            if kind == "foreach":
                w(f"    let sl = a[0..n];")
                op = "+=" if fl else r.choice(["+=", "-=", "^=", "|=", "&="])
                w(f"    for x in sl {{ s {op} x; }}")
            elif kind == "red_minmax" and not fl:
                e = g.expr(t, ["a[i]", "b[i]", "s0"], r.randint(0, 2))
                cmp = r.choice(["<", ">", "<=", ">="])
                w(f"    for i in 0..n {{ let x = {e}; if x {cmp} s {{ s = x; }} }}")
            else:
                e = g.expr(t, ["a[i]", "b[i]"], r.randint(0, 2))
                op = "+=" if fl else r.choice(["+=", "-=", "^=", "|=", "&=", "+="])
                w(f"    for i in 0..n {{ s {op} {e}; }}")
            w("    return s;")
            w("}")
            for _ in range(r.randint(1, 3)):
                n = r.choice([0, 1, 2, 3, 4, 7, 8, 15, 16, 17, 33, r.randint(0, 250)])
                n = min(n, BUF - 45)
                o1, o2 = r.randint(0, 40), r.randint(0, 40)
                v = f"{name}(&X_{t}[{o1}], &Y_{t}[{o2}], {g.const(t)}, {n})"
                if fl:
                    calls.append((t, f"{{ let v = {v}; let p = &v as *u64; println(p[0] & {(1 << 64) - 1 if t == 'f64' else (1 << 32) - 1}); }}"))
                else:
                    calls.append((t, f"println({v});"))
    w("fn main() {")
    for t in types:
        w(f"    fill_{t}();")
    for t, c in calls:
        w(f"    {c}")
        w(f"    hash_{t}();")
        w(f"    fill_{t}();")
    w("}")
    return "\n".join(out) + "\n"


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, **kw)


def check_one(args, seed, tmp):
    src = gen_program(seed)
    path = os.path.join(tmp, f"v{seed}.mg")
    with open(path, "w") as f:
        f.write(src)
    exes = []
    nvec = 0
    target = ["--target", "linux", "--arch", args.arch] if args.docker else []
    for flags in ([], ["--no-vectorize"]):
        exe = os.path.join(tmp, f"v{seed}{'n' if flags else 'v'}")
        env = dict(os.environ)
        if not flags:
            env["MAGNESIUM_VEC_LOG"] = "1"
        p = run([args.mg, "build", path, "-o", exe] + target + flags, env=env)
        if p.returncode != 0:
            return seed, "compile error: " + p.stderr.decode(errors="replace")[:500], 0, src
        if not flags:
            nvec = len(re.findall(rf"v{seed}\.mg:\d+: vectorized", p.stderr.decode(errors="replace")))
        exes.append(exe)
    outs = []
    for exe in exes:
        if args.docker:
            p = run(["docker", "run", "--rm", "--platform", "linux/arm64" if args.arch == "aarch64" else "linux/amd64",
                     "-v", f"{tmp}:/t:ro", args.image, "sh", "-c", f"/t/{os.path.basename(exe)} 2>&1; echo exit $?"], timeout=120)
            outs.append(p.stdout)
        else:
            try:
                p = run([exe], timeout=20)
                outs.append(p.stdout + p.stderr + f"\nexit {p.returncode}".encode())
            except subprocess.TimeoutExpired:
                outs.append(b"timeout")
    if outs[0] != outs[1]:
        return seed, "OUTPUT DIFFERS", nvec, src
    for e in exes:
        os.unlink(e)
    os.unlink(path)
    return seed, None, nvec, src


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--mg", default=os.path.join(REPO, "magnesium"))
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--keep", default=None, help="directory for failing programs")
    ap.add_argument("--docker", action="store_true", help="run Linux builds in Docker")
    ap.add_argument("--arch", default="x86_64")
    ap.add_argument("--image", default=None)
    args = ap.parse_args()
    if args.image is None:
        args.image = "arm64v8/alpine:latest" if args.arch == "aarch64" else "alpine:latest"
    if args.arch != "x86_64" and not args.docker:
        sys.exit("--arch aarch64 needs --docker")
    tmp = tempfile.mkdtemp(prefix="vecfuzz")
    fails = 0
    total_vec = 0
    with ThreadPoolExecutor(args.jobs) as ex:
        for seed, err, nvec, src in ex.map(lambda s: check_one(args, s, tmp), range(args.seed, args.seed + args.count)):
            total_vec += nvec
            if err:
                fails += 1
                print(f"FAIL seed {seed}: {err}", flush=True)
                if args.keep:
                    os.makedirs(args.keep, exist_ok=True)
                    with open(os.path.join(args.keep, f"v{seed}.mg"), "w") as f:
                        f.write(src)
    print(f"{args.count - fails}/{args.count} programs agree; {total_vec} loops vectorized")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
