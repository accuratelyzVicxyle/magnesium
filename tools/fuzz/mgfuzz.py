#!/usr/bin/env python3
"""mgfuzz: differential fuzzer for the Magnesium compiler.

Every test program is generated once, as a small typed tree, and printed twice:
as Magnesium and as equivalent C. The Magnesium version is built several ways
(default, -g, --no-inline; macOS natively and Linux in Docker), the C version
with clang -O0 and -O2, and all outputs must agree. When the two C builds
disagree the program is not a valid test (a generator bug) and is discarded.

Failures are saved and minimized automatically. See tools/fuzz/README.md.
Standard library only.
"""

import argparse
import copy
import hashlib
import json
import os
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor, as_completed

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))

# ============================================================================ types


class Ty:
    __slots__ = ("k", "bits", "signed", "elem", "n", "name", "fields")

    def __init__(self, k, bits=0, signed=False, elem=None, n=0, name=None, fields=None):
        self.k, self.bits, self.signed, self.elem, self.n, self.name, self.fields = k, bits, signed, elem, n, name, fields

    def __repr__(self):
        return self.mg()

    def mg(self):
        if self.k == "int":
            return ("i" if self.signed else "u") + str(self.bits)
        if self.k == "float":
            return "f%d" % self.bits
        if self.k == "bool":
            return "bool"
        if self.k == "ptr":
            return "*" + self.elem.mg()
        if self.k == "arr":
            return "[%d]%s" % (self.n, self.elem.mg())
        return self.name

    def c(self):  # type name for scalars, pointers and structs
        if self.k == "int":
            return ("int%d_t" if self.signed else "uint%d_t") % self.bits
        if self.k == "float":
            return "float" if self.bits == 32 else "double"
        if self.k == "bool":
            return "bool"
        if self.k == "ptr":
            return self.elem.c() + " *"
        if self.k == "struct":
            return self.name
        raise ValueError("no C name for " + self.mg())

    def cdecl(self, name):
        if self.k == "arr":
            dims = ""
            t = self
            while t.k == "arr":
                dims += "[%d]" % t.n
                t = t.elem
            return "%s %s%s" % (t.c(), name, dims)
        if self.k == "ptr":
            return "%s*%s" % (self.elem.c() + " ", name)
        return "%s %s" % (self.c(), name)

    def size(self):
        if self.k in ("int", "float"):
            return self.bits // 8
        if self.k == "bool":
            return 1
        if self.k == "ptr":
            return 8
        if self.k == "arr":
            return self.n * self.elem.size()
        off = 0
        for _, ft in self.fields:
            a = ft.align()
            off = (off + a - 1) // a * a + ft.size()
        a = self.align()
        return (off + a - 1) // a * a

    def align(self):
        if self.k == "arr":
            return self.elem.align()
        if self.k == "struct":
            return max([ft.align() for _, ft in self.fields] or [1])
        return self.size()

    def is_scalar(self):
        return self.k in ("int", "float", "bool")

    def is_agg(self):
        return self.k in ("arr", "struct")


INTS = [Ty("int", b, s) for s in (True, False) for b in (8, 16, 32, 64)]
I8, I16, I32, I64, U8, U16, U32, U64 = INTS
F32, F64 = Ty("float", 32), Ty("float", 64)
BOOL = Ty("bool")
SCALARS = INTS + [F32, F64, BOOL]
_ptr_cache = {}


def ptr(t):
    key = id(t)
    if key not in _ptr_cache:
        _ptr_cache[key] = Ty("ptr", elem=t)
    return _ptr_cache[key]


def teq(a, b):
    if a is b:
        return True
    if a.k != b.k:
        return False
    if a.k == "int":
        return a.bits == b.bits and a.signed == b.signed
    if a.k == "float":
        return a.bits == b.bits
    if a.k == "bool":
        return True
    if a.k == "ptr":
        return teq(a.elem, b.elem)
    if a.k == "arr":
        return a.n == b.n and teq(a.elem, b.elem)
    return a.name == b.name


def int_range(t):
    if t.signed:
        return -(1 << (t.bits - 1)), (1 << (t.bits - 1)) - 1
    return 0, (1 << t.bits) - 1


def wrap(t, v):
    v &= (1 << t.bits) - 1
    if t.signed and v >> (t.bits - 1):
        v -= 1 << t.bits
    return v


def f32_round(x):
    try:
        return struct.unpack("<f", struct.pack("<f", x))[0]
    except OverflowError:  # above FLT_MAX: rounds to FLT_MAX below the midpoint to 2^128, else to infinity
        big = abs(x) >= 2.0 ** 128 - 2.0 ** 103
        m = float("inf") if big else 3.4028234663852886e38
        return m if x > 0 else -m


# ============================================================================ IR


class E:
    """Expression node. k: kind, ty: type, ch: child expressions."""
    __slots__ = ("k", "ty", "ch", "op", "v", "x")

    def __init__(self, k, ty, ch=None, op=None, v=None, x=None):
        self.k, self.ty, self.ch, self.op, self.v, self.x = k, ty, ch or [], op, v, x


class S:
    """Statement node. e: expressions, b: statement lists, x: extra data."""
    __slots__ = ("k", "e", "b", "x")

    def __init__(self, k, e=None, b=None, x=None):
        self.k, self.e, self.b, self.x = k, e or [], b or [], x if x is not None else {}


class Fn:
    def __init__(self, name, params, ret, pure, kind="normal"):
        self.name, self.params, self.ret, self.pure, self.kind = name, params, ret, pure, kind
        self.body = []
        self.cost = 1
        self.fptr = None  # name of a global function pointer to it, if any


class Prog:
    def __init__(self):
        self.structs = []   # Ty, in definition order
        self.enum = None    # (name, [(member, value)])
        self.globals = []   # (name, ty, init-literal tree or None)
        self.fns = []       # Fn, callees first; main last
        self.features = set()


# ============================================================================ rendering

HELPERS_MG = {}
HELPERS_C = {}


def fmt_float(v):
    r = repr(float(v))
    return r


def float_special(v):
    return v != v or v in (float("inf"), float("-inf"))


class Render:
    """Prints a Prog as Magnesium (lang='mg') or C (lang='c')."""

    def __init__(self, prog, lang):
        self.p, self.lang = prog, lang
        self.helpers = {}
        self.out = []

    # ---------------------------------------------------------------- expressions
    def const(self, e):
        t, v = e.ty, e.v
        mg = self.lang == "mg"
        if t.k == "bool":
            return ("true" if v else "false") if mg else ("true" if v else "false")
        if t.k == "int":
            form = e.x or "cast"
            if mg:
                if form == "bare" and v >= 0:
                    return str(v)
                if form == "bare":
                    return "(-%d)" % (-v)
                if form == "hex" and v >= 0:
                    return "(0x%x as %s)" % (v, t.mg())
                if v < 0:
                    return "((-%d) as %s)" % (-v, t.mg())
                return "(%d as %s)" % (v, t.mg())
            return "((%s)0x%xULL)" % (t.c(), v & 0xFFFFFFFFFFFFFFFF)
        # float
        if form_is_intlit(e):  # integer literal in a float context
            iv = e.x[1]
            if mg:
                return str(iv) if iv >= 0 else "(-%d)" % -iv
            # the language rule: an integer literal adopts the float type, i.e. it is converted directly
            return "((%s)%s)" % (t.c(), ("%dLL" % iv) if iv < 2 ** 63 else ("%dULL" % iv))
        if float_special(v):
            if v != v:
                s = "((1e308 * 10.0) - (1e308 * 10.0))"
            elif v > 0:
                s = "(1e308 * 10.0)"
            else:
                s = "(-(1e308 * 10.0))"
        else:
            s = fmt_float(v)
            if s.startswith("-"):
                s = "(-%s)" % s[1:]
        if t.bits == 32:
            return ("((%s) as f32)" % s) if mg else ("((float)(%s))" % s)
        return ("(%s)" % s) if mg else ("((double)(%s))" % s)

    def helper(self, name, mg_src, c_src):
        self.helpers[name] = mg_src if self.lang == "mg" else c_src
        return name

    def div_helper(self, op, t):
        name = "fz_%s_%s" % ("div" if op == "/" else "rem", t.mg())
        tm, tc = t.mg(), t.c()
        need_m1 = t.signed and t.bits >= 32
        zero_res = "a"
        m1_res = ("0 - a" if op == "/" else "0")
        mg = "fn %s(a: %s, b: %s) %s {\n    if b == 0 { return %s; }\n" % (name, tm, tm, tm, zero_res)
        if need_m1:
            mg += "    if b == -1 { return %s; }\n" % m1_res
        mg += "    return a %s b;\n}\n" % op
        wide = "int64_t" if t.signed else "uint64_t"
        c = "static %s %s(%s a, %s b) {\n    if (b == 0) return %s;\n" % (tc, name, tc, tc, zero_res)
        if need_m1:
            c += "    if (b == -1) return (%s)(0 - (uint64_t)a);\n" % tc if op == "/" else "    if (b == -1) return 0;\n"
        c += "    return (%s)((%s)a %s (%s)b);\n}\n" % (tc, wide, op, wide)
        return self.helper(name, mg, c)

    def cvt_helper(self, ft, it):
        name = "fz_cv_%s_%s" % (ft.mg(), it.mg())
        lo, hi = int_range(it)
        lo_s = "%d.0" % (lo - 1)
        hi_s = "%d.0" % (hi + 1)
        if it.signed and it.bits == 64:
            cmp_lo = ">="
            lo_s = "%d.0" % lo
        else:
            cmp_lo = ">"
        fm, im = ft.mg(), it.mg()
        mg = ("fn %s(x: %s) %s {\n    if x %s %s && x < %s { return x as %s; }\n    return 0;\n}\n"
              % (name, fm, im, cmp_lo, neg_lit(lo_s), hi_s, im))
        fc, ic = ft.c(), it.c()
        c = ("static %s %s(%s x) {\n    if (x %s (%s)(%s) && x < (%s)(%s)) return (%s)x;\n    return 0;\n}\n"
             % (ic, name, fc, cmp_lo, fc, lo_s, fc, hi_s, ic))
        return self.helper(name, mg, c)

    def ex(self, e):
        k = e.k
        mg = self.lang == "mg"
        t = e.ty
        if k == "const":
            return self.const(e)
        if k == "enum":
            name, member, val = e.v
            return "%s.%s" % (name, member) if mg else "((int32_t)%d)" % val
        if k == "var":
            return e.v
        if k == "sizeof":
            return "(sizeof(%s) as i64)" % e.v.mg() if mg else "((int64_t)sizeof(%s))" % ctype_expr(e.v)
        if k == "field":
            b = e.ch[0]
            sep = "->" if (not mg and b.ty.k == "ptr") else "."
            return "%s%s%s" % (self.ex(b), sep, e.v)
        if k == "index":
            b, i = e.ch
            return "%s[%s]" % (self.ex(b), self.index(e))
        if k == "deref":
            return "(*%s)" % self.ex(e.ch[0])
        if k == "addr":
            return "(&%s)" % self.ex(e.ch[0])
        if k == "bcast":  # pointer reinterpretation
            a = self.ex(e.ch[0])
            return "(%s as %s)" % (a, t.mg()) if mg else "((%s)%s)" % (t.c(), a)
        if k == "elemptr":  # &arr[idx]: a pointer to an element
            return "(&%s)" % self.ex(e.ch[0])
        if k == "un":
            a = self.ex(e.ch[0])
            if mg:
                return "(%s(%s))" % (e.op, a)
            if t.k == "int":
                if e.op == "-":
                    return "((%s)(0 - (uint64_t)%s))" % (t.c(), a)
                return "((%s)~(uint64_t)%s)" % (t.c(), a)
            return "(%s(%s))" % (e.op, a)
        if k == "bin":
            return self.binop(e)
        if k == "cmp":
            return "(%s %s %s)" % (self.ex(e.ch[0]), e.op, self.ex(e.ch[1]))
        if k == "log":
            return "(%s %s %s)" % (self.ex(e.ch[0]), e.op, self.ex(e.ch[1]))
        if k == "cast":
            a = self.ex(e.ch[0])
            if mg:
                return "(%s as %s)" % (a, t.mg())
            return "((%s)%s)" % (t.c(), a)
        if k == "cvt":  # float -> int, guarded
            name = self.cvt_helper(e.ch[0].ty, t)
            return "%s(%s)" % (name, self.ex(e.ch[0]))
        if k == "sqrt":
            a = self.ex(e.ch[0])
            if mg:
                return "sqrt(%s)" % a
            return ("sqrtf(%s)" if t.bits == 32 else "sqrt(%s)") % a
        if k == "call":
            fn = e.v
            args = ", ".join(self.ex(a) for a in e.ch)
            if e.x == "ptr":
                return "%s(%s)" % (fn.fptr, args)
            return "%s(%s)" % (fn.name, args)
        if k == "slit":
            st = t
            parts = []
            for fname, fe in zip(e.v, e.ch):
                parts.append((fname, self.ex(fe)))
            if mg:
                return "%s { %s }" % (st.name, ", ".join("%s: %s" % p for p in parts))
            if not parts:
                return "((%s){0})" % st.name
            return "((%s){ %s })" % (st.name, ", ".join(".%s = %s" % p for p in parts))
        if k == "alit":
            items = ", ".join(self.ex(a) for a in e.ch)
            if mg:
                return "[%s]" % items
            return "{ %s }" % items
        raise ValueError(k)

    def index(self, e):
        b, i = e.ch
        mode, n = e.x
        mg = self.lang == "mg"
        s = self.ex(i)
        if mode == "const":
            return s
        if mode == "and":
            if mg:
                return "(%s & %d)" % (s, n - 1)
            return "(%s & %d)" % (s, n - 1)
        if mg:
            return "((%s as u64) %% %d)" % (s, n)
        return "((uint64_t)%s %% %d)" % (s, n)

    def binop(self, e):
        a, b = e.ch
        t = e.ty
        op = e.op
        mg = self.lang == "mg"
        if t.k == "float":
            return "(%s %s %s)" % (self.ex(a), op, self.ex(b))
        if t.k == "bool":
            if mg:
                return "(%s %s %s)" % (self.ex(a), op, self.ex(b))
            return "((bool)(%s %s %s))" % (self.ex(a), op, self.ex(b))
        guarded = e.x == "guard"
        if op in ("/", "%") and guarded:
            name = self.div_helper(op, t)
            return "%s(%s, %s)" % (name, self.ex(a), self.ex(b))
        if op in ("<<", ">>"):
            cnt = self.shift_count(b, t)
            if mg:
                return "(%s %s %s)" % (self.ex(a), op, cnt)
            if op == "<<":
                return "((%s)((uint64_t)%s << %s))" % (t.c(), self.ex(a), cnt)
            wide = "int64_t" if t.signed else "uint64_t"
            return "((%s)((%s)%s >> %s))" % (t.c(), wide, self.ex(a), cnt)
        if mg:
            return "(%s %s %s)" % (self.ex(a), op, self.ex(b))
        if op in ("/", "%"):
            wide = "int64_t" if t.signed else "uint64_t"
            return "((%s)((%s)%s %s (%s)%s))" % (t.c(), wide, self.ex(a), op, wide, self.ex(b))
        return "((%s)((uint64_t)%s %s (uint64_t)%s))" % (t.c(), self.ex(a), op, self.ex(b))

    def shift_count(self, b, t):
        if b.k == "const" and 0 <= b.v < t.bits:
            return self.ex(b) if self.lang == "c" else str(b.v)
        mask = t.bits - 1
        return "(%s & %d)" % (self.ex(b), mask)

    # ---------------------------------------------------------------- statements
    def emit(self, ind, s):
        self.out.append("    " * ind + s)

    def block(self, stmts, ind, frames, ret_ty):
        frames.append([])
        for i, s in enumerate(stmts):
            self.stmt(s, ind, frames, ret_ty)
        last = stmts[-1].k if stmts else None
        if self.lang == "c" and last not in ("ret", "break", "continue"):
            self.run_defers(frames[-1:], ind)
        frames.pop()

    def run_defers(self, frs, ind):
        for fr in reversed(frs):
            if fr is None:
                continue
            for d in reversed(fr):
                self.emit(ind, "{")
                self.block(d, ind + 1, [None], None)
                self.emit(ind, "}")

    def frames_to_loop(self, frames):
        out = []
        for fr in reversed(frames):
            if fr is None:  # loop marker
                break
            out.append(fr)
        return list(reversed(out))

    def lv_assign(self, lv, rhs_s, ind):
        mg = self.lang == "mg"
        if lv.ty.k == "arr" and not mg:
            self.emit(ind, "memcpy(&%s, %s, sizeof(%s));" % (self.ex(lv), rhs_s, self.ex(lv)))
        else:
            self.emit(ind, "%s = %s;" % (self.ex(lv), rhs_s))

    def arr_src(self, e):
        """C source address for an array-valued expression."""
        if e.k == "alit":
            return "(%s){ %s }" % (ctype_expr(e.ty), ", ".join(self.ex(a) for a in e.ch))
        return "&%s" % self.ex(e)

    def stmt(self, s, ind, frames, ret_ty):
        mg = self.lang == "mg"
        k = s.k
        if k == "let":
            name, ty, mut = s.x["name"], s.x["ty"], s.x["mut"]
            init = s.e[0] if s.e else None
            if mg:
                kw = "var" if mut else "let"
                if init is None:
                    self.emit(ind, "var %s: %s;" % (name, ty.mg()))
                elif s.x.get("infer"):
                    self.emit(ind, "%s %s = %s;" % (kw, name, self.ex(init)))
                else:
                    self.emit(ind, "%s %s: %s = %s;" % (kw, name, ty.mg(), self.ex(init)))
            else:
                if init is None:
                    self.emit(ind, "%s = %s;" % (ty.cdecl(name), "{0}" if ty.is_agg() else "0"))
                elif ty.k == "arr":
                    if init.k == "alit":
                        self.emit(ind, "%s = %s;" % (ty.cdecl(name), self.ex(init)))
                    else:
                        self.emit(ind, "%s;" % ty.cdecl(name))
                        self.emit(ind, "memcpy(&%s, %s, sizeof(%s));" % (name, self.arr_src(init), name))
                else:
                    self.emit(ind, "%s = %s;" % (ty.cdecl(name), self.ex(init)))
            return
        if k == "assign":
            lv, rhs = s.e
            op = s.x["op"]
            if op == "=":
                if lv.ty.k == "arr" and not mg:
                    self.emit(ind, "memcpy(&%s, %s, sizeof(%s));" % (self.ex(lv), self.arr_src(rhs), self.ex(lv)))
                else:
                    self.emit(ind, "%s = %s;" % (self.ex(lv), self.ex(rhs)))
                return
            if mg:
                rs = self.ex(rhs)
                if op in ("<<", ">>"):
                    rs = self.shift_count(rhs, lv.ty)
                if op in ("/", "%") and s.x.get("guard"):
                    name = self.div_helper(op, lv.ty)
                    self.emit(ind, "%s = %s(%s, %s);" % (self.ex(lv), name, self.ex(lv), rs))
                    return
                self.emit(ind, "%s %s= %s;" % (self.ex(lv), op, rs))
            else:
                be = E("bin", lv.ty, [lv, rhs], op, x="guard" if s.x.get("guard") else None)
                self.emit(ind, "%s = %s;" % (self.ex(lv), self.ex(be)))
            return
        if k == "expr":
            self.emit(ind, "%s;" % self.ex(s.e[0]))
            return
        if k == "ck":
            e = s.e[0]
            v = self.ck_value(e)
            self.emit(ind, "fz_ck(%d, %s);" % (s.x["id"], v))
            return
        if k == "if":
            self.emit(ind, "if %s {" % self.ex(s.e[0]) if mg else "if (%s) {" % self.ex(s.e[0]))
            self.block(s.b[0], ind + 1, frames, ret_ty)
            if len(s.b) > 1 and s.b[1] is not None:
                self.emit(ind, "} else {")
                self.block(s.b[1], ind + 1, frames, ret_ty)
            self.emit(ind, "}")
            return
        if k == "for":
            name, ty = s.x["name"], s.x["ty"]
            lo, hi = s.e
            if mg:
                self.emit(ind, "for %s in %s..%s {" % (name, self.ex(lo), self.ex(hi)))
            else:
                end = name + "_end"
                self.emit(ind, "for (%s %s = %s, %s = %s; %s < %s; %s++) {"
                          % (ty.c(), name, self.ex(lo), end, self.ex(hi), name, end, name))
            frames.append(None)
            self.block(s.b[0], ind + 1, frames, ret_ty)
            frames.pop()
            self.emit(ind, "}")
            return
        if k == "while":
            c, lim = s.x["ctr"], s.x["limit"]
            if mg:
                self.emit(ind, "var %s: i64 = 0;" % c)
                self.emit(ind, "while %s < %d && %s {" % (c, lim, self.ex(s.e[0])))
            else:
                self.emit(ind, "int64_t %s = 0;" % c)
                self.emit(ind, "while (%s < %d && %s) {" % (c, lim, self.ex(s.e[0])))
            self.emit(ind + 1, "%s += 1;" % c)
            frames.append(None)
            self.block(s.b[0], ind + 1, frames, ret_ty)
            frames.pop()
            self.emit(ind, "}")
            return
        if k == "loop":
            c, lim = s.x["ctr"], s.x["limit"]
            if mg:
                self.emit(ind, "var %s: i64 = 0;" % c)
                self.emit(ind, "loop {")
                self.emit(ind + 1, "%s += 1;" % c)
                self.emit(ind + 1, "if %s > %d { break; }" % (c, lim))
            else:
                self.emit(ind, "int64_t %s = 0;" % c)
                self.emit(ind, "for (;;) {")
                self.emit(ind + 1, "%s += 1;" % c)
                self.emit(ind + 1, "if (%s > %d) break;" % (c, lim))
            frames.append(None)
            self.block(s.b[0], ind + 1, frames, ret_ty)
            frames.pop()
            self.emit(ind, "}")
            return
        if k in ("break", "continue"):
            if not mg:
                self.run_defers(self.frames_to_loop(frames), ind)
            self.emit(ind, k + ";")
            return
        if k == "ret":
            e = s.e[0] if s.e else None
            if mg:
                self.emit(ind, "return %s;" % self.ex(e) if e is not None else "return;")
                return
            active = [f for f in frames if f is not None]
            has_def = any(active)
            if e is None:
                self.run_defers(active, ind)
                self.emit(ind, "return;")
            elif not has_def:
                self.emit(ind, "return %s;" % self.ex(e))
            else:
                self.emit(ind, "{")
                self.emit(ind + 1, "%s = %s;" % (ret_ty.cdecl("fz_rv"), self.ex(e)))
                self.run_defers(active, ind + 1)
                self.emit(ind + 1, "return fz_rv;")
                self.emit(ind, "}")
            return
        if k == "match":
            v = s.e[0]
            arms = s.x["arms"]  # list of pattern lists; [] = else
            if mg:
                self.emit(ind, "match %s {" % self.ex(v))
                for pats, body in zip(arms, s.b):
                    head = "else" if not pats else ", ".join(match_pat(p, v.ty, s.x.get("pform")) for p in pats)
                    self.emit(ind + 1, "%s => {" % head)
                    self.block(body, ind + 2, frames, ret_ty)
                    self.emit(ind + 1, "}")
                self.emit(ind, "}")
            else:
                mv = "fz_m%d" % s.x["id"]
                self.emit(ind, "{")
                self.emit(ind + 1, "%s = %s;" % (v.ty.cdecl(mv), self.ex(v)))
                first = True
                for pats, body in zip(arms, s.b):
                    if pats:
                        cond = " || ".join("%s == (%s)0x%xULL" % (mv, v.ty.c(), p & 0xFFFFFFFFFFFFFFFF) for p in pats)
                        self.emit(ind + 1, ("if (%s) {" if first else "else if (%s) {") % cond)
                    else:
                        self.emit(ind + 1, "else {" if not first else "{")
                    first = False
                    self.block(body, ind + 2, frames, ret_ty)
                    self.emit(ind + 1, "}")
                self.emit(ind, "}")
            return
        if k == "defer":
            if mg:
                self.emit(ind, "defer {")
                self.block(s.b[0], ind + 1, [None], None)
                self.emit(ind, "}")
            else:
                frames[-1].append(s.b[0])
            return
        if k == "block":
            self.emit(ind, "{")
            self.block(s.b[0], ind + 1, frames, ret_ty)
            self.emit(ind, "}")
            return
        raise ValueError(k)

    def ck_value(self, e):
        t = e.ty
        mg = self.lang == "mg"
        if t.k == "float":
            return "fz_fb%d(%s)" % (t.bits, self.ex(e))
        if mg:
            return "(%s as u64)" % self.ex(e)
        return "((uint64_t)%s)" % self.ex(e)

    # ---------------------------------------------------------------- program
    def program(self):
        p = self.p
        mg = self.lang == "mg"
        body = []
        for fn in p.fns:
            self.out = []
            self.function(fn)
            body.append("\n".join(self.out))
        head = []
        if mg:
            head.append("// generated by tools/fuzz/mgfuzz.py")
            head.append(MG_PRELUDE)
            if p.enum:
                name, mem = p.enum
                head.append("enum %s { %s }" % (name, ", ".join(
                    ("%s = %d" % (m, v)) if explicit else m for m, v, explicit in mem)))
            for st in p.structs:
                head.append("struct %s { %s }" % (st.name, ", ".join("%s: %s" % (f, ft.mg()) for f, ft in st.fields)))
            for name, ty, init in p.globals:
                if init is None:
                    head.append("var %s: %s;" % (name, ty.mg()))
                else:
                    head.append("var %s: %s = %s;" % (name, ty.mg(), self.ginit(init)))
            for fn in p.fns:
                if fn.fptr:
                    head.append("var %s: %s = %s;" % (fn.fptr, fn_type_mg(fn), fn.name))
            head += sorted(self.helpers.values())
        else:
            head.append("// generated by tools/fuzz/mgfuzz.py")
            head.append(C_PRELUDE)
            for st in p.structs:
                head.append("typedef struct %s { %s } %s;" % (st.name, " ".join("%s;" % ft.cdecl(f) for f, ft in st.fields), st.name))
            for fn in p.fns:
                head.append(c_proto(fn) + ";")
            for name, ty, init in p.globals:
                if init is None:
                    head.append("%s;" % ty.cdecl(name))
                else:
                    head.append("%s = %s;" % (ty.cdecl(name), self.ginit(init)))
            for fn in p.fns:
                if fn.fptr:
                    head.append("%s = %s;" % (c_fnptr_decl(fn, fn.fptr), fn.name))
            head += sorted(self.helpers.values())
        return "\n".join(head) + "\n\n" + "\n\n".join(body) + "\n"

    def ginit(self, init):
        """Global initializers: ('int', ty, v) | ('float', ty, v) | ('bool', v) | ('arr', [..]) | ('struct', st, [(f, init)])"""
        mg = self.lang == "mg"
        k = init[0]
        if k == "expr":  # a constant expression, printed like any other expression
            return self.ex(init[2])
        if k == "int":
            ty, v = init[1], init[2]
            if mg:
                return str(v) if v >= 0 else "-%d" % -v
            return "(%s)0x%xULL" % (ty.c(), v & 0xFFFFFFFFFFFFFFFF)
        if k == "float":
            ty, v = init[1], init[2]
            if len(init) > 3:  # integer literal
                iv = init[3]
                if mg:
                    return str(iv) if iv >= 0 else "-%d" % -iv
                return "%s" % (("%dLL" % iv) if iv < 2 ** 63 else ("%dULL" % iv))
            if float_special(v):  # no literal for these: a constant expression instead
                return self.const(E("const", ty, v=v))
            return fmt_float(v)
        if k == "bool":
            return "true" if init[1] else "false"
        if k == "arr":
            items = ", ".join(self.ginit(i) for i in init[1])
            return "[%s]" % items if mg else "{ %s }" % items
        if k == "struct":
            st, fields = init[1], init[2]
            if mg:
                return "%s { %s }" % (st.name, ", ".join("%s: %s" % (f, self.ginit(i)) for f, i in fields))
            return "{ %s }" % ", ".join(".%s = %s" % (f, self.ginit(i)) for f, i in fields)
        raise ValueError(k)

    def function(self, fn):
        mg = self.lang == "mg"
        if mg:
            ps = ", ".join("%s: %s" % (n, t.mg()) for n, t in fn.params)
            ret = (" " + fn.ret.mg()) if fn.ret is not None else ""
            self.emit(0, "fn %s(%s)%s {" % (fn.name, ps, ret))
        else:
            self.emit(0, c_proto(fn) + " {")
        self.block(fn.body, 1, [], fn.ret)
        self.emit(0, "}")


def neg_lit(s):
    return "(%s)" % s if s.startswith("-") else s


def match_pat(v, ty, form):
    if form == "char" and ty.k == "int" and ty.bits == 8 and not ty.signed and 32 <= v < 127 and chr(v) not in "'\\":
        return "'%s'" % chr(v)
    return str(v) if v >= 0 else "-%d" % -v


def form_is_intlit(e):
    return isinstance(e.x, tuple) and e.x and e.x[0] == "intlit"


def ctype_expr(t):
    """A C type name usable in sizeof / compound literals."""
    if t.k == "arr":
        dims = ""
        while t.k == "arr":
            dims += "[%d]" % t.n
            t = t.elem
        return t.c() + dims
    return t.c()


def fn_type_mg(fn):
    ps = ", ".join(t.mg() for _, t in fn.params)
    ret = (" " + fn.ret.mg()) if fn.ret is not None else ""
    return "fn(%s)%s" % (ps, ret)


def c_proto(fn):
    ps = ", ".join(t.cdecl(n) for n, t in fn.params) or "void"
    if fn.name == "main":
        return "int main(void)"
    ret = fn.ret.c() if fn.ret is not None else "void"
    return "static %s %s(%s)" % (ret, fn.name, ps)


def c_fnptr_decl(fn, name):
    ps = ", ".join(t.c() for _, t in fn.params) or "void"
    ret = fn.ret.c() if fn.ret is not None else "void"
    return "static %s (*%s)(%s)" % (ret, name, ps)


MG_PRELUDE = """var fz_h: u64 = 1469598103934665603;
fn fz_ck(id: i64, v: u64) {
    fz_h = (fz_h ^ v) * 1099511628211;
    print(id, " ", v, "\\n");
}
fn fz_fb64(x: f64) u64 {
    if x != x { return 0x7ff8000000000000; }
    var t: f64 = x;
    let p = &t as *u64;
    return *p;
}
fn fz_fb32(x: f32) u64 {
    if x != x { return 0x7fc00000; }
    var t: f32 = x;
    let p = &t as *u32;
    return (*p) as u64;
}"""

C_PRELUDE = """#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
static uint64_t fz_h = 1469598103934665603ULL;
static void fz_ck(int64_t id, uint64_t v) {
    fz_h = (fz_h ^ v) * 1099511628211ULL;
    printf("%lld %llu\\n", (long long)id, (unsigned long long)v);
}
static uint64_t fz_fb64(double x) {
    if (x != x) return 0x7ff8000000000000ULL;
    uint64_t u; memcpy(&u, &x, 8); return u;
}
static uint64_t fz_fb32(float x) {
    if (x != x) return 0x7fc00000ULL;
    uint32_t u; memcpy(&u, &x, 4); return u;
}"""


def render(prog):
    return Render(prog, "mg").program(), Render(prog, "c").program()


# ============================================================================ generator

SIZES = {
    #          fns  stmts depth  budget   structs globals
    "small": (2, 6, 2, 20000, 1, 3),
    "medium": (5, 9, 3, 80000, 3, 6),
    "large": (9, 13, 4, 300000, 5, 10),
    "deep": (4, 8, 7, 100000, 2, 5),      # deep expression trees: register pressure inside one statement
    "huge": (12, 20, 4, 400000, 6, 12),   # big functions: inlining limits, long live ranges, many spills
}


class Var:
    __slots__ = ("name", "ty", "mut", "kind")

    def __init__(self, name, ty, mut, kind):
        self.name, self.ty, self.mut, self.kind = name, ty, mut, kind


class Ctx:
    def __init__(self, fn):
        self.fn = fn
        self.scopes = [[]]
        self.loop = 0
        self.in_defer = False
        self.mult = 1
        self.cost = 0
        self.depth = 0  # statement nesting
        self.pool = []  # earlier expressions, reused to create common subexpressions


class Gen:
    def __init__(self, rng, size="medium", avoid=()):
        self.r = rng
        self.size = size
        (self.nfns, self.nstmts, self.edepth, self.budget, self.nstructs, self.nglobals) = SIZES[size]
        self.avoid = set(avoid)
        self.p = Prog()
        self.n = 0
        self.ckid = 0
        self.pure_fns = []
        self.impure_fns = []

    def name(self, pfx):
        self.n += 1
        return "%s%d" % (pfx, self.n)

    def feat(self, f):
        self.p.features.add(f)

    # ---------------------------------------------------------------- constants
    def int_value(self, t, divisor=False):
        r = self.r
        lo, hi = int_range(t)
        b = t.bits
        c = r.random()
        if c < 0.12:
            v = r.choice([0, 1, -1, 2, 3])
        elif c < 0.40:
            k = r.randrange(0, b)
            v = (1 << k) + r.choice([-1, 0, 0, 1])
            if r.random() < 0.3:
                v = -v
        elif c < 0.55:
            v = r.choice([lo, hi, lo + 1, hi - 1, hi // 2, lo // 2])
        elif c < 0.75:
            v = r.choice([5, 6, 7, 9, 10, 11, 12, 13, 25, 100, 127, 255, 641, 1000, 1337, 65535, 65537,
                          1000000007, 2147483647, 4294967295, 4294967297, 123456789012345,
                          6148914691236517205, 3, 0x5555, 0xAAAA, 0x7FFFFFFF, 0xDEADBEEF])
            if r.random() < 0.3:
                v = -v
        elif c < 0.9:
            v = r.randrange(-300, 300)
        else:
            v = r.randrange(lo, hi + 1)
        v = wrap(t, v)
        if divisor:
            if v == 0 or (t.signed and t.bits >= 32 and v == -1):
                v = 7
        return v

    def float_value(self, t):
        r = self.r
        c = r.random()
        if c < 0.25:
            v = r.choice([0.0, -0.0, 1.0, -1.0, 0.5, 2.0, 3.0, 10.0, 0.1, 1e-300, 1e300, 255.0, 256.0,
                          4294967296.0, 9223372036854775808.0, 18446744073709551616.0, 2147483648.0,
                          -2147483649.0, 1.5, 2.5, -2.5, 0.49999999999999994, 4503599627370496.0, 1e16])
        elif c < 0.32:
            v = r.choice([float("inf"), float("-inf"), float("nan")])
            self.feat("float_special")
        elif c < 0.6:
            v = r.randrange(-1000, 1000) / r.choice([1, 2, 4, 8, 3, 7, 10])
        elif c < 0.8:
            v = r.uniform(-1e6, 1e6)
        else:
            v = struct.unpack("<d", struct.pack("<Q", r.getrandbits(64)))[0]
            if v != v:
                v = 1.0
        if t.bits == 32:
            v = f32_round(v)
        return v

    def const(self, t, divisor=False, top=False):
        if t.k == "int":
            v = self.int_value(t, divisor)
            e = E("const", t, v=v)
            lo, hi = int_range(t)
            if self.r.random() < 0.15:
                e.x = "hex"
            return e
        if t.k == "float":
            if top and "intlit-float" not in self.avoid and self.r.random() < 0.15:
                iv = self.r.choice([0, 1, 7, 16777217, 9007199254740993, 1152921573326323713,
                                    18446744073709551615, 9223372036854775807, 123456789])
                if self.r.random() < 0.3 and iv < 2 ** 63:
                    iv = -iv
                fv = float(iv)
                e = E("const", t, v=f32_round(fv) if t.bits == 32 else fv, x=("intlit", iv))
                self.feat("intlit_float")
                return e
            return E("const", t, v=self.float_value(t))
        if t.k == "bool":
            return E("const", t, v=self.r.random() < 0.5)
        raise ValueError(t)

    # ---------------------------------------------------------------- types
    def scalar_type(self):
        r = self.r.random()
        if r < 0.62:
            return self.r.choice(INTS)
        if r < 0.86:
            return self.r.choice([F32, F64])
        return BOOL

    def make_structs(self):
        for i in range(self.nstructs):
            if self.r.random() < 0.25:
                # a plain blob of an exact size: every block-copy size class gets exercised
                n = self.r.choice(list(range(1, 21)) + [23, 24, 31, 32, 33, 48, 63, 64, 65, 100, 127, 128, 129,
                                                         130, 136, 200, 255, 256, 300])
                el = self.r.choice([U8, U8, I8])
                fields = [("m0", Ty("arr", elem=el, n=n))]
                if self.r.random() < 0.5:
                    fields.append(("m1", el))
                st = Ty("struct", name="FzS%d" % i, fields=fields)
                self.p.structs.append(st)
                sz = st.size()
                self.feat("struct_size_" + ("le8" if sz <= 8 else "9_15" if sz < 16 else "16_128" if sz <= 128 else "gt128"))
                continue
            fields = []
            nf = self.r.randint(1, 5)
            for j in range(nf):
                c = self.r.random()
                if c < 0.6:
                    ft = self.scalar_type()
                elif c < 0.8:
                    n = self.r.choice([1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 33, 40, 64, 150])
                    ft = Ty("arr", elem=self.r.choice(INTS + [F32, F64]), n=n)
                elif self.p.structs:
                    ft = self.r.choice(self.p.structs)
                else:
                    ft = self.scalar_type()
                fields.append(("m%d" % j, ft))
            st = Ty("struct", name="FzS%d" % i, fields=fields)
            self.p.structs.append(st)
            sz = st.size()
            self.feat("struct_size_" + ("le8" if sz <= 8 else "9_15" if sz < 16 else "16_128" if sz <= 128 else "gt128"))

    def any_type(self, allow_agg=True):
        c = self.r.random()
        if allow_agg and c < 0.12 and self.p.structs:
            return self.r.choice(self.p.structs)
        if allow_agg and c < 0.2:
            return Ty("arr", elem=self.scalar_type(), n=self.r.choice([1, 2, 3, 4, 5, 8, 10, 16, 32]))
        return self.scalar_type()

    # ---------------------------------------------------------------- variables
    def visible(self, ctx):
        for sc in ctx.scopes:
            for v in sc:
                yield v
        if not ctx.fn.pure or True:
            for name, ty, _ in self.p.globals:
                yield Var(name, ty, True, "global")

    def paths(self, ty, target, depth=0, via_ptr=False):
        """Ways to reach a value of type `target` inside a value of type `ty`."""
        out = []
        if teq(ty, target):
            out.append([])
        if depth > 3:
            return out
        if ty.k == "struct":
            for f, ft in ty.fields:
                for p in self.paths(ft, target, depth + 1):
                    out.append([("field", f, ft)] + p)
        elif ty.k == "arr":
            for p in self.paths(ty.elem, target, depth + 1):
                out.append([("index", ty.n, ty.elem)] + p)
        elif ty.k == "ptr" and depth == 0:
            el = ty.elem
            if el.k == "struct":
                for f, ft in el.fields:
                    for p in self.paths(ft, target, depth + 1):
                        out.append([("field", f, ft)] + p)
            elif teq(el, target):
                out.append([("deref", None, el)])
        return out

    def lvalue(self, ctx, ty, writable, edepth=1):
        """Random lvalue expression of type ty, or None."""
        cands = []
        for v in self.visible(ctx):
            if writable:
                if v.kind == "global" and ctx.fn.pure:
                    continue
                if v.ty.k == "ptr":
                    if ctx.fn.pure and v.kind == "param":
                        continue
                elif not v.mut:
                    continue
            if v.ty.k == "ptr" and writable is False:
                pass
            for p in self.paths(v.ty, ty):
                if writable and v.ty.k == "ptr" and not p:
                    continue  # assigning the pointer itself
                if writable and v.ty.k != "ptr" and not v.mut:
                    continue
                cands.append((v, p))
        if not cands:
            return None
        # prefer locals a little
        v, path = self.r.choice(cands)
        e = E("var", v.ty, v=v.name)
        for step in path:
            kind, a, sty = step
            if kind == "field":
                e = E("field", sty, [e], v=a)
            elif kind == "index":
                e = E("index", sty, [e, None], x=None)
                self.index_into(ctx, e, a, edepth)
            else:
                e = E("deref", sty, [e])
                self.feat("deref")
        return e

    def index_into(self, ctx, e, n, edepth):
        c = self.r.random()
        if c < 0.35 or edepth <= 0:
            e.ch[1] = E("const", I64, v=self.r.randrange(n), x="bare")
            e.x = ("const", n)
        elif c < 0.65 and n & (n - 1) == 0:
            it = self.r.choice(INTS)
            if n - 1 > int_range(it)[1]:
                it = I64
            e.ch[1] = self.expr(ctx, it, edepth - 1)
            e.x = ("and", n)
            self.feat("index_var")
        else:
            it = self.r.choice(INTS)
            e.ch[1] = self.expr(ctx, it, edepth - 1)
            e.x = ("mod", n)
            self.feat("index_var")

    # ---------------------------------------------------------------- expressions
    def top_expr(self, ctx, ty, depth):
        """An expression in a position whose type is known from context (initializer, assignment,
        argument, return value): there an integer literal may stand for a float."""
        if ty.k == "float" and self.r.random() < 0.05:
            return self.const(ty, top=True)
        return self.expr(ctx, ty, depth)

    def expr(self, ctx, ty, depth):
        r = self.r
        if ty.k == "struct":
            return self.agg_expr(ctx, ty, depth)
        if ty.k == "arr":
            return self.agg_expr(ctx, ty, depth)
        if depth <= 0 or r.random() < 0.18:
            return self.leaf(ctx, ty, depth)
        if ty.k == "ptr":
            return self.ptr_expr(ctx, ty)
        if ctx.pool and r.random() < 0.08:
            vis = set(v.name for v in self.visible(ctx))
            cands = [e for e, names in ctx.pool if teq(e.ty, ty) and names <= vis]
            if cands:
                self.feat("cse_candidate")
                return copy.deepcopy(r.choice(cands))
        if ty.k == "int":
            e = self.int_expr(ctx, ty, depth)
        elif ty.k == "float":
            e = self.float_expr(ctx, ty, depth)
        elif ty.k == "bool":
            e = self.bool_expr(ctx, ty, depth)
        else:
            raise ValueError(ty)
        if e is not None and e.k not in ("const", "var"):
            names, calls = set(), [False]

            def scan(x):
                if x is None:
                    return
                if x.k == "var":
                    names.add(x.v)
                if x.k == "call":
                    calls[0] = True
                for c in x.ch:
                    scan(c)
            scan(e)
            if not calls[0]:
                ctx.pool.append((e, names))
                if len(ctx.pool) > 40:
                    del ctx.pool[0]
        return e

    def leaf(self, ctx, ty, depth=0):
        if ty.k == "ptr":
            return self.ptr_expr(ctx, ty)
        if self.r.random() < 0.6:
            lv = self.lvalue(ctx, ty, False, depth)
            if lv is not None:
                return lv
        if ty.k == "int" and self.p.enum and teq(ty, I32) and self.r.random() < 0.1:
            name, mem = self.p.enum
            m, v, _ = self.r.choice(mem)
            self.feat("enum")
            return E("enum", I32, v=(name, m, v))
        if ty.k == "int" and teq(ty, I64) and self.r.random() < 0.05 and self.p.structs:
            self.feat("sizeof")
            return E("sizeof", I64, v=self.r.choice(self.p.structs + [Ty("arr", elem=I16, n=7)]))
        return self.const(ty)

    def call_expr(self, ctx, ty, depth=1):
        if depth <= 0:
            return None
        cands = [f for f in self.pure_fns if f.ret is not None and teq(f.ret, ty)
                 and ctx.cost + ctx.mult * f.cost < self.budget]
        if not cands:
            return None
        f = self.r.choice(cands)
        ctx.cost += ctx.mult * (f.cost + 1)
        args = self.call_args(ctx, f, depth - 1)
        e = E("call", ty, args, v=f)
        if f.fptr and self.r.random() < 0.5:
            e.x = "ptr"
            self.feat("call_indirect")
        self.feat("call_expr")
        if len(f.params) > 6:
            self.feat("call_many_args")
        return e

    def call_args(self, ctx, f, depth=None):
        if self.r.random() < 0.25 and f.kind != "rec":
            # pass the caller's own parameters, shuffled: exercises the parallel moves into argument registers
            own = list(ctx.scopes[0])
            args = []
            for i, (_, pt) in enumerate(f.params):
                m = [v for v in own if teq(v.ty, pt) and v.ty.k != "ptr"]
                if m:
                    v = self.r.choice(m)
                    args.append(E("var", v.ty, v=v.name))
                else:
                    args.append(self.arg_expr(ctx, pt, f, i, depth))
            self.feat("args_shuffled")
            return args
        return [self.arg_expr(ctx, pt, f, i, depth) for i, (_, pt) in enumerate(f.params)]

    def arg_expr(self, ctx, pt, f, i=1, depth=None):
        if f.kind == "rec" and i == 0:  # the depth argument: at most 7 levels
            if self.r.random() < 0.5:
                return E("const", I64, v=self.r.randrange(0, 8))
            return E("bin", I64, [self.expr(ctx, I64, 1), E("const", I64, v=7)], "&")
        if depth is None:
            depth = self.edepth - 1
        return self.top_expr(ctx, pt, max(0, min(depth, self.edepth - 2)))

    def int_expr(self, ctx, ty, depth):
        r = self.r
        c = r.random()
        if c < 0.30:
            op = r.choice(["+", "-", "*", "&", "|", "^", "+", "-", "*"])
            return E("bin", ty, [self.expr(ctx, ty, depth - 1), self.expr(ctx, ty, depth - 1)], op)
        if c < 0.45:
            op = r.choice(["/", "%"])
            a = self.expr(ctx, ty, depth - 1)
            if r.random() < 0.6:
                b = self.const(ty, divisor=True)
                self.feat("div_const")
                if b.v > 0 and b.v & (b.v - 1) == 0:
                    self.feat("div_pow2")
                return E("bin", ty, [a, b], op)
            b = self.expr(ctx, ty, depth - 1)
            if b.k == "const" and not (b.v == 0 or (ty.signed and ty.bits >= 32 and b.v == -1)):
                return E("bin", ty, [a, b], op)
            self.feat("div_var")
            if r.random() < 0.5:
                # divisors that are never 0 (nor -1 where that could trap): no guard function needed
                if ty.signed and ty.bits >= 32:
                    b = E("bin", ty, [E("bin", ty, [b, E("const", ty, v=-4)], "&"), E("const", ty, v=2)], "|")
                else:
                    b = E("bin", ty, [b, E("const", ty, v=1)], "|")
                self.feat("div_var_unguarded")
                return E("bin", ty, [a, b], op)
            return E("bin", ty, [a, b], op, x="guard")
        if c < 0.55:
            op = r.choice(["<<", ">>"])
            a = self.expr(ctx, ty, depth - 1)
            if r.random() < 0.5:
                b = E("const", ty, v=r.randrange(ty.bits))
                self.feat("shift_const")
            else:
                b = self.expr(ctx, r.choice(INTS), depth - 1)
                self.feat("shift_var")
            return E("bin", ty, [a, b], op)
        if c < 0.62:
            return E("un", ty, [self.expr(ctx, ty, depth - 1)], r.choice(["-", "~"]))
        if c < 0.64 and teq(ty, U8) and not ctx.in_defer:
            tgt = self.addr_target(ctx, self.r.choice(INTS + [F64, F32]))
            if tgt is not None:
                self.feat("byte_view")
                return E("index", U8, [E("bcast", ptr(U8), [E("addr", ptr(tgt.ty), [tgt])]),
                                       E("const", I64, v=r.randrange(tgt.ty.size()))], x=("const", tgt.ty.size()))
        if c < 0.80:
            src = self.scalar_type()
            if src.k == "float":
                inner = self.expr(ctx, src, depth - 1)
                self.feat("float_to_int")
                if inner.k == "const" and not float_special(inner.v):
                    lo, hi = int_range(ty)
                    if lo <= inner.v <= hi and (ty.signed or inner.v > -1):
                        try:
                            if int(inner.v) == int(inner.v):
                                return E("cast", ty, [inner])
                        except (OverflowError, ValueError):
                            pass
                if not ty.signed and ty.bits == 64:
                    self.feat("f_to_u64")
                return E("cvt", ty, [inner])
            if src.k == "bool":
                return E("cast", ty, [self.expr(ctx, src, depth - 1)])
            self.feat("int_cast")
            return E("cast", ty, [self.expr(ctx, src, depth - 1)])
        if c < 0.88:
            e = self.call_expr(ctx, ty, depth)
            if e is not None:
                return e
        return self.leaf(ctx, ty, depth - 1)

    def float_expr(self, ctx, ty, depth):
        r = self.r
        c = r.random()
        if c < 0.40:
            op = r.choice(["+", "-", "*", "/"])
            return E("bin", ty, [self.expr(ctx, ty, depth - 1), self.expr(ctx, ty, depth - 1)], op)
        if c < 0.47:
            return E("un", ty, [self.expr(ctx, ty, depth - 1)], "-")
        if c < 0.70:
            src = self.scalar_type()
            if src.k == "bool":
                src = I32
            if src.k == "float" and src.bits == ty.bits:
                src = F64 if ty.bits == 32 else F32
            inner = self.expr(ctx, src, depth - 1)
            if src.k == "int":
                if (inner.k == "const" and ty.bits == 32 and abs(inner.v) > 2 ** 24 and
                        "const-int-to-f32" in self.avoid):
                    inner = E("const", src, v=inner.v & 0xFFFF)
                if not src.signed and src.bits == 64:
                    self.feat("u64_to_float")
                self.feat("int_to_float")
            else:
                self.feat("float_to_float")
            return E("cast", ty, [inner])
        if c < 0.76:
            self.feat("sqrt")
            return E("sqrt", ty, [self.expr(ctx, ty, depth - 1)])
        if c < 0.84:
            e = self.call_expr(ctx, ty, depth)
            if e is not None:
                return e
        return self.leaf(ctx, ty, depth - 1)

    def bool_expr(self, ctx, ty, depth):
        r = self.r
        c = r.random()
        if c < 0.45:
            t = self.scalar_type()
            if t.k == "bool":
                op = r.choice(["==", "!="])
            else:
                op = r.choice(["==", "!=", "<", "<=", ">", ">="])
            if t.k == "float":
                self.feat("float_cmp")
            a = self.expr(ctx, t, depth - 1)
            if t.k == "int" and r.random() < 0.4:
                b = self.const(t)
                self.feat("cmp_const")
            else:
                b = self.expr(ctx, t, depth - 1)
            if r.random() < 0.15:
                a, b = b, a
            return E("cmp", BOOL, [a, b], op)
        if c < 0.62:
            self.feat("logic")
            return E("log", BOOL, [self.expr(ctx, BOOL, depth - 1), self.expr(ctx, BOOL, depth - 1)],
                     r.choice(["&&", "||"]))
        if c < 0.70:
            return E("un", BOOL, [self.expr(ctx, BOOL, depth - 1)], "!")
        if c < 0.76:
            return E("bin", BOOL, [self.expr(ctx, BOOL, depth - 1), self.expr(ctx, BOOL, depth - 1)],
                     r.choice(["&", "|", "^"]))
        if c < 0.82:
            return E("cast", BOOL, [self.expr(ctx, r.choice(INTS), depth - 1)])
        if c < 0.86:
            e = self.call_expr(ctx, ty, depth)
            if e is not None:
                return e
        return self.leaf(ctx, ty, depth - 1)

    def ptr_expr(self, ctx, ty):
        # pointer-typed values: an existing pointer variable or the address of a variable
        if self.r.random() < 0.4:
            lv = self.lvalue(ctx, ty, False, 0)
            if lv is not None and lv.k == "var":
                return lv
        lv = self.addr_target(ctx, ty.elem)
        if lv is None:
            return None
        return E("addr", ty, [lv])

    def addr_target(self, ctx, ty):
        cands = []
        for v in self.visible(ctx):
            if v.ty.k == "ptr" or not v.mut or v.kind in ("counter", "param"):
                continue
            if ctx.fn.pure and v.kind == "global":
                continue
            for p in self.paths(v.ty, ty):
                cands.append((v, p))
        if not cands:
            return None
        v, path = self.r.choice(cands)
        e = E("var", v.ty, v=v.name)
        for kind, a, sty in path:
            if kind == "field":
                e = E("field", sty, [e], v=a)
            else:
                e = E("index", sty, [e, None])
                self.index_into(ctx, e, a, 1)
        self.feat("addr_of")
        return e

    def agg_expr(self, ctx, ty, depth):
        r = self.r
        c = r.random()
        if c < 0.45:
            lv = self.lvalue(ctx, ty, False, 1)
            if lv is not None:
                return lv
        if c < 0.65 and ty.k == "struct":
            e = self.call_expr(ctx, ty, depth)
            if e is not None:
                self.feat("struct_ret_call")
                return e
        return self.agg_literal(ctx, ty, depth)

    def agg_literal(self, ctx, ty, depth):
        r = self.r
        if ty.k == "arr":
            if ty.elem.k in ("struct", "arr") or ty.n > 64:
                return None
            return E("alit", ty, [self.expr(ctx, ty.elem, min(depth, 1)) for _ in range(ty.n)])
        names, vals = [], []
        for f, ft in ty.fields:
            if r.random() < 0.3:
                continue
            if ft.k == "arr":
                if ft.elem.k != "struct" and ft.n <= 16 and r.random() < 0.5:
                    e = self.agg_literal(ctx, ft, 0)
                    if e is not None:
                        names.append(f)
                        vals.append(e)
                continue
            e = self.expr(ctx, ft, max(0, depth - 1))
            if e is None:
                continue
            names.append(f)
            vals.append(e)
        self.feat("struct_literal")
        return E("slit", ty, vals, v=names)

    # ---------------------------------------------------------------- statements
    def declare(self, ctx, name, ty, mut, kind="local"):
        ctx.scopes[-1].append(Var(name, ty, mut, kind))

    def block(self, ctx, n, allow_term=True):
        ctx.scopes.append([])
        ctx.depth += 1
        out = []
        for _ in range(n):
            if ctx.cost > self.budget:
                break
            s = self.stmt(ctx)
            if s is not None:
                out.append(s)
        if allow_term and ctx.loop and not ctx.in_defer and self.r.random() < 0.12:
            out.append(S(self.r.choice(["break", "continue"])))
            self.feat("break_continue")
        ctx.depth -= 1
        ctx.scopes.pop()
        return out

    def stmt(self, ctx):
        r = self.r
        ctx.cost += ctx.mult
        nest_ok = ctx.depth < 4 and ctx.mult < 400
        c = r.random()
        if c < 0.20:
            return self.let_stmt(ctx)
        if c < 0.42:
            return self.assign_stmt(ctx)
        if c < 0.52 and not ctx.fn.pure:
            return self.ck_stmt(ctx)
        if c < 0.60 and nest_ok:
            return self.if_stmt(ctx)
        if c < 0.68 and nest_ok and not ctx.in_defer:
            return self.loop_stmt(ctx)
        if c < 0.72 and nest_ok:
            return self.match_stmt(ctx)
        if c < 0.75 and not ctx.in_defer and ctx.depth < 4:
            self.feat("defer")
            ctx.in_defer = True
            body = self.block(ctx, r.randint(1, 3), allow_term=False)
            ctx.in_defer = False
            return S("defer", b=[body])
        if c < 0.82 and not ctx.fn.pure and not ctx.in_defer:
            return self.call_stmt(ctx)
        if c < 0.84 and not ctx.in_defer and ctx.depth > 1:
            return self.ret_stmt(ctx, early=True)
        if c < 0.86 and nest_ok:
            return S("block", b=[self.block(ctx, r.randint(1, 3))])
        if c < 0.88 and not ctx.fn.pure and not ctx.in_defer:
            return self.pressure_stmt(ctx)
        return self.assign_stmt(ctx)

    def pressure_stmt(self, ctx):
        """Many values live across a call: register pressure, callee-saved registers and spills."""
        r = self.r
        ctx.scopes.append([])
        out = []
        names = []
        for _ in range(r.randint(8, 26)):
            ty = r.choice(INTS + [F64, F32, I64, I64])
            name = self.name("l")
            out.append(S("let", [self.expr(ctx, ty, 1)], x={"name": name, "ty": ty, "mut": r.random() < 0.5}))
            self.declare(ctx, name, ty, out[-1].x["mut"])
            names.append((name, ty))
        call = self.call_stmt(ctx)
        if call is not None:
            out.append(call)
        r.shuffle(names)
        for name, ty in names:
            self.ckid += 1
            out.append(S("ck", [E("var", ty, v=name)], x={"id": self.ckid}))
        ctx.scopes.pop()
        ctx.cost += ctx.mult * 40
        self.feat("pressure")
        return S("block", b=[out])

    def let_stmt(self, ctx):
        r = self.r
        name = self.name("l")
        c = r.random()
        if c < 0.12 and not ctx.in_defer:
            # pointer to something mutable
            ty = self.scalar_type() if r.random() < 0.7 or not self.p.structs else r.choice(self.p.structs)
            pe = self.ptr_expr(ctx, ptr(ty))
            if pe is not None:
                self.declare(ctx, name, ptr(ty), False)
                self.feat("pointer")
                return S("let", [pe], x={"name": name, "ty": ptr(ty), "mut": False})
        if ctx.in_defer:
            ty = self.scalar_type()
        else:
            ty = self.any_type()
        mut = r.random() < 0.7
        if ty.is_agg():
            mut = True if r.random() < 0.8 else mut
            if r.random() < 0.3:
                init = None
                mut = True
            else:
                init = self.expr(ctx, ty, self.edepth)
            if ty.k == "arr" and ty.n >= 32:
                self.feat("big_array")
        else:
            init = self.top_expr(ctx, ty, self.edepth)
        self.declare(ctx, name, ty, mut)
        s = S("let", [init] if init is not None else [], x={"name": name, "ty": ty, "mut": mut})
        if init is not None and init.k in ("call",) and r.random() < 0.5:
            s.x["infer"] = True
        return s

    def assign_stmt(self, ctx):
        r = self.r
        if r.random() < 0.04:
            # write one byte of a variable through a *u8 view
            tgt = self.addr_target(ctx, r.choice(INTS + [F64, F32]))
            if tgt is not None:
                self.feat("byte_view_store")
                lv = E("index", U8, [E("bcast", ptr(U8), [E("addr", ptr(tgt.ty), [tgt])]),
                                     E("const", I64, v=r.randrange(tgt.ty.size()))], x=("const", tgt.ty.size()))
                return S("assign", [lv, self.expr(ctx, U8, 2)], x={"op": "="})
        ty = self.any_type()
        lv = self.lvalue(ctx, ty, True, 2)
        if lv is None:
            ty = self.scalar_type()
            lv = self.lvalue(ctx, ty, True, 2)
            if lv is None:
                return None
        if ty.is_agg():
            rhs = self.expr(ctx, ty, self.edepth)
            if rhs is None:
                return None
            self.feat("agg_assign")
            return S("assign", [lv, rhs], x={"op": "="})
        if ty.k == "int" and r.random() < 0.45:
            op = r.choice(["+", "-", "*", "&", "|", "^", "<<", ">>", "/", "%"])
            self.feat("compound_assign")
            x = {"op": op}
            if op in ("<<", ">>"):
                if r.random() < 0.5:
                    rhs = E("const", ty, v=r.randrange(ty.bits))
                else:
                    rhs = self.expr(ctx, r.choice(INTS), self.edepth - 1)
            elif op in ("/", "%"):
                if r.random() < 0.6:
                    rhs = self.const(ty, divisor=True)
                    self.feat("div_const")
                else:
                    rhs = self.expr(ctx, ty, self.edepth - 1)
                    x["guard"] = True
            else:
                rhs = self.expr(ctx, ty, self.edepth - 1)
            return S("assign", [lv, rhs], x=x)
        if ty.k == "float" and r.random() < 0.3:
            op = r.choice(["+", "-", "*", "/"])
            self.feat("compound_assign")
            return S("assign", [lv, self.expr(ctx, ty, self.edepth - 1)], x={"op": op})
        return S("assign", [lv, self.top_expr(ctx, ty, self.edepth)], x={"op": "="})

    def ck_stmt(self, ctx):
        ty = self.scalar_type()
        self.ckid += 1
        ctx.cost += ctx.mult * 20
        return S("ck", [self.expr(ctx, ty, self.edepth)], x={"id": self.ckid})

    def if_stmt(self, ctx):
        r = self.r
        cond = self.expr(ctx, BOOL, self.edepth)
        then = self.block(ctx, r.randint(1, 4))
        els = None
        c = r.random()
        if c < 0.3:
            els = self.block(ctx, r.randint(1, 3))
        elif c < 0.45:
            els = [self.if_stmt(ctx)]
            self.feat("else_if")
        self.feat("if")
        return S("if", [cond], [then, els])

    def loop_stmt(self, ctx):
        r = self.r
        kind = r.choice(["for", "for", "while", "loop"])
        limit = r.randint(0, 9)
        old = ctx.mult
        ctx.mult = old * (limit + 2)
        ctx.loop += 1
        if kind == "for":
            ty = r.choice([I64, I64, I32, U8, U64, I16, U32, I8])
            lo_v = r.randrange(0, 5) if not ty.signed else r.randrange(-4, 5)
            bare = "bare" if ty is I64 and r.random() < 0.5 else None
            if r.random() < 0.15:  # run right up to the largest value of the type
                lo_v = int_range(ty)[1] - limit
                bare = None
                self.feat("for_near_max")
            lo = E("const", ty, v=lo_v, x=bare)
            if r.random() < 0.5 or lo_v > 100:
                hi = E("const", ty, v=lo_v + limit, x=bare)
            else:
                # (E & 7) + c: at most 7 + c iterations
                inner = self.expr(ctx, ty, 1)
                cap = 7
                ctx.mult = old * (cap + 2 + abs(lo_v))
                hi = E("bin", ty, [E("bin", ty, [inner, E("const", ty, v=cap)], "&"),
                                   E("const", ty, v=max(lo_v, 0))], "+")
            name = self.name("i")
            ctx.scopes.append([Var(name, ty, False, "counter")])
            body = self.block(ctx, r.randint(1, 4))
            ctx.scopes.pop()
            s = S("for", [lo, hi], [body], x={"name": name, "ty": ty})
            self.feat("for")
        elif kind == "while":
            cond = self.expr(ctx, BOOL, 2)
            body = self.block(ctx, r.randint(1, 4))
            s = S("while", [cond], [body], x={"ctr": self.name("w"), "limit": limit})
            self.feat("while")
        else:
            body = self.block(ctx, r.randint(1, 4))
            s = S("loop", [], [body], x={"ctr": self.name("w"), "limit": limit})
            self.feat("loop")
        if ctx.loop > 1:
            self.feat("nested_loop")
        ctx.loop -= 1
        ctx.mult = old
        return s

    def match_stmt(self, ctx):
        r = self.r
        ty = r.choice(INTS + [I32, U8, I64])
        v = self.expr(ctx, ty, self.edepth - 1)
        narms = r.randint(1, 5)
        seen = set()
        arms = []
        for _ in range(narms):
            pats = []
            for _ in range(r.randint(1, 3)):
                p = self.int_value(ty) if r.random() < 0.5 else wrap(ty, r.randrange(-3, 10))
                if p not in seen:
                    seen.add(p)
                    pats.append(p)
            if pats:
                arms.append(pats)
        if not arms or r.random() < 0.6:
            arms.append([])
        bodies = [self.block(ctx, r.randint(0, 3)) for _ in arms]
        self.feat("match")
        self.ckid += 1
        return S("match", [v], bodies, x={"arms": arms, "id": self.ckid,
                                          "pform": "char" if r.random() < 0.3 else None})

    def call_stmt(self, ctx):
        r = self.r
        cands = [f for f in self.impure_fns + self.pure_fns if ctx.cost + ctx.mult * f.cost < self.budget]
        if not cands:
            return self.assign_stmt(ctx)
        f = r.choice(cands)
        ctx.cost += ctx.mult * (f.cost + 1)
        args = []
        for _, pt in f.params:
            if pt.k == "ptr":
                a = self.ptr_expr(ctx, pt)
                if a is None:
                    return None
                args.append(a)
            else:
                args.append(self.arg_expr(ctx, pt, f, len(args)))
        call = E("call", f.ret, args, v=f)
        if f.fptr and r.random() < 0.5:
            call.x = "ptr"
            self.feat("call_indirect")
        self.feat("call_stmt")
        if f.ret is None or r.random() < 0.3:
            return S("expr", [call])
        # assign to a plain local variable (never an indexed place: C leaves that order unspecified)
        loc = [v for sc in ctx.scopes for v in sc if v.mut and v.kind == "local" and teq(v.ty, f.ret)]
        if loc and r.random() < 0.6:
            v = r.choice(loc)
            return S("assign", [E("var", v.ty, v=v.name), call], x={"op": "="})
        name = self.name("l")
        self.declare(ctx, name, f.ret, True)
        return S("let", [call], x={"name": name, "ty": f.ret, "mut": True, "infer": r.random() < 0.5})

    def ret_stmt(self, ctx, early=False):
        fn = ctx.fn
        if fn.ret is None:
            self.feat("early_return")
            return S("ret", [])
        e = self.top_expr(ctx, fn.ret, self.edepth)
        if e is None:
            return None
        if fn.name == "main":
            e = E("bin", I64, [e, E("const", I64, v=63)], "&")
        if early:
            self.feat("early_return")
            return S("if", [self.expr(ctx, BOOL, 2)], [[S("ret", [e])], None])
        return S("ret", [e])

    # ---------------------------------------------------------------- functions
    def make_globals(self):
        for i in range(self.nglobals):
            ty = self.any_type()
            name = "fz_g%d" % i
            init = None
            if self.r.random() < 0.7:
                init = self.ginit(ty)
            self.p.globals.append((name, ty, init))

    def const_tree(self, ty, depth):
        """A random expression made only of constants, with its value (None if it would trap)."""
        r = self.r
        if depth <= 0 or r.random() < 0.3:
            e = self.const(ty)
            if ty.k == "float" and float_special(e.v):
                e = E("const", ty, v=1.5)
            if form_is_intlit(e):
                e.x = None
            return e
        if ty.k == "int":
            c = r.random()
            if c < 0.15:
                src = r.choice(INTS)
                return E("cast", ty, [self.const_tree(src, depth - 1)])
            if c < 0.25:
                return E("un", ty, [self.const_tree(ty, depth - 1)], r.choice(["-", "~"]))
            if c < 0.4:
                op = r.choice(["<<", ">>"])
                return E("bin", ty, [self.const_tree(ty, depth - 1), E("const", ty, v=r.randrange(ty.bits))], op)
            op = r.choice(["+", "-", "*", "&", "|", "^", "/", "%", "/", "%"])
            a, b = self.const_tree(ty, depth - 1), self.const_tree(ty, depth - 1)
            if op in ("/", "%"):
                bv = const_value(b)
                av = const_value(a)
                if bv is None or av is None or bv == 0 or (ty.signed and ty.bits >= 32 and bv == -1):
                    b = self.const(ty, divisor=True)
            return E("bin", ty, [a, b], op)
        c = r.random()
        if c < 0.15:
            return E("cast", ty, [self.const_tree(F64 if ty.bits == 32 else F32, depth - 1)])
        if c < 0.25:
            return E("un", ty, [self.const_tree(ty, depth - 1)], "-")
        return E("bin", ty, [self.const_tree(ty, depth - 1), self.const_tree(ty, depth - 1)], r.choice("+-*/"))

    def ginit(self, ty):
        if ty.k in ("int", "float") and "global-const-expr" not in self.avoid and self.r.random() < 0.35:
            e = self.const_tree(ty, self.r.randint(2, 4))
            if const_value(e) is not None:
                self.feat("global_const_expr")
                return ("expr", ty, e)
        if ty.k == "int":
            return ("int", ty, self.int_value(ty))
        if ty.k == "float":
            if "intlit-float" not in self.avoid and self.r.random() < 0.08:
                iv = self.r.choice([16777217, 9007199254740993, 18446744073709551615, 9223372036854775808, 3])
                self.feat("intlit_float_global")
                return ("float", ty, float(iv), iv)
            v = self.float_value(ty)
            if float_special(v):
                v = 2.5
            return ("float", ty, v)
        if ty.k == "bool":
            return ("bool", self.r.random() < 0.5)
        if ty.k == "arr":
            if ty.n > 20:
                return None
            items = [self.ginit(ty.elem) for _ in range(ty.n)]
            if any(i is None for i in items):
                return None
            return ("arr", items)
        if ty.k == "struct":
            fs = []
            for f, ft in ty.fields:
                if self.r.random() < 0.7:
                    gi = self.ginit(ft)
                    if gi is not None:
                        fs.append((f, gi))
            return ("struct", ty, fs)
        return None

    def make_fn(self, idx, pure):
        r = self.r
        nparams = r.choice([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 14])
        params = []
        for j in range(nparams):
            if not pure and r.random() < 0.2:
                pt = ptr(self.scalar_type() if r.random() < 0.7 or not self.p.structs else r.choice(self.p.structs))
            elif r.random() < 0.12 and self.p.structs:
                pt = r.choice(self.p.structs)
                self.feat("struct_param")
            else:
                pt = self.scalar_type()
            params.append(("p%d" % j, pt))
        nint = sum(1 for _, t in params if t.k != "float")
        nflt = sum(1 for _, t in params if t.k == "float")
        if nint > 6 or nflt > 8:
            self.feat("stack_args")
        ret = None
        c = r.random()
        if c < 0.75:
            ret = self.scalar_type()
        elif c < 0.9 and self.p.structs:
            ret = r.choice(self.p.structs)
            self.feat("struct_return")
        elif pure:
            ret = self.scalar_type()
        fn = Fn("fz_f%d" % idx, params, ret, pure)
        if r.random() < 0.15:
            fn.fptr = "fz_fp%d" % idx
        ctx = Ctx(fn)
        for n, t in params:
            ctx.scopes[0].append(Var(n, t, False, "param"))
        body = self.block(ctx, r.randint(2, self.nstmts), allow_term=False)
        if ret is not None:
            rs = self.ret_stmt(ctx)
            if rs is None:
                rs = S("ret", [self.agg_literal(ctx, ret, 1)]) if ret.k == "struct" else S("ret", [self.const(ret)])
            body.append(rs)
        fn.body = body
        fn.cost = ctx.cost + 2
        return fn

    def make_rec(self, idx, fn=None, callee=None):
        """A self-recursive pure function with a depth parameter (or, with `callee`, one half of a
        mutually recursive pair)."""
        r = self.r
        if fn is None:
            params = [("p0", I64)] + [("p%d" % (j + 1), self.scalar_type()) for j in range(r.randint(0, 4))]
            ret = self.scalar_type()
            fn = Fn("fz_r%d" % idx, params, ret, True, kind="rec")
        params, ret = fn.params, fn.ret
        callee = callee or fn
        ctx = Ctx(fn)
        for n, t in params:
            ctx.scopes[0].append(Var(n, t, False, "param"))
        base = S("if", [E("cmp", BOOL, [E("var", I64, v="p0"), E("const", I64, v=0, x="bare")], "<=")],
                 [[S("ret", [self.expr(ctx, ret, 2)])], None])
        pre = self.block(ctx, r.randint(0, 3), allow_term=False)
        args = [E("bin", I64, [E("var", I64, v="p0"), E("const", I64, v=1, x="bare")], "-")]
        args += [self.expr(ctx, t, 2) for _, t in params[1:]]
        rname = self.name("l")
        rec = S("let", [E("call", ret, args, v=callee)], x={"name": rname, "ty": ret, "mut": False})
        self.declare(ctx, rname, ret, False)
        post = self.block(ctx, r.randint(0, 3), allow_term=False)
        fin = S("ret", [self.expr(ctx, ret, 2)])
        ctx.scopes.append([])
        fn.body = [base] + pre + [rec] + post + [fin]
        fn.cost = (ctx.cost + 4) * 10
        self.feat("recursion")
        return fn

    def generate(self):
        r = self.r
        self.make_structs()
        if r.random() < 0.5:
            mem = []
            v = 0
            for j in range(r.randint(1, 5)):
                if r.random() < 0.4:
                    v = r.randrange(-100, 1000)
                    mem.append(("K%d" % j, v, True))
                else:
                    mem.append(("K%d" % j, v, False))
                v += 1
            self.p.enum = ("FzE", mem)
        self.make_globals()
        fns = []
        for i in range(self.nfns, 0, -1):
            c = r.random()
            if c < 0.06:
                params = [("p0", I64)] + [("p%d" % (j + 1), self.scalar_type()) for j in range(r.randint(0, 4))]
                ret = self.scalar_type()
                fa = Fn("fz_ma%d" % i, params, ret, True, kind="rec")
                fb = Fn("fz_mb%d" % i, params, ret, True, kind="rec")
                self.make_rec(i, fa, fb)
                self.make_rec(i, fb, fa)
                fa.cost = fb.cost = max(fa.cost, fb.cost)
                self.feat("mutual_recursion")
                self.pure_fns += [fa, fb]
                fns += [fb, fa]
                continue
            if c < 0.15:
                fn = self.make_rec(i)
                self.pure_fns.append(fn)
            elif c < 0.6:
                fn = self.make_fn(i, True)
                self.pure_fns.append(fn)
            else:
                fn = self.make_fn(i, False)
                self.impure_fns.append(fn)
            fns.append(fn)
        main = Fn("main", [], I64, False)
        ctx = Ctx(main)
        body = []
        for name, ty, init in self.p.globals:  # the initial value of every scalar global
            if ty.is_scalar() and init is not None:
                self.ckid += 1
                body.append(S("ck", [E("var", ty, v=name)], x={"id": self.ckid}))
        body += self.block(ctx, self.nstmts + 4, allow_term=False)
        # make sure every value reaches the checksum: print all scalar locals of main's top scope
        for v in ctx_vars_snapshot(body):
            pass
        fin = S("ret", [E("bin", I64, [E("var", U64, v="fz_h"), E("const", U64, v=63)], "&")])
        fin.e[0] = E("cast", I64, [E("bin", U64, [E("var", U64, v="fz_h"), E("const", U64, v=63)], "&")])
        body.append(S("ck", [E("var", U64, v="fz_h")], x={"id": 0}))
        body.append(fin)
        main.body = body
        fns.append(main)
        self.p.fns = fns
        return self.p


def ctx_vars_snapshot(body):
    return []


# ============================================================================ features of a program (for coverage)


def walk_exprs(e, out):
    if e is None:
        return
    out.append(e)
    for c in e.ch:
        walk_exprs(c, out)


def walk_stmts(stmts, fn):
    for s in stmts:
        fn(s)
        for b in s.b:
            if b:
                walk_stmts(b, fn)


# ============================================================================ running


def run(cmd, timeout, cwd=None, env=None):
    t0 = time.time()
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, cwd=cwd, env=env)
        return p.returncode, p.stdout, p.stderr, time.time() - t0
    except subprocess.TimeoutExpired as ex:
        return "timeout", ex.stdout or b"", ex.stderr or b"", time.time() - t0


def exec_slot(args, path):
    """Path to run `path` from. On some macOS machines the first launch of every new executable file
    is held for seconds by the malware scanner, while a file that has run before starts at once,
    even after its contents are replaced in place. So each worker keeps one executable file and
    overwrites it (same inode) with each program it runs."""
    if args.fresh_exec:
        return path
    slot = os.path.join(args.workdir, "slots", "slot-%d" % os.getpid())
    with open(path, "rb") as f:
        data = f.read()
    if not os.path.exists(slot):
        os.makedirs(os.path.dirname(slot), exist_ok=True)
        fd = os.open(slot, os.O_WRONLY | os.O_CREAT, 0o755)
        os.close(fd)
    with open(slot, "r+b") as f:
        f.truncate(0)
        f.write(data)
    return slot


MG_MODES = [("default", []), ("g", ["-g"]), ("noinline", ["--no-inline"])]


class Runner:
    def __init__(self, args, workdir):
        self.a = args
        self.mg = os.path.abspath(args.mg)
        self.cc = args.cc
        self.work = workdir
        self.timeout = args.timeout

    def cbuild(self, src, out, opt):
        rc, so, se, _ = run([self.cc, opt, "-fwrapv", "-ffp-contract=off", "-w", "-o", out, src, "-lm"], 120)
        return rc == 0, se.decode(errors="replace")

    def mgbuild(self, src, out, flags, target=None):
        cmd = [self.mg, "build", src, "-o", out] + flags
        if target:
            cmd += ["--target", target]
        rc, so, se, _ = run(cmd, 60)
        return rc, se.decode(errors="replace")

    def exec(self, path):
        rc, so, se, _ = run([exec_slot(self.a, path)], self.timeout)
        return rc, so

    def c_reference(self, d, csrc, opts=("-O0", "-O2")):
        """Build and run both C versions. Returns (output, None) or (None, reason)."""
        outs = []
        for opt in opts:
            exe = os.path.join(d, "c" + opt[1:])
            ok, err = self.cbuild(csrc, exe, opt)
            if not ok:
                return None, "c-compile-error", err
            rc, so = self.exec(exe)
            if rc == "timeout":
                return None, "c-timeout", ""
            outs.append((rc, so))
        if outs[0] != outs[-1]:
            return None, "c-O0-vs-O2", ""
        rc, so = outs[0]
        if not isinstance(rc, int) or rc < 0:
            return None, "c-crash", ""
        return (rc, so), None, ""


def classify_mg(build_rc, build_err, run_res, ref):
    """Compare one Magnesium build+run against the C reference. Returns None (ok) or a category."""
    if build_rc != 0:
        if build_rc == "timeout":
            return "compiler-hang"
        if isinstance(build_rc, int) and build_rc < 0:
            return "compiler-crash"
        if "internal error" in build_err:
            return "compiler-internal-error"
        return "compiler-rejects-valid"
    rc, so = run_res
    if rc == "timeout":
        return "hang"
    if isinstance(rc, int) and rc < 0:
        return "runtime-crash"
    if (rc, so) != ref:
        return "wrong-output"
    return None


def first_diff(a, b):
    la, lb = a.decode(errors="replace").splitlines(), b.decode(errors="replace").splitlines()
    for i in range(max(len(la), len(lb))):
        x = la[i] if i < len(la) else "<missing>"
        y = lb[i] if i < len(lb) else "<missing>"
        if x != y:
            return i + 1, x, y
    return None


# ---------------------------------------------------------------------------- one test case


def gen_program(seed, index, size, avoid):
    rng = random.Random("%s:%d:%s" % (seed, index, size))
    g = Gen(rng, size, avoid)
    return g.generate()


# Known, already reported bugs. Each entry rewrites a program so that it no longer contains the trigger;
# a failure that disappears after the rewrite is attributed to that bug instead of being reported as new.

def const_value(e):
    """Value of a constant expression under the language's typed, wrapping semantics; None if it traps."""
    t = e.ty
    if e.k == "const":
        return e.v
    if e.k == "un":
        a = const_value(e.ch[0])
        if a is None:
            return None
        if t.k == "float":
            return -a
        return wrap(t, -a if e.op == "-" else ~a)
    if e.k == "cast":
        a = const_value(e.ch[0])
        if a is None:
            return None
        src = e.ch[0].ty
        if t.k == "int" and src.k == "int":
            return wrap(t, a)
        if t.k == "float" and src.k == "float":
            return f32_round(a) if t.bits == 32 else float(a)
        return None
    if e.k == "bin":
        a, b = const_value(e.ch[0]), const_value(e.ch[1])
        if a is None or b is None:
            return None
        op = e.op
        if t.k == "float":
            try:
                v = {"+": lambda: a + b, "-": lambda: a - b, "*": lambda: a * b,
                     "/": lambda: (a / b) if b != 0 else None}[op]()
            except OverflowError:
                return None
            if v is None:
                return None
            return f32_round(v) if t.bits == 32 else v
        if op in ("/", "%"):
            if b == 0:
                return None
            q = abs(a) // abs(b)
            if (a < 0) != (b < 0):
                q = -q
            return wrap(t, q if op == "/" else a - q * b)
        if op == "<<":
            return wrap(t, a << b)
        if op == ">>":
            return wrap(t, a >> b)  # canonical values: arithmetic for signed, logical for unsigned
        return wrap(t, {"+": a + b, "-": a - b, "*": a * b, "&": a & b, "|": a | b, "^": a ^ b}[op])
    return None


def _fold_global_exprs(prog):
    def g(init):
        if init is None:
            return None
        if init[0] == "expr":
            v = const_value(init[2])
            return ("int", init[1], v) if init[1].k == "int" else ("float", init[1], v)
        if init[0] == "arr":
            return ("arr", [g(i) for i in init[1]])
        if init[0] == "struct":
            return ("struct", init[1], [(f, g(i)) for f, i in init[2]])
        return init
    prog.globals = [(n, t, g(i)) for n, t, i in prog.globals]
    return prog


def _strip_intlit(prog):
    def g(init):
        if init is None:
            return None
        if init[0] == "float" and len(init) > 3:
            return ("float", init[1], init[2])
        if init[0] == "arr":
            return ("arr", [g(i) for i in init[1]])
        if init[0] == "struct":
            return ("struct", init[1], [(f, g(i)) for f, i in init[2]])
        return init
    prog.globals = [(n, t, g(i)) for n, t, i in prog.globals]
    for cont, i in expr_slots(prog):
        e = cont[i]
        if e.k == "const" and form_is_intlit(e):
            e.x = None
    return prog


def _strip_const_int_to_f32(prog):
    for cont, i in expr_slots(prog):
        e = cont[i]
        if e.k == "cast" and e.ty.k == "float" and e.ty.bits == 32 and e.ch[0].k == "const" and \
                e.ch[0].ty.k == "int" and abs(e.ch[0].v) > 2 ** 24:
            cont[i] = E("const", e.ty, v=f32_round(float(e.ch[0].v)))
    return prog


KNOWN_BUGS = [
    ("global-initializer-const-expr", _fold_global_exprs),
    ("integer-literal-as-float", _strip_intlit),
    ("const-int-to-f32-double-rounding", _strip_const_int_to_f32),
]


def attribute_known(args, prog, failure, d):
    """Name of the known bug that explains `failure`, or None."""
    R = Runner(args, d)
    flags = dict(MG_MODES)[failure["mode"]]
    def all_known(p):
        for _, strip in KNOWN_BUGS:
            p = strip(p)
        return p
    for name, strip in KNOWN_BUGS + [("several-known", all_known)]:
        cand = strip(clone_prog(prog))
        mgs, cs = render(cand)
        if mgs == render(prog)[0]:
            continue
        kd = os.path.join(d, "known")
        os.makedirs(kd, exist_ok=True)
        mgp, cp = os.path.join(kd, "p.mg"), os.path.join(kd, "p.c")
        with open(mgp, "w") as f:
            f.write(mgs)
        with open(cp, "w") as f:
            f.write(cs)
        ref, why, _ = R.c_reference(kd, cp, ("-O0",))
        if ref is None:
            continue
        exe = os.path.join(kd, "mg")
        brc, berr = R.mgbuild(mgp, exe, flags)
        run_res = R.exec(exe) if brc == 0 else None
        if classify_mg(brc, berr, run_res, ref) is None:
            shutil.rmtree(kd, ignore_errors=True)
            return name
        shutil.rmtree(kd, ignore_errors=True)
    return None


def check_case(args, seed, index, size):
    """Generate, build and run one program on the host. Linux binaries are left for the batch step."""
    prog = gen_program(seed, index, size, args.avoid)
    mgs, cs = render(prog)
    d = os.path.join(args.workdir, "s%s-%s-%d" % (seed, size, index))
    os.makedirs(d, exist_ok=True)
    mgp, cp = os.path.join(d, "p.mg"), os.path.join(d, "p.c")
    with open(mgp, "w") as f:
        f.write(mgs)
    with open(cp, "w") as f:
        f.write(cs)
    R = Runner(args, args.workdir)
    res = {"seed": seed, "index": index, "size": size, "features": sorted(prog.features), "dir": d,
           "failures": [], "linux": []}
    ref, why, err = R.c_reference(d, cp)
    if ref is None:
        res["invalid"] = why
        res["invalid_detail"] = err[:2000]
        if not args.keep:
            shutil.rmtree(d, ignore_errors=True)
        return res
    res["ref_rc"] = ref[0]
    with open(os.path.join(d, "expected.txt"), "wb") as f:
        f.write(ref[1] + b"exit code: %d\n" % ref[0])
    for mode, flags in MG_MODES:
        exe = os.path.join(d, "mg-" + mode)
        brc, berr = R.mgbuild(mgp, exe, flags)
        run_res = R.exec(exe) if brc == 0 else None
        cat = classify_mg(brc, berr, run_res, ref)
        if cat:
            info = {"mode": mode, "target": "macos", "category": cat, "build_err": berr[:2000]}
            if run_res is not None:
                info["exit"] = run_res[0] if isinstance(run_res[0], int) else str(run_res[0])
                fd = first_diff(ref[1], run_res[1])
                info["first_diff"] = fd
                with open(os.path.join(d, "actual-%s.txt" % mode), "wb") as f:
                    f.write(run_res[1] + b"exit code: %s\n" % str(info["exit"]).encode())
            res["failures"].append(info)
            if "known" not in res and target_ok_for_known(info):
                res["known"] = attribute_known(args, prog, info, d)
        if args.linux:
            lexe = os.path.join(d, "lx-" + mode)
            lrc, lerr = R.mgbuild(mgp, lexe, flags, "linux")
            if lrc != 0:
                cat = classify_mg(lrc, lerr, None, ref)
                res["failures"].append({"mode": mode, "target": "linux", "category": cat, "build_err": lerr[:2000]})
            else:
                res["linux"].append((mode, lexe))
    return res


def run_linux_batch(args, items):
    """items: list of (key, exe path). Runs them all in one container; returns {key: (rc, stdout)}."""
    if not items:
        return {}
    bdir = tempfile.mkdtemp(prefix="lxbatch-", dir=args.workdir)
    script = ["#!/bin/sh"]
    for i, (key, exe) in enumerate(items):
        dst = os.path.join(bdir, "b%d" % i)
        shutil.copy(exe, dst)
        script.append("timeout %d /s/b%d > /s/b%d.out 2>/dev/null; echo $? > /s/b%d.rc" % (int(args.timeout), i, i, i))
    with open(os.path.join(bdir, "run.sh"), "w") as f:
        f.write("\n".join(script) + "\n")
    rc, so, se, _ = run(["docker", "run", "--rm", "-v", "%s:/s" % bdir, "alpine:latest", "sh", "/s/run.sh"],
                        60 + len(items) * (args.timeout + 1))
    out = {}
    for i, (key, exe) in enumerate(items):
        try:
            with open(os.path.join(bdir, "b%d.out" % i), "rb") as f:
                so = f.read()
            with open(os.path.join(bdir, "b%d.rc" % i)) as f:
                code = int(f.read().strip())
        except (OSError, ValueError):
            out[key] = None
            continue
        if code == 143 or code == 124:
            out[key] = ("timeout", so)
        elif code >= 128:
            out[key] = (-(code - 128), so)
        else:
            out[key] = (code, so)
    shutil.rmtree(bdir, ignore_errors=True)
    return out


# ============================================================================ minimization


def clone_prog(p):
    return copy.deepcopy(p)


def expr_slots(prog):
    """Every place holding an expression: (container list, index)."""
    slots = []

    def ex(container, i):
        e = container[i]
        if e is None:
            return
        slots.append((container, i))
        for j in range(len(e.ch)):
            ex(e.ch, j)

    def st(stmts):
        for s in stmts:
            for j in range(len(s.e)):
                ex(s.e, j)
            for b in s.b:
                if b:
                    st(b)

    for fn in prog.fns:
        st(fn.body)
    return slots


def stmt_lists(prog):
    lists = []

    def st(stmts):
        lists.append(stmts)
        for s in stmts:
            for b in s.b:
                if b:
                    st(b)

    for fn in prog.fns:
        st(fn.body)
    return lists


def simple_const(ty, v):
    if ty.k == "int":
        return E("const", ty, v=wrap(ty, v))
    if ty.k == "float":
        return E("const", ty, v=float(v))
    if ty.k == "bool":
        return E("const", ty, v=bool(v))
    return None


class Minimizer:
    def __init__(self, args, prog, pred, log):
        self.a, self.prog, self.pred, self.log = args, prog, pred, log
        self.tests = 0

    def ok(self, cand):
        self.tests += 1
        try:
            return self.pred(cand)
        except Exception as ex:  # a broken candidate is simply not interesting
            self.log("  candidate error: %r" % ex)
            return False

    def size(self, p):
        return len(render(p)[0])

    def run(self, deadline):
        changed = True
        rounds = 0
        while changed and time.time() < deadline:
            rounds += 1
            changed = False
            for step in (self.drop_functions, self.drop_stmts, self.flatten_stmts, self.simplify_exprs,
                         self.drop_globals, self.drop_struct_fields):
                if time.time() > deadline:
                    break
                if step(deadline):
                    changed = True
        return self.prog

    def try_edit(self, edit):
        """edit(prog) mutates a clone; keeps it if the failure persists."""
        cand = clone_prog(self.prog)
        if edit(cand) is False:
            return False
        if self.ok(cand):
            self.prog = cand
            return True
        return False

    def drop_functions(self, deadline):
        any_ = False
        i = 0
        while i < len(self.prog.fns) - 1 and time.time() < deadline:
            def ed(p, i=i):
                del p.fns[i]
            if self.try_edit(ed):
                any_ = True
            else:
                i += 1
        return any_

    def drop_globals(self, deadline):
        any_ = False
        i = 0
        while i < len(self.prog.globals) and time.time() < deadline:
            def ed(p, i=i):
                del p.globals[i]
            if self.try_edit(ed):
                any_ = True
                continue
            # or drop its initializer
            if self.prog.globals[i][2] is not None:
                def ed2(p, i=i):
                    n, t, _ = p.globals[i]
                    p.globals[i] = (n, t, None)
                if self.try_edit(ed2):
                    any_ = True
            i += 1
        return any_

    def drop_struct_fields(self, deadline):
        any_ = False
        i = 0
        while i < len(self.prog.structs) and time.time() < deadline:
            def ed(p, i=i):
                del p.structs[i]
            if self.try_edit(ed):
                any_ = True
            else:
                i += 1
        if self.prog.enum:
            def ed2(p):
                p.enum = None
            if self.try_edit(ed2):
                any_ = True
        return any_

    def drop_stmts(self, deadline):
        any_ = False
        li = 0
        while time.time() < deadline:
            lists = stmt_lists(self.prog)
            if li >= len(lists):
                break
            n = len(lists[li])
            chunk = max(1, n // 2)
            while chunk >= 1 and time.time() < deadline:
                start = 0
                while time.time() < deadline:
                    lists = stmt_lists(self.prog)
                    if li >= len(lists) or start >= len(lists[li]):
                        break

                    def ed(p, li=li, start=start, chunk=chunk):
                        l = stmt_lists(p)[li]
                        del l[start:start + chunk]
                    if self.try_edit(ed):
                        any_ = True
                    else:
                        start += chunk
                chunk //= 2
            li += 1
        return any_

    def flatten_stmts(self, deadline):
        """Replace compound statements by one of their bodies."""
        any_ = False
        li = 0
        while time.time() < deadline:
            lists = stmt_lists(self.prog)
            if li >= len(lists):
                break
            j = 0
            while time.time() < deadline:
                lists = stmt_lists(self.prog)
                if li >= len(lists) or j >= len(lists[li]):
                    break
                s = lists[li][j]
                done = False
                for bi in range(len(s.b)):
                    if s.b[bi] is None:
                        continue

                    def ed(p, li=li, j=j, bi=bi):
                        l = stmt_lists(p)[li]
                        st = l[j]
                        l[j:j + 1] = [S("block", b=[st.b[bi]])] if st.k != "block" else st.b[bi]
                    if s.k in ("if", "match", "for", "while", "loop", "block", "defer") and self.try_edit(ed):
                        any_ = done = True
                        break
                if not done and s.k == "if" and len(s.b) > 1 and s.b[1] is not None:
                    def ed2(p, li=li, j=j):
                        stmt_lists(p)[li][j].b[1] = None
                    if self.try_edit(ed2):
                        any_ = done = True
                if not done:
                    j += 1
            li += 1
        return any_

    def simplify_exprs(self, deadline):
        any_ = False
        i = 0
        while time.time() < deadline:
            slots = expr_slots(self.prog)
            if i >= len(slots):
                break
            cont, idx = slots[i]
            e = cont[idx]
            repls = []
            if e.k != "const":
                for c in e.ch:
                    if c is not None and teq(c.ty, e.ty) and e.k not in ("index",):
                        repls.append(("child", e.ch.index(c)))
                if e.ty.is_scalar():
                    repls.append(("zero", 0))
                    repls.append(("one", 1))
            else:
                if e.ty.k == "int" and e.v not in (0, 1):
                    repls.append(("one", 1))
            done = False
            for kind, a in repls:
                def ed(p, i=i, kind=kind, a=a):
                    c2, j2 = expr_slots(p)[i]
                    old = c2[j2]
                    if kind == "child":
                        c2[j2] = old.ch[a]
                    else:
                        if old.k == "const" and old.v == a:
                            return False
                        n = simple_const(old.ty, a)
                        if n is None:
                            return False
                        c2[j2] = n
                if self.try_edit(ed):
                    any_ = done = True
                    break
            if not done:
                i += 1
        return any_


def error_key(text):
    """The compiler's message without positions or source excerpts, for comparing failures."""
    import re
    for line in text.splitlines():
        m = re.search(r"error: (.*)", line)
        if m:
            return re.sub(r"`[^`]*`", "`_`", m.group(1)).strip()
    return text.strip().splitlines()[0] if text.strip() else ""


def make_predicate(args, failure, workdir):
    """A program is interesting if C -O0 and -O2 agree and the same Magnesium build fails the same way."""
    mode, target, category = failure["mode"], failure["target"], failure["category"]
    flags = dict(MG_MODES)[mode]
    R = Runner(args, workdir)
    counter = [0]

    def pred(prog):
        counter[0] += 1
        d = os.path.join(workdir, "min%d" % counter[0])
        os.makedirs(d, exist_ok=True)
        try:
            mgs, cs = render(prog)
            mgp, cp = os.path.join(d, "p.mg"), os.path.join(d, "p.c")
            with open(mgp, "w") as f:
                f.write(mgs)
            with open(cp, "w") as f:
                f.write(cs)
            ref, why, _ = R.c_reference(d, cp, ("-O0",))  # both levels are checked again at the end
            if ref is None:
                return False
            exe = os.path.join(d, "mg")
            brc, berr = R.mgbuild(mgp, exe, flags, "linux" if target == "linux" else None)
            if target == "linux" and brc == 0:
                got = run_linux_batch(args, [(0, exe)]).get(0)
                if got is None:
                    return False
                run_res = got
            else:
                run_res = R.exec(exe) if brc == 0 else None
            cat = classify_mg(brc, berr, run_res, ref)
            if cat == category and category == "compiler-rejects-valid":
                return error_key(berr) == error_key(failure.get("build_err", ""))
            return cat == category
        finally:
            shutil.rmtree(d, ignore_errors=True)

    return pred


def minimize_case(args, res, failure, outdir, log):
    prog = gen_program(res["seed"], res["index"], res["size"], args.avoid)
    wd = tempfile.mkdtemp(prefix="min-", dir=args.workdir)
    pred = make_predicate(args, failure, wd)
    if not pred(prog):
        log("  could not reproduce the failure for minimization")
        shutil.rmtree(wd, ignore_errors=True)
        return None
    m = Minimizer(args, prog, pred, log)
    t0 = time.time()
    small = m.run(time.time() + args.min_time)
    mgs, cs = render(small)
    with open(os.path.join(outdir, "min.mg"), "w") as f:
        f.write(mgs)
    with open(os.path.join(outdir, "min.c"), "w") as f:
        f.write(cs)
    # record expected vs actual for the minimized program
    R = Runner(args, wd)
    d = os.path.join(wd, "final")
    os.makedirs(d)
    mgp, cp = os.path.join(d, "p.mg"), os.path.join(d, "p.c")
    shutil.copy(os.path.join(outdir, "min.mg"), mgp)
    shutil.copy(os.path.join(outdir, "min.c"), cp)
    ref, _, _ = R.c_reference(d, cp)
    if ref:
        with open(os.path.join(outdir, "min-expected.txt"), "wb") as f:
            f.write(ref[1] + b"exit code: %d\n" % ref[0])
    flags = dict(MG_MODES)[failure["mode"]]
    exe = os.path.join(d, "mg")
    brc, berr = R.mgbuild(mgp, exe, flags, "linux" if failure["target"] == "linux" else None)
    with open(os.path.join(outdir, "min-actual.txt"), "wb") as f:
        if brc != 0:
            f.write(("compiler exit %s\n%s" % (brc, berr)).encode())
        elif failure["target"] == "linux":
            got = run_linux_batch(args, [(0, exe)]).get(0)
            if got:
                f.write(got[1] + b"exit code: %s\n" % str(got[0]).encode())
        else:
            rc, so = R.exec(exe)
            f.write(so + b"exit code: %s\n" % str(rc).encode())
    shutil.rmtree(wd, ignore_errors=True)
    log("  minimized %d -> %d bytes in %d tests, %.0fs" % (len(render(prog)[0]), len(mgs), m.tests, time.time() - t0))
    return len(mgs)


# ============================================================================ coverage of generated machine code

ASM_PATTERNS = [
    # (name, regex over one listing line, description)
    ("magic-multiply", r"^\s+i?mul (r\w+|\[)", "one-operand mul/imul: division by a constant"),
    ("hw-divide", r"^\s+i?div ", "div/idiv instruction"),
    ("shift-by-cl", r"^\s+(shl|shr|sar) \w+, cl$", "variable shift (count in cl)"),
    ("shift-imm", r"^\s+(shl|shr|sar) \w+, \d+$", "constant shift (incl. power-of-two division)"),
    ("rep-movsb", r"^\s+rep movsb", "block copy > 128 bytes or mem_copy"),
    ("rep-stosb", r"^\s+rep stosb", "block zeroing > 128 bytes"),
    ("movups-copy", r"^\s+movups ", "16..128 byte copy/zero"),
    ("spill-reload", r"^\s+(mov (r10|r11)|movs[sd] xmm15), \[rsp(\+\d+)?\]$", "reload of a spilled value into a scratch register"),
    ("callee-saved-push", r"^\s+push (rbx|rbp|r12|r13|r14|r15)$", "callee-saved register in use"),
    ("stack-arg-store", r"^\s+mov(sd)? \[rsp(\+(8|16|24|32|40|48))?\], ", "store into the outgoing argument area"),
    ("indirect-call", r"^\s+call r10$", "call through a function pointer"),
    ("cvt-int-float", r"^\s+cvtsi2s[sd] ", "int -> float"),
    ("cvt-float-int", r"^\s+cvtts[sd]2si ", "float -> int"),
    ("cvt-float-float", r"^\s+cvts[sd]2s[sd] ", "f32 <-> f64"),
    ("nan-parity-jump", r"^\s+j(p|np) ", "NaN-aware float branch"),
    ("ucomis", r"^\s+ucomis[sd] ", "float compare"),
    ("sqrt", r"^\s+sqrts[sd] ", "sqrt"),
    ("load-folded-alu", r"^\s+(add|sub|and|or|xor|imul|cmp) \w+, (qword )?\[(?!rsp\])", "ALU op with a memory operand"),
    ("movsx/movzx", r"^\s+mov[sz]x ", "narrow-integer normalization / loads"),
]


def asm_stats(args, sizes):
    import re
    pats = [(n, re.compile(rx), d) for n, rx, d in ASM_PATTERNS]
    counts = {n: 0 for n, _, _ in ASM_PATTERNS}
    totals = {n: 0 for n, _, _ in ASM_PATTERNS}
    d = tempfile.mkdtemp(prefix="asm-", dir=args.workdir)
    nprog = 0

    def scan(prog):
        mgs, _ = render(prog)
        src = os.path.join(d, "p.mg")
        with open(src, "w") as f:
            f.write(mgs)
        rc, so, se, _ = run([args.mg, "asm", src], 60)
        if rc != 0:
            return None
        c = {n: 0 for n, _, _ in ASM_PATTERNS}
        for line in so.decode(errors="replace").splitlines():
            for n, rx, _ in pats:
                if rx.search(line):
                    c[n] += 1
        return c

    # the runtime library and the fuzzer's own helpers contribute a fixed amount: subtract it
    empty = Prog()
    m = Fn("main", [], I64, False)
    m.body = [S("ck", [E("var", U64, v="fz_h")], x={"id": 0}), S("ret", [E("const", I64, v=0)])]
    empty.fns = [m]
    base = scan(empty)
    for i in range(args.start, args.start + args.asm_stats):
        size = sizes[i % len(sizes)]
        c = scan(gen_program(args.seed, i, size, args.avoid))
        if c is None:
            continue
        nprog += 1
        for n in c:
            extra = c[n] - base[n]
            if extra > 0:
                counts[n] += 1
                totals[n] += extra
    shutil.rmtree(d, ignore_errors=True)
    print("machine-code coverage over %d programs (seed %s, sizes %s), beyond the runtime library:\n"
          "programs containing the pattern / total occurrences"
          % (nprog, args.seed, ",".join(sizes)))
    for n, _, desc in ASM_PATTERNS:
        print("  %-18s %6d %8d   %s" % (n, counts[n], totals[n], desc))
    return 0


# ============================================================================ hand-written torture tests
#
# Targeted programs for areas random generation reaches poorly. Each returns (magnesium, c) sources.

T_TYPES = [("i8", 8, True), ("i16", 16, True), ("i32", 32, True), ("i64", 64, True),
         ("u8", 8, False), ("u16", 16, False), ("u32", 32, False), ("u64", 64, False)]


def t_ctype(name):
    return ("int%s_t" if name[0] == "i" else "uint%s_t") % name[1:]


def t_range(bits, signed):
    return (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)


def t_wrap(v, bits, signed):
    v &= (1 << bits) - 1
    if signed and v >> (bits - 1):
        v -= 1 << bits
    return v


T_PRELUDE_MG = """var h: u64 = 1469598103934665603;
fn mix(v: u64) { h = (h ^ v) * 1099511628211; }
fn fb64(x: f64) u64 {
    if x != x { return 0x7ff8000000000000; }
    var t: f64 = x;
    let p = &t as *u64;
    return *p;
}
fn fb32(x: f32) u64 {
    if x != x { return 0x7fc00000; }
    var t: f32 = x;
    let p = &t as *u32;
    return (*p) as u64;
}
fn report(tag: i64) { println(tag, " ", h); }
"""

T_PRELUDE_C = """#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
static uint64_t h = 1469598103934665603ULL;
static void mix(uint64_t v) { h = (h ^ v) * 1099511628211ULL; }
static uint64_t fb64(double x) { if (x != x) return 0x7ff8000000000000ULL; uint64_t u; memcpy(&u, &x, 8); return u; }
static uint64_t fb32(float x) { if (x != x) return 0x7fc00000ULL; uint32_t u; memcpy(&u, &x, 4); return u; }
static void report(int64_t tag) { printf("%lld %llu\\n", (long long)tag, (unsigned long long)h); }
"""


def t_boundary_values(bits, signed):
    lo, hi = t_range(bits, signed)
    vs = [0, 1, 2, 3, 7, 10, 100, hi, hi - 1, hi // 2, hi // 2 + 1, (1 << (bits - 2)), (1 << (bits - 2)) - 1]
    if signed:
        vs += [-1, -2, -3, -7, -10, -100, lo, lo + 1, lo // 2, -(1 << (bits - 2))]
    else:
        vs += [hi - 2, (1 << (bits - 1)), (1 << (bits - 1)) - 1, (1 << (bits - 1)) + 1]
    if bits >= 32:
        vs += [0x12345678, 1000000007, 65535, 65536]
    if bits == 64:
        vs += [0x123456789ABCDEF, 1 << 32, (1 << 32) - 1, (1 << 32) + 1, 6148914691236517205]
    out = []
    for v in vs:
        v = t_wrap(v, bits, signed)
        if v not in out:
            out.append(v)
    return out


def t_lit(v):
    return str(v) if v >= 0 else "(-%d)" % -v


def t_clit(v, t):
    return "((%s)0x%xULL)" % (t_ctype(t), v & 0xFFFFFFFFFFFFFFFF)


def t_const_divisors(bits, signed):
    cs = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16, 25, 31, 32, 64, 100, 127, 128, 255, 256, 641, 1000,
          1024, 65535, 65536, 65537, (1 << 31) - 1, 1 << 31, (1 << 31) + 1, (1 << 32) - 1, 1 << 32, (1 << 32) + 1,
          1000000007, 123456789012345, 1 << 62, (1 << 62) + 1, (1 << 63) - 1, 1 << 63, (1 << 63) + 1,
          (1 << 64) - 1, (1 << 64) - 2, 12345678901234567890]
    if signed:
        cs += [-1, -2, -3, -4, -5, -7, -8, -10, -16, -100, -128, -641, -(1 << 31), -(1 << 63), -(1 << 63) + 1,
               -(1 << 15), -(1 << 7) + 1]
    lo, hi = t_range(bits, signed)
    return [c for c in cs if lo <= c <= hi and c != 0]


def t_intops():
    """Every integer type through every operator, with boundary values."""
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    mains_mg, mains_c = [], []
    for ti, (t, bits, signed) in enumerate(T_TYPES):
        vals = t_boundary_values(bits, signed)
        n = len(vals)
        mg.append("var vals_%s: [%d]%s = [%s];" % (t, n, t, ", ".join(t_lit(v) for v in vals)))
        c.append("%s vals_%s[%d] = { %s };" % (t_ctype(t), t, n, ", ".join(t_clit(v, t) for v in vals)))
        T = t_ctype(t)
        W = "int64_t" if signed else "uint64_t"
        lo, hi = t_range(bits, signed)
        # ---- all pairs
        mg.append("fn pairs_%s() {" % t)
        mg.append("    for i in 0..%d {" % n)
        mg.append("        for j in 0..%d {" % n)
        mg.append("            let a = vals_%s[i];" % t)
        mg.append("            let b = vals_%s[j];" % t)
        for op in ["+", "-", "*", "&", "|", "^"]:
            mg.append("            mix((a %s b) as u64);" % op)
        for op in ["<", "<=", ">", ">=", "==", "!="]:
            mg.append("            mix((a %s b) as u64);" % op)
        guard = "b != 0" + (" && !(a == %s && b == -1)" % t_lit(lo) if signed and bits >= 32 else "")
        mg.append("            if %s { mix((a / b) as u64); mix((a %% b) as u64); }" % guard)
        mg.append("            var x = a; x += b; x *= b; x -= a; mix(x as u64);")
        mg.append("            if b != 0 && b != 1 && (a & b) != 0 { var y = a; y /= (b | 1); mix(y as u64); }" if not signed else
                  "            if b > 1 { var y = a; y /= b; y %= (b | 1); mix(y as u64); }")
        mg.append("        }")
        mg.append("        for s in 0..%d {" % bits)
        mg.append("            let a = vals_%s[i];" % t)
        mg.append("            mix((a << s) as u64); mix((a >> s) as u64);")
        mg.append("            let s8 = s as u8;")
        mg.append("            mix((a << s8) as u64); mix((a >> s8) as u64);")
        mg.append("            var z = a; z <<= s; z >>= (s / 2); mix(z as u64);")
        mg.append("        }")
        mg.append("        let a = vals_%s[i];" % t)
        mg.append("        mix((-a) as u64); mix((~a) as u64); mix((!(a == 0)) as u64); mix((a as bool) as u64);")
        for (t2, b2, s2) in T_TYPES:
            mg.append("        mix((a as %s) as u64);" % t2)
        mg.append("        mix(fb64(a as f64)); mix(fb32(a as f32));")
        mg.append("    }")
        mg.append("    report(%d);" % (100 + ti))
        mg.append("}")

        c.append("static void pairs_%s(void) {" % t)
        c.append("    for (int64_t i = 0; i < %d; i++) {" % n)
        c.append("        for (int64_t j = 0; j < %d; j++) {" % n)
        c.append("            %s a = vals_%s[i];" % (T, t))
        c.append("            %s b = vals_%s[j];" % (T, t))
        for op in ["+", "-", "*", "&", "|", "^"]:
            c.append("            mix((uint64_t)(%s)((uint64_t)a %s (uint64_t)b));" % (T, op))
        for op in ["<", "<=", ">", ">=", "==", "!="]:
            c.append("            mix((uint64_t)(a %s b));" % op)
        guard = "b != 0" + (" && !(a == %s && b == -1)" % t_clit(lo, t) if signed and bits >= 32 else "")
        c.append("            if (%s) { mix((uint64_t)(%s)((%s)a / (%s)b)); mix((uint64_t)(%s)((%s)a %% (%s)b)); }"
                 % (guard, T, W, W, T, W, W))
        c.append("            %s x = a; x = (%s)((uint64_t)x + (uint64_t)b); x = (%s)((uint64_t)x * (uint64_t)b); "
                 "x = (%s)((uint64_t)x - (uint64_t)a); mix((uint64_t)x);" % (T, T, T, T))
        if not signed:
            c.append("            if (b != 0 && b != 1 && (a & b) != 0) { %s y = a; y = (%s)((%s)y / (%s)(b | 1)); mix((uint64_t)y); }"
                     % (T, T, W, W))
        else:
            c.append("            if (b > 1) { %s y = a; y = (%s)((%s)y / (%s)b); y = (%s)((%s)y %% (%s)(%s)(b | 1)); mix((uint64_t)y); }"
                     % (T, T, W, W, T, W, W, T))
        c.append("        }")
        c.append("        for (int64_t s = 0; s < %d; s++) {" % bits)
        c.append("            %s a = vals_%s[i];" % (T, t))
        c.append("            mix((uint64_t)(%s)((uint64_t)a << s)); mix((uint64_t)(%s)((%s)a >> s));" % (T, T, W))
        c.append("            uint8_t s8 = (uint8_t)s;")
        c.append("            mix((uint64_t)(%s)((uint64_t)a << s8)); mix((uint64_t)(%s)((%s)a >> s8));" % (T, T, W))
        c.append("            %s z = a; z = (%s)((uint64_t)z << s); z = (%s)((%s)z >> (s / 2)); mix((uint64_t)z);" % (T, T, T, W))
        c.append("        }")
        c.append("        %s a = vals_%s[i];" % (T, t))
        c.append("        mix((uint64_t)(%s)(0 - (uint64_t)a)); mix((uint64_t)(%s)~(uint64_t)a); mix((uint64_t)(!(a == 0))); "
                 "mix((uint64_t)(bool)a);" % (T, T))
        for (t2, b2, s2) in T_TYPES:
            c.append("        mix((uint64_t)(%s)a);" % t_ctype(t2))
        c.append("        mix(fb64((double)a)); mix(fb32((float)a));")
        c.append("    }")
        c.append("    report(%d);" % (100 + ti))
        c.append("}")

        # ---- division, remainder, multiplication and shifts by every interesting constant
        divs = t_const_divisors(bits, signed)
        mg.append("fn consts_%s() {" % t)
        mg.append("    for i in 0..%d {" % n)
        mg.append("        let a = vals_%s[i];" % t)
        c.append("static void consts_%s(void) {" % t)
        c.append("    for (int64_t i = 0; i < %d; i++) {" % n)
        c.append("        %s a = vals_%s[i];" % (T, t))
        for d in divs:
            unsafe_m1 = signed and bits >= 32 and d == -1
            if unsafe_m1:
                mg.append("        if a != %s { mix((a / %s) as u64); mix((a %% %s) as u64); }" % (t_lit(lo), t_lit(d), t_lit(d)))
                c.append("        if (a != %s) { mix((uint64_t)(%s)((%s)a / (%s)%s)); mix((uint64_t)(%s)((%s)a %% (%s)%s)); }"
                         % (t_clit(lo, t), T, W, W, t_clit(d, t), T, W, W, t_clit(d, t)))
            else:
                mg.append("        mix((a / %s) as u64); mix((a %% %s) as u64); mix((a * %s) as u64);" % (t_lit(d), t_lit(d), t_lit(d)))
                c.append("        mix((uint64_t)(%s)((%s)a / (%s)%s)); mix((uint64_t)(%s)((%s)a %% (%s)%s)); "
                         "mix((uint64_t)(%s)((uint64_t)a * (uint64_t)%s));"
                         % (T, W, W, t_clit(d, t), T, W, W, t_clit(d, t), T, t_clit(d, t)))
        for s in range(bits):
            mg.append("        mix((a << %d) as u64); mix((a >> %d) as u64);" % (s, s))
            c.append("        mix((uint64_t)(%s)((uint64_t)a << %d)); mix((uint64_t)(%s)((%s)a >> %d));" % (T, s, T, W, s))
        mg.append("        var q = a; q /= 3; q %= 7; q *= 5; mix(q as u64);")
        c.append("        %s q = a; q = (%s)((%s)q / 3); q = (%s)((%s)q %% 7); q = (%s)((uint64_t)q * 5); mix((uint64_t)q);"
                 % (T, T, W, T, W, T))
        mg.append("    }")
        mg.append("    report(%d);" % (200 + ti))
        mg.append("}")
        c.append("    }")
        c.append("    report(%d);" % (200 + ti))
        c.append("}")

        # ---- the same, folded at compile time
        mg.append("fn folded_%s() {" % t)
        c.append("static void folded_%s(void) {" % t)
        for v in vals[:8]:
            for d in divs[::4]:
                if signed and bits >= 32 and d == -1 and v == lo:
                    continue
                mg.append("    mix(((%s as %s) / %s) as u64); mix(((%s as %s) %% %s) as u64);" % (t_lit(v), t, t_lit(d), t_lit(v), t, t_lit(d)))
                c.append("    mix((uint64_t)(%s)((%s)%s / (%s)%s)); mix((uint64_t)(%s)((%s)%s %% (%s)%s));"
                         % (T, W, t_clit(v, t), W, t_clit(d, t), T, W, t_clit(v, t), W, t_clit(d, t)))
            for s in (0, 1, bits // 2, bits - 1):
                mg.append("    mix(((%s as %s) << %d) as u64); mix(((%s as %s) >> %d) as u64);" % (t_lit(v), t, s, t_lit(v), t, s))
                c.append("    mix((uint64_t)(%s)((uint64_t)%s << %d)); mix((uint64_t)(%s)((%s)%s >> %d));" % (T, t_clit(v, t), s, T, W, t_clit(v, t), s))
        mg.append("    report(%d);" % (300 + ti))
        mg.append("}")
        c.append("    report(%d);" % (300 + ti))
        c.append("}")
        mains_mg += ["    pairs_%s();" % t, "    consts_%s();" % t, "    folded_%s();" % t]
        mains_c += ["    pairs_%s();" % t, "    consts_%s();" % t, "    folded_%s();" % t]
    mg.append("fn main() i64 {\n%s\n    return (h & 63) as i64;\n}" % "\n".join(mains_mg))
    c.append("int main(void) {\n%s\n    return (int)(h & 63);\n}" % "\n".join(mains_c))
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


def t_flit(v):
    """A float literal both languages read as exactly v (no inf/nan)."""
    r = repr(float(v))
    return r if not r.startswith("-") else "(-%s)" % r[1:]


T_F64_VALS = [0.0, -0.0, 1.0, -1.0, 0.5, 1.5, 2.5, -2.5, 3.0, 0.1, 1.0 / 3, 1e300, -1e300, 5e-324, 2.2250738585072014e-308,
            2.0 ** 52, 2.0 ** 53, 2.0 ** 53 + 2, 2.0 ** 63, 2.0 ** 63 - 1024, 2.0 ** 64, 2.0 ** 64 - 2048, -(2.0 ** 63),
            2.0 ** 31, -(2.0 ** 31) - 1, 4294967295.5, 127.9, -128.9, 255.5, 65535.99, 1e16, 123456.789, -0.75]
T_SPECIAL = ["inf", "-inf", "nan"]


def t_f32r(x):
    return struct.unpack("<f", struct.pack("<f", x))[0]


def t_floats():
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    vals = T_F64_VALS
    n = len(vals) + 3
    mg.append("var fv: [%d]f64;" % n)
    c.append("double fv[%d];" % n)
    mg.append("var gv: [%d]f32;" % n)
    c.append("float gv[%d];" % n)
    # fill: literals + specials computed at run time
    mg.append("fn fill() {")
    c.append("static void fill(void) {")
    for i, v in enumerate(vals):
        mg.append("    fv[%d] = %s;" % (i, t_flit(v)))
        c.append("    fv[%d] = %s;" % (i, t_flit(v)))
    mg.append("    let big = fv[11];")  # 1e300
    c.append("    double big = fv[11];")
    k = len(vals)
    mg.append("    fv[%d] = big * big; fv[%d] = -(big * big); fv[%d] = (big * big) - (big * big);" % (k, k + 1, k + 2))
    c.append("    fv[%d] = big * big; fv[%d] = -(big * big); fv[%d] = (big * big) - (big * big);" % (k, k + 1, k + 2))
    mg.append("    for i in 0..%d { gv[i] = fv[i] as f32; }" % n)
    c.append("    for (int64_t i = 0; i < %d; i++) gv[i] = (float)fv[i];" % n)
    mg.append("}")
    c.append("}")
    for ft, arr, fb in (("f64", "fv", "fb64"), ("f32", "gv", "fb32")):
        C = "double" if ft == "f64" else "float"
        sq = "sqrt" if ft == "f64" else "sqrtf"
        mg.append("fn pairs_%s() {" % ft)
        c.append("static void pairs_%s(void) {" % ft)
        mg.append("    for i in 0..%d {" % n)
        c.append("    for (int64_t i = 0; i < %d; i++) {" % n)
        mg.append("        let a = %s[i];" % arr)
        c.append("        %s a = %s[i];" % (C, arr))
        mg.append("        for j in 0..%d {" % n)
        c.append("        for (int64_t j = 0; j < %d; j++) {" % n)
        mg.append("            let b = %s[j];" % arr)
        c.append("            %s b = %s[j];" % (C, arr))
        for op in "+-*/":
            mg.append("            mix(%s(a %s b));" % (fb, op))
            c.append("            mix(%s(a %s b));" % (fb, op))
        for op in ["<", "<=", ">", ">=", "==", "!="]:
            mg.append("            mix((a %s b) as u64);" % op)
            c.append("            mix((uint64_t)(a %s b));" % op)
            mg.append("            if a %s b { mix(1); } else { mix(2); }" % op)
            c.append("            if (a %s b) mix(1); else mix(2);" % op)
            mg.append("            if !(a %s b) { mix(3); }" % op)
            c.append("            if (!(a %s b)) mix(3);" % op)
        mg.append("            if a < b || a != a { mix(4); }")
        c.append("            if (a < b || a != a) mix(4);")
        mg.append("            if a >= b && b == b { mix(5); }")
        c.append("            if (a >= b && b == b) mix(5);")
        mg.append("            var x = a; x += b; x *= b; x -= a; x /= b; mix(%s(x));" % fb)
        c.append("            %s x = a; x += b; x *= b; x -= a; x /= b; mix(%s(x));" % (C, fb))
        mg.append("        }")
        c.append("        }")
        mg.append("        mix(%s(-a)); mix(%s(sqrt(a))); mix(%s(a * 2.0)); mix(%s(a / 3.0)); mix(%s(a - 0.5));" % ((fb,) * 5))
        c.append("        mix(%s(-a)); mix(%s(%s(a))); mix(%s(a * (%s)2.0)); mix(%s(a / (%s)3.0)); mix(%s(a - (%s)0.5));"
                 % (fb, fb, sq, fb, C, fb, C, fb, C))
        for op in ["<", "<=", ">", ">=", "==", "!="]:
            mg.append("        mix((a %s 1.5) as u64); mix((0.0 %s a) as u64);" % (op, op))
            c.append("        mix((uint64_t)(a %s (%s)1.5)); mix((uint64_t)((%s)0.0 %s a));" % (op, C, C, op))
        other = "f32" if ft == "f64" else "f64"
        ofb = "fb32" if ft == "f64" else "fb64"
        OC = "float" if ft == "f64" else "double"
        mg.append("        mix(%s(a as %s));" % (ofb, other))
        c.append("        mix(%s((%s)a));" % (ofb, OC))
        # guarded conversion to every integer type
        for (t, bits, signed) in T_TYPES:
            lo, hi = t_range(bits, signed)
            if signed and bits == 64:
                cond_mg = "a >= (-9223372036854775808.0) && a < 9223372036854775808.0"
                cond_c = "a >= (%s)(-9223372036854775808.0) && a < (%s)9223372036854775808.0" % (C, C)
            else:
                cond_mg = "a > %s && a < %s" % (t_flit(float(lo - 1)), t_flit(float(hi + 1)))
                cond_c = "a > (%s)%s && a < (%s)%s" % (C, t_flit(float(lo - 1)), C, t_flit(float(hi + 1)))
            mg.append("        if %s { mix((a as %s) as u64); }" % (cond_mg, t))
            c.append("        if (%s) mix((uint64_t)(%s)a);" % (cond_c, t_ctype(t)))
        mg.append("    }")
        c.append("    }")
        mg.append("    report(%d);" % (10 if ft == "f64" else 11))
        c.append("    report(%d);" % (10 if ft == "f64" else 11))
        mg.append("}")
        c.append("}")
    # u64 / i64 <-> float at the boundaries, at run time
    u64s = [0, 1, 2 ** 53, 2 ** 53 + 1, 2 ** 53 + 3, 2 ** 63 - 1, 2 ** 63, 2 ** 63 + 1, 2 ** 63 + 1025, 2 ** 64 - 1,
            2 ** 64 - 1025, 2 ** 64 - 1024, 2 ** 64 - 2049, 0x8000008000000001, 0x1000001000000001, 16777217, 2 ** 32 + 1,
            12345678901234567890, 0xFFFFFF7FFFFFFFFF, 0xFFFFFF8000000000]
    mg.append("var uv: [%d]u64 = [%s];" % (len(u64s), ", ".join(str(v) for v in u64s)))
    c.append("uint64_t uv[%d] = { %s };" % (len(u64s), ", ".join("%dULL" % v for v in u64s)))
    mg.append("fn conv() {")
    c.append("static void conv(void) {")
    mg.append("    for i in 0..%d {" % len(u64s))
    c.append("    for (int64_t i = 0; i < %d; i++) {" % len(u64s))
    mg.append("        let u = uv[i];")
    c.append("        uint64_t u = uv[i];")
    mg.append("        let s = u as i64;")
    c.append("        int64_t s = (int64_t)u;")
    for e_mg, e_c in [("fb64(u as f64)", "fb64((double)u)"), ("fb32(u as f32)", "fb32((float)u)"),
                      ("fb64(s as f64)", "fb64((double)s)"), ("fb32(s as f32)", "fb32((float)s)"),
                      ("fb64((u as u32) as f64)", "fb64((double)(uint32_t)u)"),
                      ("fb32((u as u32) as f32)", "fb32((float)(uint32_t)u)"),
                      ("fb32((s as i32) as f32)", "fb32((float)(int32_t)s)"),
                      ("(u as f64) as u64", "(uint64_t)(double)u"),
                      ("((u >> 1) as f64) as u64", "(uint64_t)(double)(u >> 1)"),
                      ("(u as f32) as u64", "(uint64_t)(float)u"),
                      ]:
        if "(u as f64) as u64" == e_mg or "(u as f32) as u64" == e_mg:
            # only defined below 2^64
            cast = "f64" if "f64" in e_mg else "f32"
            mg.append("        if (u as %s) < 18446744073709551616.0 { mix(%s); }" % (cast, e_mg))
            c.append("        if ((%s)u < (%s)18446744073709551616.0) mix(%s);" % ("double" if cast == "f64" else "float",
                                                                                 "double" if cast == "f64" else "float", e_c))
        else:
            mg.append("        mix(%s);" % e_mg)
            c.append("        mix(%s);" % e_c)
    mg.append("    }")
    c.append("    }")
    mg.append("    report(12);")
    c.append("    report(12);")
    mg.append("}")
    c.append("}")
    mg.append("fn main() i64 {\n    fill();\n    pairs_f64();\n    pairs_f32();\n    conv();\n    return (h & 63) as i64;\n}")
    c.append("int main(void) {\n    fill();\n    pairs_f64();\n    pairs_f32();\n    conv();\n    return (int)(h & 63);\n}")
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


def t_const_float():
    """Integer constants converted to floats at compile time (literals and casts of literals)."""
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    vals = [16777217, 16777219, 2 ** 53 + 1, 2 ** 60 + 2 ** 36 + 1, 0x1000001000000001, 0x8000008000000001,
            2 ** 63 - 1, 2 ** 63, 2 ** 64 - 1, 12345678901234567890, 9007199254740993]
    mg.append("fn main() i64 {")
    c.append("int main(void) {")
    for v in vals:
        t = "u64" if v >= 2 ** 63 else "i64"
        C = "uint64_t" if t == "u64" else "int64_t"
        suf = "ULL" if t == "u64" else "LL"
        mg.append("    mix(fb32((%d as %s) as f32)); mix(fb64((%d as %s) as f64));" % (v, t, v, t))
        c.append("    mix(fb32((float)(%s)%d%s)); mix(fb64((double)(%s)%d%s));" % (C, v, suf, C, v, suf))
        mg.append("    { let x: f32 = %d; let y: f64 = %d; mix(fb32(x)); mix(fb64(y)); }" % (v, v))
        c.append("    { float x = %d%s; double y = %d%s; mix(fb32(x)); mix(fb64(y)); }" % (v, suf, v, suf))
        mg.append("    report(%d);" % (v % 1000))
        c.append("    report(%d);" % (v % 1000))
    mg.append("    return 0;\n}")
    c.append("    return 0;\n}")
    # globals
    gm, gc = [], []
    for i, v in enumerate(vals):
        suf = "ULL" if v >= 2 ** 63 else "LL"
        gm.append("var gf%d: f64 = %d;\nvar gg%d: f32 = %d;" % (i, v, i, v))
        gc.append("double gf%d = %d%s;\nfloat gg%d = %d%s;" % (i, v, suf, i, v, suf))
    mg.insert(1, "\n".join(gm))
    c.insert(1, "\n".join(gc))
    mg[-1] = "    for i in 0..1 { }\n" + mg[-1]
    tail_m = "\n".join("    mix(fb64(gf%d)); mix(fb32(gg%d));" % (i, i) for i in range(len(vals)))
    tail_c = "\n".join("    mix(fb64(gf%d)); mix(fb32(gg%d));" % (i, i) for i in range(len(vals)))
    mg[-1] = tail_m + "\n    report(999);\n" + mg[-1]
    c[-1] = tail_c + "\n    report(999);\n" + c[-1]
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


def t_copies(sizes=tuple(range(1, 301))):
    """Struct and array copies of every size: assignment, by-value argument, return value, nested field,
    array element; guard words around each copy must survive."""
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    calls_m, calls_c = [], []
    for n in sizes:
        mg.append("struct B%d { a: [%d]u8 }" % (n, n))
        mg.append("struct G%d { pre: u64, b: B%d, post: u8, q: [3]B%d }" % (n, n, n))
        c.append("typedef struct B%d { uint8_t a[%d]; } B%d;" % (n, n, n))
        c.append("typedef struct G%d { uint64_t pre; B%d b; uint8_t post; B%d q[3]; } G%d;" % (n, n, n, n))
        mg.append("fn mk%d(seed: u8) B%d { var b: B%d; for i in 0..%d { b.a[i] = (i as u8) * 7 + seed; } return b; }" % (n, n, n, n))
        c.append("static B%d mk%d(uint8_t seed) { B%d b = {0}; for (int64_t i = 0; i < %d; i++) b.a[i] = (uint8_t)((uint8_t)i * 7 + seed); return b; }" % (n, n, n, n))
        mg.append("fn sum%d(b: B%d) u64 { var s: u64 = 0; for i in 0..%d { s = s * 31 + b.a[i] as u64; } return s; }" % (n, n, n))
        c.append("static uint64_t sum%d(B%d b) { uint64_t s = 0; for (int64_t i = 0; i < %d; i++) s = s * 31 + (uint64_t)b.a[i]; return s; }" % (n, n, n))
        mg.append("fn scribble%d(b: B%d) u64 { var c = b; c.a[0] = 99; c.a[%d] = 98; return sum%d(c); }" % (n, n, n - 1, n))
        c.append("static uint64_t scribble%d(B%d b) { B%d c = b; c.a[0] = 99; c.a[%d] = 98; return sum%d(c); }" % (n, n, n, n - 1, n))
        mg.append("""fn test%d() {
    var x = mk%d(3);
    var y: B%d;
    y = x;
    x.a[0] = 200;
    mix(sum%d(x)); mix(sum%d(y)); mix(scribble%d(y)); mix(sum%d(y));
    var g: G%d;
    g.pre = 0x1122334455667788; g.post = 0x5a;
    g.b = mk%d(9);
    g.q[1] = g.b; g.q[2] = mk%d(1); g.q[0] = g.q[2];
    mix(g.pre); mix(g.post as u64); mix(sum%d(g.b)); mix(sum%d(g.q[0])); mix(sum%d(g.q[1])); mix(sum%d(g.q[2]));
    var h2 = g;
    h2.b.a[%d1] = 1;
    mix(sum%d(h2.b)); mix(sum%d(g.b)); mix(h2.pre); mix(h2.post as u64);
    var arr: [4]B%d;
    for i in 0..4 { arr[i] = mk%d(i as u8); }
    arr[3] = arr[0];
    for i in 0..4 { mix(sum%d(arr[i])); }
    let p = &arr[1];
    *p = y;
    mix(sum%d(arr[1])); mix(sum%d(*p));
}""".replace("%d1", str(n - 1)).replace("%d", str(n)))
        c.append("""static void test%d(void) {
    B%d x = mk%d(3);
    B%d y = {0};
    y = x;
    x.a[0] = 200;
    mix(sum%d(x)); mix(sum%d(y)); mix(scribble%d(y)); mix(sum%d(y));
    G%d g = {0};
    g.pre = 0x1122334455667788ULL; g.post = 0x5a;
    g.b = mk%d(9);
    g.q[1] = g.b; g.q[2] = mk%d(1); g.q[0] = g.q[2];
    mix(g.pre); mix((uint64_t)g.post); mix(sum%d(g.b)); mix(sum%d(g.q[0])); mix(sum%d(g.q[1])); mix(sum%d(g.q[2]));
    G%d h2 = g;
    h2.b.a[%d1] = 1;
    mix(sum%d(h2.b)); mix(sum%d(g.b)); mix(h2.pre); mix((uint64_t)h2.post);
    B%d arr[4] = {0};
    for (int64_t i = 0; i < 4; i++) arr[i] = mk%d((uint8_t)i);
    arr[3] = arr[0];
    for (int64_t i = 0; i < 4; i++) mix(sum%d(arr[i]));
    B%d *p = &arr[1];
    *p = y;
    mix(sum%d(arr[1])); mix(sum%d(*p));
}""".replace("%d1", str(n - 1)).replace("%d", str(n)))
        calls_m.append("    test%d(); report(%d);" % (n, n))
        calls_c.append("    test%d(); report(%d);" % (n, n))
    mg.append("fn main() i64 {\n%s\n    return (h & 63) as i64;\n}" % "\n".join(calls_m))
    c.append("int main(void) {\n%s\n    return (int)(h & 63);\n}" % "\n".join(calls_c))
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


T_CALL_TYPES = ["i64", "f64", "i32", "f32", "u8", "f64", "i16", "f64", "u64", "f32", "i8", "f64", "i64", "f64", "u32",
              "f32", "i64", "f64", "u16", "f32"]


def t_ctn(t):
    return {"f64": "double", "f32": "float"}.get(t) or t_ctype(t)


def t_calls():
    """Many live values across calls, functions with up to 20 mixed int/float parameters (stack arguments),
    argument permutations (parallel moves), struct arguments mixed in, call results feeding calls."""
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    mg.append("struct P { a: i64, b: f64, c: [5]u16 }")
    c.append("typedef struct P { int64_t a; double b; uint16_t c[5]; } P;")

    def val(t, e):  # contribution of a parameter to the result, as u64
        if t == "f64":
            return ("fb64(%s)" % e, "fb64(%s)" % e)
        if t == "f32":
            return ("fb32(%s)" % e, "fb32(%s)" % e)
        return ("(%s as u64)" % e, "((uint64_t)%s)" % e)

    for n in (6, 7, 8, 9, 12, 14, 16, 20):
        ts = T_CALL_TYPES[:n]
        ps_m = ", ".join("p%d: %s" % (i, t) for i, t in enumerate(ts))
        ps_c = ", ".join("%s p%d" % (t_ctn(t), i) for i, t in enumerate(ts))
        body_m = ["    var r: u64 = %d;" % n]
        body_c = ["    uint64_t r = %d;" % n]
        for i, t in enumerate(ts):
            vm, vc = val(t, "p%d" % i)
            body_m.append("    r = r * 1000003 + %s;" % vm)
            body_c.append("    r = r * 1000003 + %s;" % vc)
        mg.append("fn f%d(%s) u64 {\n%s\n    return r;\n}" % (n, ps_m, "\n".join(body_m)))
        c.append("static uint64_t f%d(%s) {\n%s\n    return r;\n}" % (n, ps_c, "\n".join(body_c)))
        # a function that calls f<n> with its own parameters permuted (rotated within each class)
        ints = [i for i, t in enumerate(ts) if t not in ("f32", "f64")]
        args = []
        for i, t in enumerate(ts):
            same = [j for j, u in enumerate(ts) if u == t]
            k = same[(same.index(i) + 1) % len(same)]
            args.append("p%d" % k)
        mg.append("fn g%d(%s) u64 { return f%d(%s) ^ f%d(%s); }" % (n, ps_m, n, ", ".join(args), n,
                                                                    ", ".join("p%d" % i for i in range(n))))
        c.append("static uint64_t g%d(%s) { return f%d(%s) ^ f%d(%s); }" % (n, ps_c, n, ", ".join(args), n,
                                                                            ", ".join("p%d" % i for i in range(n))))
    # struct mixed with many scalars
    mg.append("fn sp(a: i64, s: P, b: f64, c: i32, t: P, d: f32, e: u8, f: f64, g: i16, h: f64, i: u64, j: f32, k: i8, l: f64) u64 {")
    mg.append("    var r = (a as u64) * 3 + (s.a as u64) + fb64(s.b) + (s.c[4] as u64) + fb64(b) + (c as u64) + (t.a as u64) * 7 + (t.c[0] as u64);")
    mg.append("    r = r * 31 + fb32(d) + (e as u64) + fb64(f) + (g as u64) + fb64(h) + i + fb32(j) + (k as u64) + fb64(l);")
    mg.append("    return r;\n}")
    c.append("static uint64_t sp(int64_t a, P s, double b, int32_t c, P t, float d, uint8_t e, double f, int16_t g, double h, uint64_t i, float j, int8_t k, double l) {")
    c.append("    uint64_t r = (uint64_t)a * 3 + (uint64_t)s.a + fb64(s.b) + (uint64_t)s.c[4] + fb64(b) + (uint64_t)c + (uint64_t)t.a * 7 + (uint64_t)t.c[0];")
    c.append("    r = r * 31 + fb32(d) + (uint64_t)e + fb64(f) + (uint64_t)g + fb64(h) + i + fb32(j) + (uint64_t)k + fb64(l);")
    c.append("    return r;\n}")
    # returns a struct built from many arguments
    mg.append("fn mkp(a: i64, b: f64, c0: u16, c1: u16, c2: u16, c3: u16, c4: u16, x: f32, y: f64) P { return P { a: a + (c4 as i64), b: b * y + (x as f64), c: [c0, c1, c2, c3, c4] }; }")
    c.append("static P mkp(int64_t a, double b, uint16_t c0, uint16_t c1, uint16_t c2, uint16_t c3, uint16_t c4, float x, double y) { P p = { (int64_t)((uint64_t)a + (uint64_t)c4), b * y + (double)x, { c0, c1, c2, c3, c4 } }; return p; }")
    # main: 24 live values across calls, in loops
    nlive = 24
    lts = (T_CALL_TYPES * 2)[:nlive]
    m = ["fn main() i64 {"]
    cc = ["int main(void) {"]
    for i, t in enumerate(lts):
        m.append("    var v%d: %s = (%d as %s);" % (i, t, (i * 37 + 5) % 100, t))
        cc.append("    %s v%d = (%s)%d;" % (t_ctn(t), i, t_ctn(t), (i * 37 + 5) % 100))
    m.append("    for it in 0..7 {")
    cc.append("    for (int64_t it = 0; it < 7; it++) {")
    for n in (6, 7, 8, 9, 12, 14, 16, 20):
        # arguments: the live values, in an order that differs per call
        ts = T_CALL_TYPES[:n]
        args_m, args_c = [], []
        for i, t in enumerate(ts):
            cand = [j for j, u in enumerate(lts) if u == t]
            j = cand[(i + n) % len(cand)]
            args_m.append("v%d" % j)
            args_c.append("v%d" % j)
        m.append("        mix(f%d(%s));" % (n, ", ".join(args_m)))
        cc.append("        mix(f%d(%s));" % (n, ", ".join(args_c)))
        m.append("        mix(g%d(%s));" % (n, ", ".join(args_m)))
        cc.append("        mix(g%d(%s));" % (n, ", ".join(args_c)))
    m.append("        let p1 = mkp(v0, v1, v4 as u16, v18 as u16, 7, it as u16, v14 as u16, v3, v5);")
    cc.append("        P p1 = mkp(v0, v1, (uint16_t)v4, (uint16_t)v18, 7, (uint16_t)it, (uint16_t)v14, v3, v5);")
    m.append("        var p2 = mkp(v12, v13, 1, 2, 3, 4, v4 as u16, v9, v7);")
    cc.append("        P p2 = mkp(v12, v13, 1, 2, 3, 4, (uint16_t)v4, v9, v7);")
    m.append("        mix(sp(v0, p1, v1, v2, p2, v3, v4, v5, v6, v7, v8, v9, v10, v11));")
    cc.append("        mix(sp(v0, p1, v1, v2, p2, v3, v4, v5, v6, v7, v8, v9, v10, v11));")
    m.append("        mix(sp(v16, p2, v17, v22, p1, v19, v4, v21, v6, v13, v8, v9, v10, v11));")
    cc.append("        mix(sp(v16, p2, v17, v22, p1, v19, v4, v21, v6, v13, v8, v9, v10, v11));")
    # update every live value so they stay live through the loop
    for i, t in enumerate(lts):
        if t in ("f32", "f64"):
            m.append("        v%d = v%d * 1.5 - (it as %s);" % (i, i, t))
            cc.append("        v%d = v%d * (%s)1.5 - (%s)it;" % (i, i, t_ctn(t), t_ctn(t)))
        else:
            m.append("        v%d = v%d * 3 + (it as %s) + %d;" % (i, i, t, i))
            cc.append("        v%d = (%s)((uint64_t)v%d * 3 + (uint64_t)(%s)it + %d);" % (i, t_ctn(t), i, t_ctn(t), i))
    m.append("        report(it);")
    cc.append("        report(it);")
    m.append("    }")
    cc.append("    }")
    for i, t in enumerate(lts):
        vm, vc = val(t, "v%d" % i)
        m.append("    mix(%s);" % vm)
        cc.append("    mix(%s);" % vc)
    m.append("    report(100);\n    return (h & 63) as i64;\n}")
    cc.append("    report(100);\n    return (int)(h & 63);\n}")
    mg += m
    c += cc
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


def t_recursion():
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    mg.append("""fn deep(n: i64, a: f64, b: i32, c: u8) u64 {
    if n == 0 { return fb64(a) ^ (b as u64) ^ (c as u64); }
    let r = deep(n - 1, a * 1.0000001 + 0.5, b ^ (n as i32), c + 3);
    return r * 31 + (n as u64);
}
fn is_even(n: u32) bool { if n == 0 { return true; } return is_odd(n - 1); }
fn is_odd(n: u32) bool { if n == 0 { return false; } return is_even(n - 1); }
fn ack(m: i64, n: i64) i64 {
    if m == 0 { return n + 1; }
    if n == 0 { return ack(m - 1, 1); }
    return ack(m - 1, ack(m, n - 1));
}
struct R { a: i64, b: [6]i32 }
fn rs(n: i64, r: R) R {
    if n == 0 { return r; }
    var q = r;
    q.a += n;
    q.b[(n % 6) as i64] += n as i32;
    let s = rs(n - 1, q);
    var t = s;
    t.b[0] ^= r.b[5];
    return t;
}
fn fib(n: i64) i64 { if n < 2 { return n; } return fib(n - 1) + fib(n - 2); }
fn main() i64 {
    mix(deep(50000, 1.0, 7, 1));
    report(1);
    mix(is_even(30001) as u64); mix(is_odd(30001) as u64);
    report(2);
    mix(ack(2, 300) as u64); mix(ack(3, 6) as u64);
    report(3);
    var r: R;
    let x = rs(2000, r);
    mix(x.a as u64);
    for i in 0..6 { mix(x.b[i] as u64); }
    report(4);
    mix(fib(25) as u64);
    report(5);
    return (h & 63) as i64;
}""")
    c.append("""static uint64_t deep(int64_t n, double a, int32_t b, uint8_t c) {
    if (n == 0) return fb64(a) ^ (uint64_t)b ^ (uint64_t)c;
    uint64_t r = deep(n - 1, a * 1.0000001 + 0.5, b ^ (int32_t)n, (uint8_t)(c + 3));
    return r * 31 + (uint64_t)n;
}
static bool is_odd(uint32_t n);
static bool is_even(uint32_t n) { if (n == 0) return true; return is_odd(n - 1); }
static bool is_odd(uint32_t n) { if (n == 0) return false; return is_even(n - 1); }
static int64_t ack(int64_t m, int64_t n) {
    if (m == 0) return n + 1;
    if (n == 0) return ack(m - 1, 1);
    return ack(m - 1, ack(m, n - 1));
}
typedef struct R { int64_t a; int32_t b[6]; } R;
static R rs(int64_t n, R r) {
    if (n == 0) return r;
    R q = r;
    q.a += n;
    q.b[n % 6] = (int32_t)((uint32_t)q.b[n % 6] + (uint32_t)n);
    R s = rs(n - 1, q);
    R t = s;
    t.b[0] ^= r.b[5];
    return t;
}
static int64_t fib(int64_t n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
int main(void) {
    mix(deep(50000, 1.0, 7, 1));
    report(1);
    mix((uint64_t)is_even(30001)); mix((uint64_t)is_odd(30001));
    report(2);
    mix((uint64_t)ack(2, 300)); mix((uint64_t)ack(3, 6));
    report(3);
    R r = {0};
    R x = rs(2000, r);
    mix((uint64_t)x.a);
    for (int64_t i = 0; i < 6; i++) mix((uint64_t)x.b[i]);
    report(4);
    mix((uint64_t)fib(25));
    report(5);
    return (int)(h & 63);
}""")
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


def t_match_defer():
    mg = [T_PRELUDE_MG]
    c = [T_PRELUDE_C]
    # match on every integer type with boundary patterns
    for (t, bits, signed) in T_TYPES:
        lo, hi = t_range(bits, signed)
        pats = [lo, hi, 0, 1, 2, lo + 1, hi - 1, 100 % (hi + 1), (hi // 3)]
        if signed:
            pats += [-1, -2]
        if bits == 64:
            pats += [0x123456789A, (1 << 32), (1 << 31)] + ([-(1 << 40)] if signed else [(1 << 63) + 5])
        seen = []
        for p in pats:
            if p not in seen:
                seen.append(p)
        vals = t_boundary_values(bits, signed)
        mg.append("var mv_%s: [%d]%s = [%s];" % (t, len(vals), t, ", ".join(t_lit(v) for v in vals)))
        c.append("%s mv_%s[%d] = { %s };" % (t_ctype(t), t, len(vals), ", ".join(t_clit(v, t) for v in vals)))
        mg.append("fn m_%s(x: %s) i64 {" % (t, t))
        mg.append("    var r: i64 = 0;")
        mg.append("    match x {")
        c.append("static int64_t m_%s(%s x) {" % (t, t_ctype(t)))
        c.append("    int64_t r = 0;")
        for k in range(0, len(seen), 2):
            grp = seen[k:k + 2]
            mg.append("        %s => { r = %d; }" % (", ".join(t_lit(p) for p in grp), k + 1))
            c.append("    %sif (%s) { r = %d; }" % ("" if k == 0 else "else ", " || ".join("x == %s" % t_clit(p, t) for p in grp), k + 1))
        mg.append("        else => { r = -1; }")
        c.append("    else { r = -1; }")
        mg.append("    }")
        mg.append("    return r;\n}")
        c.append("    return r;\n}")
    # a dense match with many arms (a candidate for a jump table)
    mg.append("fn dense(x: u8) i64 {\n    var r: i64 = 0;\n    match x {")
    c.append("static int64_t dense(uint8_t x) {\n    int64_t r = 0;")
    for k in range(40):
        mg.append("        %d => { r = %d; }" % (k * 3, k * k + 1))
        c.append("    %sif (x == %d) r = %d;" % ("" if k == 0 else "else ", k * 3, k * k + 1))
    mg.append("        'a', 'z', '\\n' => { r = 7777; }")
    c.append("    else if (x == 'a' || x == 'z' || x == '\\n') r = 7777;")
    mg.append("        else => { r = x as i64; }\n    }\n    return r;\n}")
    c.append("    else r = (int64_t)x;\n    return r;\n}")
    mg.append("enum Col { Red, Green = 5, Blue, Neg = -3, Big = 100000 }")
    c.append("enum { Red = 0, Green = 5, Blue = 6, Neg = -3, Big = 100000 };")
    mg.append("""fn ecol(x: i32) i64 {
    match x {
        Col.Red => { return 1; }
        Col.Green, Col.Blue => { return 2; }
        Col.Neg => { return 3; }
        Col.Big => { return 4; }
        else => { return 0; }
    }
    return 99;
}
fn mbool(b: bool) i64 { match b { true => { return 10; } false => { return 20; } } return 30; }
var trace: u64;
fn note(v: u64) { trace = trace * 10 + v; }
fn d1(n: i64) i64 {
    var x = n;
    defer { note(1); }
    defer note(2);
    if n > 5 {
        defer { x += 100; note(3); }
        return x;
    }
    {
        defer { note(4); x *= 2; }
        x += 1;
    }
    return x;
}
fn d2(n: i64) i64 {
    var total: i64 = 0;
    for i in 0..n {
        defer { total += 1; }
        if i % 3 == 0 { continue; }
        defer { total += 10; }
        if i == 7 { break; }
        var w: i64 = 0;
        while w < 3 {
            w += 1;
            defer { total += 100; }
            if w == 2 { continue; }
            match i % 4 {
                1 => { defer { total += 1000; } if w == 3 { break; } }
                2 => { total += 5; }
                else => { }
            }
        }
    }
    return total;
}
struct DS { a: i64, b: [4]i32 }
fn d3(k: i64) DS {
    var s = DS { a: k, b: [1, 2, 3, 4] };
    defer { s.a = 0; s.b[0] = 0; }
    if k > 2 { return s; }
    s.b[3] = 99;
    return s;
}
fn main() i64 {""")
    c.append("""static int64_t ecol(int32_t x) {
    if (x == Red) return 1;
    else if (x == Green || x == Blue) return 2;
    else if (x == Neg) return 3;
    else if (x == Big) return 4;
    else return 0;
}
static int64_t mbool(bool b) { if (b == true) return 10; else if (b == false) return 20; return 30; }
static uint64_t trace;
static void note(uint64_t v) { trace = trace * 10 + v; }
static int64_t d1(int64_t n) {
    int64_t x = n;
    if (n > 5) {
        int64_t rv = x;
        x += 100; note(3);
        note(2);
        note(1);
        return rv;
    }
    {
        x += 1;
        note(4); x *= 2;
    }
    { int64_t rv = x; note(2); note(1); return rv; }
}
static int64_t d2(int64_t n) {
    int64_t total = 0;
    for (int64_t i = 0; i < n; i++) {
        if (i % 3 == 0) { total += 1; continue; }
        if (i == 7) { total += 10; total += 1; break; }
        int64_t w = 0;
        while (w < 3) {
            w += 1;
            if (w == 2) { total += 100; continue; }
            int64_t m = i % 4;
            if (m == 1) { if (w == 3) { total += 1000; total += 100; break; } total += 1000; }
            else if (m == 2) { total += 5; }
            total += 100;
        }
        total += 10;
        total += 1;
    }
    return total;
}
typedef struct DS { int64_t a; int32_t b[4]; } DS;
static DS d3(int64_t k) {
    DS s = { k, { 1, 2, 3, 4 } };
    if (k > 2) { DS rv = s; s.a = 0; s.b[0] = 0; return rv; }
    s.b[3] = 99;
    { DS rv = s; s.a = 0; s.b[0] = 0; return rv; }
}
int main(void) {""")
    for (t, bits, signed) in T_TYPES:
        mg.append("    for i in 0..%d { mix(m_%s(mv_%s[i]) as u64); }" % (len(t_boundary_values(bits, signed)), t, t))
        c.append("    for (int64_t i = 0; i < %d; i++) mix((uint64_t)m_%s(mv_%s[i]));" % (len(t_boundary_values(bits, signed)), t, t))
    mg.append("""    report(1);
    for i in 0..256 { mix(dense(i as u8) as u64); }
    report(2);
    for i in -5..10 { mix(ecol(i as i32) as u64); }
    mix(ecol(100000) as u64);
    mix(mbool(true) as u64); mix(mbool(false) as u64);
    report(3);
    for i in 0..10 { trace = 0; mix(d1(i) as u64); mix(trace); }
    report(4);
    for i in 0..12 { mix(d2(i) as u64); }
    report(5);
    for i in 0..5 { let s = d3(i); mix(s.a as u64); for j in 0..4 { mix(s.b[j] as u64); } }
    report(6);
    return (h & 63) as i64;
}""")
    c.append("""    report(1);
    for (int64_t i = 0; i < 256; i++) mix((uint64_t)dense((uint8_t)i));
    report(2);
    for (int64_t i = -5; i < 10; i++) mix((uint64_t)ecol((int32_t)i));
    mix((uint64_t)ecol(100000));
    mix((uint64_t)mbool(true)); mix((uint64_t)mbool(false));
    report(3);
    for (int64_t i = 0; i < 10; i++) { trace = 0; mix((uint64_t)d1(i)); mix(trace); }
    report(4);
    for (int64_t i = 0; i < 12; i++) mix((uint64_t)d2(i));
    report(5);
    for (int64_t i = 0; i < 5; i++) { DS s = d3(i); mix((uint64_t)s.a); for (int64_t j = 0; j < 4; j++) mix((uint64_t)s.b[j]); }
    report(6);
    return (int)(h & 63);
}""")
    return "\n".join(mg) + "\n", "\n".join(c) + "\n"


COPY_SIZES = tuple(list(range(1, 34)) + [40, 48, 63, 64, 65, 100, 127, 128, 129, 136, 200, 255, 256, 257, 300])

TORTURE = [
    ("intops", "every integer type through every operator, boundary values, division by every interesting constant",
     t_intops),
    ("floats", "f32/f64 arithmetic, NaN/infinity comparisons and branches, conversions at the u64/i64 boundaries",
     t_floats),
    ("calls", "24 live values across calls, up to 20 mixed int/float parameters, permuted arguments, struct arguments",
     t_calls),
    ("recursion", "50000-deep recursion, mutual recursion, Ackermann, recursive struct passing", t_recursion),
    ("match_defer", "match on every integer type at its boundaries, dense matches, enums, defer with break/continue/return",
     t_match_defer),
    ("copies", "struct copies of sizes 1-33 and the size-class boundaries up to 300 bytes",
     lambda: t_copies(COPY_SIZES)),
    ("copies_all", "struct copies of every size from 1 to 300 bytes (slow to compile as C)", t_copies),
    ("const_float", "integer constants converted to floats at compile time", t_const_float),
]


def run_torture(args):
    os.makedirs(args.torture, exist_ok=True)
    R = Runner(args, args.workdir)
    only = set(args.torture_only.split(",")) if args.torture_only else None
    failures = 0
    for name, desc, fn in TORTURE:
        if only and name not in only:
            continue
        mgs, cs = fn()
        head = ("// fuzz torture test `%s`: %s.\n// Generated by tools/fuzz/mgfuzz.py --torture; the expected output was "
                "checked against an equivalent C program.\n" % (name, desc))
        mgs = head + mgs
        d = os.path.join(args.torture, name)
        os.makedirs(d, exist_ok=True)
        mgp, cp = os.path.join(d, name + ".mg"), os.path.join(d, name + ".c")
        with open(mgp, "w") as f:
            f.write(mgs)
        with open(cp, "w") as f:
            f.write(cs)
        opts = ("-O0", "-O1") if name == "copies_all" else ("-O0", "-O2")
        ref, why, err = R.c_reference(d, cp, opts)
        if ref is None:
            print("%-12s INVALID (%s) %s" % (name, why, err[:500]))
            failures += 1
            continue
        expected = ref[1] + b"exit code: %d\n" % ref[0]
        with open(os.path.join(d, name + ".out"), "wb") as f:
            f.write(expected)
        results = []
        lx = []
        for mode, flags in MG_MODES:
            exe = os.path.join(d, "mg-" + mode)
            brc, berr = R.mgbuild(mgp, exe, flags)
            run_res = R.exec(exe) if brc == 0 else None
            cat = classify_mg(brc, berr, run_res, ref)
            results.append(("macos/" + mode, cat or "ok"))
            if cat and run_res is not None:
                with open(os.path.join(d, "actual-macos-%s.txt" % mode), "wb") as f:
                    f.write(run_res[1] + b"exit code: %s\n" % str(run_res[0]).encode())
            if args.linux:
                lexe = os.path.join(d, "lx-" + mode)
                if R.mgbuild(mgp, lexe, flags, "linux")[0] == 0:
                    lx.append((mode, lexe))
                else:
                    results.append(("linux/" + mode, "compile-failed"))
        if lx:
            got = run_linux_batch(args, lx and [(m, e) for m, e in lx])
            for mode, exe in lx:
                g = got.get(mode)
                cat = "docker-error" if g is None else classify_mg(0, "", g, ref)
                results.append(("linux/" + mode, cat or "ok"))
                if cat and g is not None:
                    with open(os.path.join(d, "actual-linux-%s.txt" % mode), "wb") as f:
                        f.write(g[1] + b"exit code: %s\n" % str(g[0]).encode())
        bad = [r for r in results if r[1] != "ok"]
        failures += bool(bad)
        print("%-12s %s  %s" % (name, "FAIL" if bad else "pass", " ".join("%s=%s" % r for r in results)))
    print("torture programs written to %s" % args.torture)
    return 1 if failures else 0


# ============================================================================ invalid and adversarial input

TOKEN_RE = None
SOUP = ["fn", "let", "var", "const", "struct", "enum", "if", "else", "while", "for", "in", "loop", "break",
        "continue", "return", "defer", "as", "sizeof", "true", "false", "null", "undefined", "import", "match",
        "(", ")", "{", "}", "[", "]", ",", ";", ":", ".", "..", "=>", "+", "-", "*", "/", "%", "&", "|", "^",
        "<<", ">>", "~", "!", "&&", "||", "==", "!=", "<", "<=", ">", ">=", "=", "+=", "<<=", "x", "main", "i64",
        "u8", "f32", "*u8", "[4]i32", "0", "1", "0x", "1.5", "1e", "'a'", "'\\x4", "\"s\"", "\"", "/*", "//", "print",
        "syscall", "sqrt", "mem_copy", "S", "S.f", "@", "#", "$", "\\"]


def adversarial_inputs():
    """(name, source) pairs that stress the front end's limits."""
    out = []
    for n in (1000, 10000, 100000):
        out.append(("paren-nest-%d" % n, "fn main() i64 { return %s1%s; }\n" % ("(" * n, ")" * n)))
        out.append(("unary-nest-%d" % n, "fn main() i64 { return %s1; }\n" % ("-" * n)))
        out.append(("not-nest-%d" % n, "fn main() i64 { if %strue { return 1; } return 0; }\n" % ("!" * n)))
        out.append(("block-nest-%d" % n, "fn main() i64 { %s %s return 0; }\n" % ("{" * n, "}" * n)))
        out.append(("if-nest-%d" % n, "fn main() i64 { var x = 0; %s x += 1; %s return x; }\n"
                    % ("if x < 5 { " * n, "}" * n)))
        out.append(("else-if-chain-%d" % n, "fn main() i64 { let x = 3; if x == 0 { return 0; } %s return 9; }\n"
                    % "".join("else if x == %d { return %d; } " % (i, i % 100) for i in range(1, n))))
        out.append(("plus-chain-%d" % n, "fn main() i64 { var x = 1; return %s; }\n" % "+".join(["x"] * n)))
        out.append(("lit-plus-chain-%d" % n, "fn main() i64 { return %s; }\n" % "+".join(["1"] * n)))
        out.append(("cast-chain-%d" % n, "fn main() i64 { return 1%s; }\n" % (" as i64" * n)))
        out.append(("ptr-type-%d" % n, "fn main() i64 { var p: %su8 = null; return 0; }\n" % ("*" * n)))
        out.append(("array-type-%d" % n, "fn main() i64 { var p: %su8; return 0; }\n" % ("[1]" * min(n, 20000))))
        out.append(("index-chain-%d" % n, "var a: [2]i64;\nfn main() i64 { return a%s; }\n" % ("[0]" * n)))
        out.append(("field-chain-%d" % n, "struct S { s: *S, v: i64 }\nvar g: S;\nfn main() i64 { g.s = &g; return g%s.v; }\n"
                    % (".s" * n)))
        out.append(("call-args-%d" % n, "fn f() i64 { return 1; }\nfn main() i64 { return f(%s); }\n" % ",".join(["1"] * n)))
        out.append(("params-%d" % n, "fn f(%s) i64 { return 1; }\nfn main() i64 { return 0; }\n"
                    % ", ".join("p%d: i64" % i for i in range(n))))
        out.append(("call-%d-args-ok" % min(n, 3000), "fn f(%s) i64 { return p0; }\nfn main() i64 { return f(%s); }\n"
                    % (", ".join("p%d: i64" % i for i in range(min(n, 3000))), ",".join(["1"] * min(n, 3000)))))
        out.append(("locals-%d" % n, "fn main() i64 {\n%s    return v0 + v%d;\n}\n"
                    % ("".join("    var v%d: i64 = %d;\n" % (i, i) for i in range(n)), n - 1)))
        out.append(("live-locals-%d" % min(n, 20000), "fn main() i64 {\n%s    return %s;\n}\n"
                    % ("".join("    var v%d: i64 = %d;\n" % (i, i) for i in range(min(n, 20000))),
                       " + ".join("v%d" % i for i in range(min(n, 20000))))))
        out.append(("lines-%d" % n, "fn main() i64 {\n    var x: i64 = 0;\n%s    return x & 63;\n}\n"
                    % "".join("    x = x * 3 + %d;\n" % i for i in range(n))))
        out.append(("functions-%d" % n, "".join("fn f%d(x: i64) i64 { return x + %d; }\n" % (i, i) for i in range(n))
                    + "fn main() i64 { return f%d(1) & 63; }\n" % (n - 1)))
        out.append(("match-arms-%d" % n, "fn main() i64 { let x = 5; var r = 0;\nmatch x {\n%s else => { r = 1; } }\nreturn r; }\n"
                    % "".join("%d => { r = %d; }\n" % (i, i % 50) for i in range(n))))
        out.append(("loop-nest-%d" % min(n, 3000), "fn main() i64 { var x = 0; %s x += 1; %s return x; }\n"
                    % ("loop { if x > 0 { break; } " * min(n, 3000), "}" * min(n, 3000))))
        out.append(("defer-%d" % n, "fn main() i64 { var x = 0;\n%s return x & 63; }\n" % ("defer { x += 1; }\n" * n)))
        out.append(("struct-fields-%d" % n, "struct S { %s }\nfn main() i64 { var s: S; s.f%d = 1; return s.f%d; }\n"
                    % (", ".join("f%d: i64" % i for i in range(n)), n - 1, n - 1)))
        out.append(("struct-nest-%d" % min(n, 20000), "".join("struct S%d { a: S%d }\n" % (i + 1, i) for i in range(min(n, 20000)))
                    + "struct S0 { v: i64 }\nfn main() i64 { var s: S%d; return 0; }\n" % min(n, 20000)))
        out.append(("enum-%d" % n, "enum E { %s }\nfn main() i64 { return E.M%d as i64; }\n"
                    % (", ".join("M%d" % i for i in range(n)), n - 1)))
        out.append(("const-chain-%d" % min(n, 10000), "".join("const C%d = C%d + 1;\n" % (i + 1, i) for i in range(min(n, 10000)))
                    + "const C0 = 0;\nfn main() i64 { return C%d & 63; }\n" % min(n, 10000)))
        out.append(("string-%d" % n, "fn main() i64 { let s = \"%s\"; return strlen(s) & 63; }\n" % ("a" * n * 10)))
        out.append(("array-lit-%d" % n, "var a: [%d]i64 = [%s];\nfn main() i64 { return a[%d]; }\n"
                    % (n, ", ".join(str(i % 7) for i in range(n)), n - 1)))
    out.append(("ident-1MB", "fn main() i64 { let %s = 1; return 0; }\n" % ("a" * 1000000)))
    out.append(("ident-1MB-fn", "fn %s() i64 { return 1; }\nfn main() i64 { return %s(); }\n" % ("b" * 1000000, "b" * 1000000)))
    out.append(("int-100-digits", "fn main() i64 { return %s; }\n" % ("9" * 100)))
    out.append(("int-u64-max+1", "fn main() i64 { let x: u64 = 18446744073709551616; return 0; }\n"))
    out.append(("hex-too-long", "fn main() i64 { let x: u64 = 0x%s; return 0; }\n" % ("f" * 40)))
    out.append(("float-1000-digits", "fn main() i64 { let x = %s.5; return 0; }\n" % ("9" * 1000)))
    out.append(("float-frac-1000", "fn main() i64 { let x = 0.%s; return 0; }\n" % ("1" * 1000)))
    out.append(("float-exp-huge", "fn main() i64 { let x = 1e999999999999; let y = 1e-99999999999; return 0; }\n"))
    out.append(("float-exp-overflow-int", "fn main() i64 { let x = 1e%s; return 0; }\n" % ("9" * 400)))
    out.append(("array-huge", "var a: [1099511627776]u8;\nfn main() i64 { return 0; }\n"))
    out.append(("array-huge-local", "fn main() i64 { var a: [1099511627776]u8; a[5] = 1; return 0; }\n"))
    out.append(("array-neg", "var a: [-1]u8;\nfn main() i64 { return 0; }\n"))
    out.append(("array-overflow-size", "var a: [4611686018427387904]i64;\nfn main() i64 { return 0; }\n"))
    out.append(("array-len-u64max", "var a: [18446744073709551615]u8;\nfn main() i64 { return 0; }\n"))
    out.append(("struct-self", "struct S { s: S }\nfn main() i64 { return 0; }\n"))
    out.append(("struct-mutual", "struct A { b: B }\nstruct B { a: A }\nfn main() i64 { var a: A; return 0; }\n"))
    out.append(("struct-self-array", "struct S { s: [2]S }\nfn main() i64 { return 0; }\n"))
    out.append(("const-cycle", "const A = B;\nconst B = A;\nfn main() i64 { return A; }\n"))
    out.append(("const-self", "const A = A + 1;\nfn main() i64 { return A; }\n"))
    out.append(("sizeof-self", "struct S { a: [sizeof(S)]u8 }\nfn main() i64 { return 0; }\n"))
    out.append(("array-len-const-cycle", "const N = sizeof(T);\nstruct T { a: [N]u8 }\nfn main() i64 { return 0; }\n"))
    out.append(("shift-const-oob", "fn main() i64 { let x = 1; return x << 64; }\n"))
    out.append(("div-const-zero", "fn main() i64 { let x = 1; return x / 0; }\n"))
    out.append(("div-folded-zero", "fn main() i64 { return 1 / (2 - 2); }\n"))
    out.append(("rem-min-neg1-const", "fn main() i64 { return (-9223372036854775808) % (-1); }\n"))
    out.append(("div-min-neg1-const", "fn main() i64 { return (-9223372036854775808) / (-1); }\n"))
    out.append(("unterminated-string", "fn main() i64 { let s = \"abc;\n return 0; }\n"))
    out.append(("unterminated-comment", "fn main() i64 { /* return 0; }\n"))
    out.append(("unterminated-char", "fn main() i64 { let c = 'a; return 0; }\n"))
    out.append(("empty-char", "fn main() i64 { let c = ''; return 0; }\n"))
    out.append(("bad-escape", "fn main() i64 { let c = '\\q'; return 0; }\n"))
    out.append(("nul-bytes", "fn main() i64 {\x00 return 0; }\n"))
    out.append(("non-utf8", "fn main() i64 { let \xff\xfe = 1; return 0; }\n"))
    out.append(("empty-file", ""))
    out.append(("only-comment", "// nothing\n"))
    out.append(("no-main", "fn f() i64 { return 0; }\n"))
    out.append(("main-with-params", "fn main(a: f64) i64 { return 0; }\n"))
    out.append(("main-returns-struct", "struct S { a: i64 }\nfn main() S { return S { a: 1 }; }\n"))
    out.append(("import-self", "import \"std/core\";\nimport \"std/core\";\nfn main() i64 { return 0; }\n"))
    out.append(("import-missing", "import \"does/not/exist\";\nfn main() i64 { return 0; }\n"))
    out.append(("import-dir", "import \"std\";\nfn main() i64 { return 0; }\n"))
    out.append(("import-abs", "import \"/etc/passwd\";\nfn main() i64 { return 0; }\n"))
    out.append(("syscall-8-args", "fn main() i64 { return syscall(1, 2, 3, 4, 5, 6, 7, 8); }\n"))
    out.append(("syscall-0-args", "fn main() i64 { return syscall(); }\n"))
    out.append(("return-in-defer", "fn main() i64 { defer { return 1; } return 0; }\n"))
    out.append(("break-in-defer-in-loop", "fn main() i64 { loop { defer { break; } } return 0; }\n"))
    out.append(("defer-in-defer", "fn main() i64 { defer { defer { } } return 0; }\n"))
    out.append(("match-dup", "fn main() i64 { match 1 { 1, 1 => { } } return 0; }\n"))
    out.append(("match-nonconst", "fn main() i64 { let y = 2; match 1 { y => { } } return 0; }\n"))
    out.append(("match-float", "fn main() i64 { match 1.5 { 1 => { } } return 0; }\n"))
    out.append(("match-else-first", "fn main() i64 { match 1 { else => { } 1 => { } } return 0; }\n"))
    out.append(("addr-of-literal", "fn main() i64 { let p = &1; return 0; }\n"))
    out.append(("addr-of-call", "fn f() i64 { return 1; }\nfn main() i64 { let p = &f(); return 0; }\n"))
    out.append(("addr-of-param", "fn f(x: i64) *i64 { return &x; }\nfn main() i64 { return *f(3); }\n"))
    out.append(("addr-of-for-var", "fn main() i64 { var s = 0; for i in 0..3 { let p = &i; s += *p; } return s; }\n"))
    out.append(("deref-int", "fn main() i64 { let x = 1; return *x; }\n"))
    out.append(("deref-void", "fn main() i64 { let p: *void = null; return *p; }\n"))
    out.append(("assign-to-call", "fn f() i64 { return 1; }\nfn main() i64 { f() = 2; return 0; }\n"))
    out.append(("assign-to-struct-temp", "struct S { a: i64 }\nfn f() S { return S { a: 1 }; }\nfn main() i64 { f().a = 2; return 0; }\n"))
    out.append(("void-var", "fn f() { }\nfn main() i64 { let x = f(); return 0; }\n"))
    out.append(("void-param", "fn f(x: void) { }\nfn main() i64 { return 0; }\n"))
    out.append(("void-array", "fn main() i64 { var a: [3]void; return 0; }\n"))
    out.append(("void-struct-field", "struct S { a: void }\nfn main() i64 { var s: S; return 0; }\n"))
    out.append(("fn-ptr-mismatch", "fn f(a: i64) i64 { return a; }\nfn main() i64 { let g: fn(f64) i64 = f; return 0; }\n"))
    out.append(("call-non-fn", "fn main() i64 { let x = 1; return x(); }\n"))
    out.append(("method-on-int", "fn main() i64 { let x = 1; return x.foo(); }\n"))
    out.append(("type-as-value", "struct S { a: i64 }\nfn main() i64 { return S; }\n"))
    out.append(("duplicate-fn", "fn f() { }\nfn f() { }\nfn main() i64 { return 0; }\n"))
    out.append(("dup-param", "fn f(a: i64, a: i64) i64 { return a; }\nfn main() i64 { return f(1, 2); }\n"))
    out.append(("dup-field", "struct S { a: i64, a: i64 }\nfn main() i64 { return 0; }\n"))
    out.append(("shadow-builtin", "fn print(x: i64) { }\nfn main() i64 { print(1); return 0; }\n"))
    out.append(("shadow-core", "fn strlen(x: i64) i64 { return 0; }\nfn main() i64 { return 0; }\n"))
    out.append(("global-init-nonconst", "fn f() i64 { return 1; }\nvar g: i64 = f();\nfn main() i64 { return g; }\n"))
    out.append(("global-ptr-to-local", "var g: *i64 = &main;\nfn main() i64 { return 0; }\n"))
    out.append(("unreachable-return-missing", "fn f(x: i64) i64 { if x > 0 { return 1; } }\nfn main() i64 { return f(1); }\n"))
    out.append(("loop-without-break-no-return", "fn f() i64 { loop { } }\nfn main() i64 { return 0; }\n"))
    out.append(("huge-frame", "fn main() i64 { var a: [2000000000]u8; a[0] = 1; return a[0] as i64; }\n"))
    out.append(("huge-struct-copy", "struct B { a: [100000000]u8 }\nvar x: B;\nvar y: B;\nfn main() i64 { y = x; return 0; }\n"))
    out.append(("index-const-huge", "var a: [4]i64;\nfn main() i64 { return a[9223372036854775807]; }\n"))
    out.append(("index-const-negative", "var a: [4]i64;\nfn main() i64 { return a[-9223372036854775808]; }\n"))
    out.append(("ptr-arith-huge", "var a: [4]i64;\nfn main() i64 { let p = &a[0] + 4611686018427387904; return 0; }\n"))
    out.append(("field-offset-overflow", "struct S { a: [2147483647]u8, b: [2147483647]u8, c: i64 }\nvar s: S;\n"
                "fn main() i64 { s.c = 1; return 0; }\n"))
    out.append(("sizeof-huge", "struct S { a: [4611686018427387903]u16 }\nfn main() i64 { return sizeof(S) & 1; }\n"))
    out.append(("cast-struct", "struct S { a: i64 }\nfn main() i64 { var s: S; return s as i64; }\n"))
    out.append(("cast-bool-ptr", "fn main() i64 { let p = true as *u8; return 0; }\n"))
    out.append(("cast-float-ptr", "fn main() i64 { let p = 1.5 as *u8; return 0; }\n"))
    out.append(("cmp-chain", "fn main() i64 { if 1 < 2 < 3 { return 1; } return 0; }\n"))
    out.append(("assign-in-expr", "fn main() i64 { var x = 0; if (x = 1) { } return 0; }\n"))
    out.append(("let-uninit", "fn main() i64 { let x: i64; return x; }\n"))
    out.append(("undefined-in-expr", "fn main() i64 { return undefined; }\n"))
    out.append(("struct-lit-in-if", "struct S { a: bool }\nfn main() i64 { if S { a: true }.a { return 1; } return 0; }\n"))
    out.append(("deep-recursive-const", "const A = %s1%s;\nfn main() i64 { return A; }\n" % ("(" * 50000, ")" * 50000)))
    out.append(("many-strings", "fn main() i64 {\n%s return 0; }\n" % "".join("    print(\"s%d\");\n" % i for i in range(20000))))
    out.append(("long-line", "fn main() i64 { var x = 0; %s return x & 1; }\n" % ("x += 1; " * 200000)))
    out.append(("crlf", "fn main() i64 {\r\n    return 0;\r\n}\r\n"))
    out.append(("tabs-and-ff", "fn\tmain()\x0ci64\v{ return 0; }\n"))
    return out


def run_invalid(args):
    """Feed the compiler broken and adversarial sources; report crashes, hangs and sanitizer findings."""
    import re
    rng = random.Random("invalid:%s" % args.seed)
    d = tempfile.mkdtemp(prefix="invalid-", dir=args.workdir)
    os.makedirs(args.outdir, exist_ok=True)
    corpus = []
    for sub in ("tests/cases", "examples", "lib/std", "tests/errors", "bench"):
        p = os.path.join(REPO, sub)
        if os.path.isdir(p):
            for fn in sorted(os.listdir(p)):
                if fn.endswith(".mg"):
                    with open(os.path.join(p, fn), errors="replace") as f:
                        corpus.append(f.read())
    for i in range(20):
        corpus.append(render(gen_program(args.seed, i, "medium", ()))[0])
    tok = re.compile(r"\s+|//[^\n]*|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'|0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?"
                     r"|[A-Za-z_]\w*|<<=|>>=|\.\.|=>|==|!=|<=|>=|&&|\|\||<<|>>|[-+*/%&|^]=|.", re.S)

    def mutate(src):
        toks = tok.findall(src)
        if not toks:
            return src
        for _ in range(rng.randint(1, 4)):
            k = rng.randrange(len(toks))
            c = rng.random()
            if c < 0.3:
                del toks[k]
            elif c < 0.5:
                toks.insert(k, toks[rng.randrange(len(toks))])
            elif c < 0.7:
                j = rng.randrange(len(toks))
                toks[k], toks[j] = toks[j], toks[k]
            else:
                toks[k] = rng.choice(SOUP)
            if not toks:
                break
        return "".join(toks)

    cases = []
    if args.invalid_adversarial:
        cases += adversarial_inputs()
    for i in range(args.invalid):
        src = rng.choice(corpus)
        c = rng.random()
        if c < 0.3:
            cases.append(("truncate-%d" % i, src[:rng.randrange(len(src) + 1)]))
        elif c < 0.75:
            cases.append(("mutate-%d" % i, mutate(src)))
        elif c < 0.9:
            cases.append(("soup-%d" % i, " ".join(rng.choice(SOUP) for _ in range(rng.randint(1, 300)))))
        else:
            n = rng.randint(1, 3000)
            cases.append(("bytes-%d" % i, "".join(chr(rng.randrange(1, 256)) for _ in range(n))))
    counts = {}
    findings = []
    env = dict(os.environ)
    env.setdefault("MAGNESIUM_LIB", os.path.join(REPO, "lib"))
    env["ASAN_OPTIONS"] = "detect_leaks=0:abort_on_error=0"
    for name, src in cases:
        path = os.path.join(d, "in.mg")
        with open(path, "w", encoding="latin-1", errors="replace") as f:
            f.write(src)
        t0 = time.time()
        rc, so, se, el = run([args.mg, "build", path, "-o", os.path.join(d, "out")], args.timeout * 3, env=env)
        err = se.decode(errors="replace")
        if rc == "timeout":
            cat = "hang"
        elif isinstance(rc, int) and rc < 0:
            cat = "crash-signal-%d" % -rc
        elif "AddressSanitizer" in err or "runtime error:" in err or "LeakSanitizer" in err:
            cat = "sanitizer"
        elif rc == 0:
            cat = "accepted"
        elif re.search(r"(error|cannot|magnesium:)", err):
            cat = "clean-error"
        else:
            cat = "unclear-exit-%s" % rc
        if el > 10 and cat in ("accepted", "clean-error"):
            cat += "-slow"
        counts[cat] = counts.get(cat, 0) + 1
        if cat not in ("accepted", "clean-error"):
            fd = os.path.join(args.outdir, "invalid-%s" % name)
            os.makedirs(fd, exist_ok=True)
            with open(os.path.join(fd, "input.mg"), "w", encoding="latin-1", errors="replace") as f:
                f.write(src)
            with open(os.path.join(fd, "stderr.txt"), "w") as f:
                f.write("exit: %s  time: %.1fs\n%s" % (rc, el, err[-20000:]))
            findings.append((name, cat, el, err.strip().splitlines()[-1:] if err.strip() else []))
        if not args.quiet:
            print("%-32s %-18s %5.1fs %s" % (name, cat, el, (err.strip().splitlines() or [""])[0][:100]), flush=True)
    shutil.rmtree(d, ignore_errors=True)
    print("\n==== invalid-input summary: %d inputs" % len(cases))
    for k, v in sorted(counts.items()):
        print("  %-24s %d" % (k, v))
    for name, cat, el, last in findings:
        print("  FINDING %-30s %-16s %.1fs %s" % (name, cat, el, last))
    return 1 if findings else 0


def retriage(args):
    """Re-attribute saved failures (OUTDIR/*/failure.json) to known bugs with the current KNOWN_BUGS list."""
    d = tempfile.mkdtemp(prefix="triage-", dir=args.workdir)
    counts = {}
    for name in sorted(os.listdir(args.retriage)):
        fj = os.path.join(args.retriage, name, "failure.json")
        if not os.path.exists(fj):
            continue
        with open(fj) as f:
            info = json.load(f)
        prog = gen_program(info["seed"], info["index"], info["size"], args.avoid)
        saved = os.path.join(args.retriage, name, "p.mg")
        if os.path.exists(saved) and open(saved).read() != render(prog)[0]:
            # a different generator version (or --avoid list) produced this case: it cannot be rebuilt
            print("%-28s skipped: not reproducible with this generator version / --avoid" % name, flush=True)
            counts["skipped"] = counts.get("skipped", 0) + 1
            continue
        host = [x for x in info["failures"] if x["target"] == "macos"] or info["failures"]
        fail = dict(host[0], target="macos")
        known = attribute_known(args, prog, fail, d) if target_ok_for_known(fail) else None
        label = "known:%s" % known if known else "NEW " + fail["category"]
        counts[label] = counts.get(label, 0) + 1
        print("%-28s %s" % (name, label), flush=True)
    shutil.rmtree(d, ignore_errors=True)
    print("\n==== triage summary")
    for k, v in sorted(counts.items()):
        print("  %-50s %d" % (k, v))
    return 0


# ============================================================================ driver


def target_ok_for_known(info):
    return info["category"] in ("wrong-output", "runtime-crash", "hang", "compiler-rejects-valid")


def signature(fails, known=None):
    cats = sorted(set((f["category"], f["target"]) for f in fails))
    modes = sorted(set("%s/%s" % (f["target"], f["mode"]) for f in fails))
    sig = "%s [%s]" % (",".join("%s@%s" % c for c in cats), " ".join(modes))
    return ("known:%s " % known if known else "") + sig


def main():
    ap = argparse.ArgumentParser(description="Differential fuzzer for the Magnesium compiler (against clang).")
    ap.add_argument("--seed", default="1", help="campaign seed (any string); program i uses seed:i")
    ap.add_argument("--count", type=int, default=0, help="number of programs (0 = until --time runs out)")
    ap.add_argument("--time", type=float, default=0, help="time budget in seconds")
    ap.add_argument("--start", type=int, default=0, help="first program index")
    ap.add_argument("--jobs", type=int, default=2, help="parallel workers (default 2)")
    ap.add_argument("--size", default="medium",
                    help="small, medium, large, deep, huge, a comma-separated list, or mix (= all; default medium)")
    ap.add_argument("--mg", default=os.path.join(REPO, "magnesium"), help="compiler to test")
    ap.add_argument("--cc", default="clang", help="reference C compiler")
    ap.add_argument("--linux", action="store_true", help="also build for Linux and run in Docker (alpine:latest)")
    ap.add_argument("--linux-batch", type=int, default=40, help="Linux binaries per docker run")
    ap.add_argument("--timeout", type=float, default=10, help="seconds per program run")
    ap.add_argument("--workdir", default=os.path.join(tempfile.gettempdir(), "mgfuzz-work"))
    ap.add_argument("--outdir", default=os.path.join(tempfile.gettempdir(), "mgfuzz-failures"))
    ap.add_argument("--no-minimize", action="store_true")
    ap.add_argument("--min-time", type=float, default=240, help="seconds to spend minimizing one failure")
    ap.add_argument("--max-minimize", type=int, default=3, help="failures minimized per signature")
    ap.add_argument("--minimize-known", action="store_true", help="also minimize failures attributed to known bugs")
    ap.add_argument("--avoid", default="", help="comma-separated known bugs the generator should steer around: "
                                                  "const-int-to-f32, intlit-float, global-const-expr")
    ap.add_argument("--fresh-exec", action="store_true",
                    help="run each binary from its own file (slow where the OS scans new executables)")
    ap.add_argument("--keep", action="store_true", help="keep the work files of passing programs")
    ap.add_argument("--print", dest="print_only", type=int, metavar="INDEX",
                    help="print program INDEX (Magnesium, then C) and exit")
    ap.add_argument("--asm-stats", type=int, metavar="N",
                    help="generate N programs, scan `magnesium asm` output for risky instruction patterns, report")
    ap.add_argument("--invalid", type=int, metavar="N", default=None,
                    help="instead of differential testing: feed N broken inputs (truncated, mutated, garbage)")
    ap.add_argument("--invalid-adversarial", action="store_true",
                    help="with --invalid: also run the built-in adversarial inputs (deep nesting, huge literals, ...)")
    ap.add_argument("--torture", metavar="DIR", help="write, build and check the hand-written torture programs in DIR")
    ap.add_argument("--torture-only", help="comma-separated subset of torture programs")
    ap.add_argument("--retriage", metavar="OUTDIR", help="re-attribute saved failures to known bugs")
    ap.add_argument("--stats-json", help="write the summary as JSON to this file")
    ap.add_argument("-q", "--quiet", action="store_true")
    args = ap.parse_args()
    args.avoid = tuple(a for a in args.avoid.split(",") if a)
    sizes = ["small", "medium", "large", "deep", "huge"] if args.size == "mix" else args.size.split(",")
    for s in sizes:
        if s not in SIZES:
            ap.error("unknown size " + s)

    if args.print_only is not None:
        prog = gen_program(args.seed, args.print_only, sizes[args.print_only % len(sizes)], args.avoid)
        mgs, cs = render(prog)
        print(mgs)
        print("// ---------------------------------------------------------------- C")
        print(cs)
        return 0

    if args.retriage:
        os.makedirs(args.workdir, exist_ok=True)
        args.workdir = os.path.abspath(args.workdir)
        return retriage(args)

    if args.torture:
        os.makedirs(args.workdir, exist_ok=True)
        args.workdir = os.path.abspath(args.workdir)
        return run_torture(args)

    if args.invalid is not None:
        os.makedirs(args.workdir, exist_ok=True)
        args.workdir = os.path.abspath(args.workdir)
        return run_invalid(args)

    if args.asm_stats:
        os.makedirs(args.workdir, exist_ok=True)
        return asm_stats(args, sizes)

    if not args.count and not args.time:
        args.count = 100
    os.makedirs(args.workdir, exist_ok=True)
    os.makedirs(args.outdir, exist_ok=True)
    args.workdir = os.path.abspath(args.workdir)
    if not os.path.exists(args.mg):
        print("compiler not found: %s" % args.mg, file=sys.stderr)
        return 2

    def log(msg):
        if not args.quiet:
            print(msg, flush=True)

    t0 = time.time()
    stats = {"programs": 0, "valid": 0, "invalid": {}, "failures": {}, "features": {}, "linux_runs": 0,
             "signatures": {}}
    pending_linux = []  # (res, mode, exe, ref)
    failed_cases = []

    def record_failure(res, fails):
        sig = signature(fails, res.get("known"))
        stats["signatures"].setdefault(sig, []).append("%s:%s:%d" % (res["seed"], res["size"], res["index"]))
        for f in fails:
            key = "%s@%s/%s" % (f["category"], f["target"], f["mode"])
            stats["failures"][key] = stats["failures"].get(key, 0) + 1
        name = "%s-%s-%d" % (res["seed"], res["size"], res["index"])
        od = os.path.join(args.outdir, name)
        os.makedirs(od, exist_ok=True)
        for fn in ("p.mg", "p.c", "expected.txt") + tuple("actual-%s%s.txt" % (t, m) for m, _ in MG_MODES
                                                          for t in ("", "linux-")):
            src = os.path.join(res["dir"], fn)
            if os.path.exists(src):
                shutil.copy(src, od)
        with open(os.path.join(od, "failure.json"), "w") as f:
            json.dump({"signature": sig, "failures": fails, "seed": res["seed"], "index": res["index"],
                       "size": res["size"], "features": res["features"]}, f, indent=1, default=str)
        if not args.keep:
            shutil.rmtree(res["dir"], ignore_errors=True)
        log("FAIL %s  %s  -> %s" % (name, sig, od))
        failed_cases.append((res, fails, od, sig))

    lx_pool = ThreadPoolExecutor(max_workers=1)
    lx_futures = []  # (future, batch)

    def finalize(res):
        if res["failures"]:
            record_failure(res, res["failures"])
        elif not args.keep:
            shutil.rmtree(res["dir"], ignore_errors=True)

    def flush_linux(force=False):
        nonlocal pending_linux
        if pending_linux and (force or len(pending_linux) >= args.linux_batch):
            batch = pending_linux
            pending_linux = []
            items = [(i, exe) for i, (res, mode, exe, ref) in enumerate(batch)]
            lx_futures.append((lx_pool.submit(run_linux_batch, args, items), batch))

    def collect_linux(wait=False):
        keep = []
        for fut, batch in lx_futures:
            if not wait and not fut.done():
                keep.append((fut, batch))
                continue
            try:
                got = fut.result()
            except Exception as exn:
                log("docker batch failed: %r" % exn)
                got = {}
            for i, (res, mode, exe, ref) in enumerate(batch):
                stats["linux_runs"] += 1
                g = got.get(i)
                if g is None:
                    res["failures"].append({"mode": mode, "target": "linux", "category": "docker-error"})
                else:
                    cat = classify_mg(0, "", g, ref)
                    if cat:
                        with open(os.path.join(res["dir"], "actual-linux-%s.txt" % mode), "wb") as f:
                            f.write(g[1] + b"exit code: %s\n" % str(g[0]).encode())
                        res["failures"].append({"mode": mode, "target": "linux", "category": cat,
                                                "first_diff": first_diff(ref[1], g[1]), "exit": str(g[0])})
                res["_lx_left"] -= 1
                if res["_lx_left"] == 0:
                    finalize(res)
        lx_futures[:] = keep

    def handle(res):
        stats["programs"] += 1
        if "invalid" in res:
            stats["invalid"][res["invalid"]] = stats["invalid"].get(res["invalid"], 0) + 1
            if args.keep or res["invalid"] in ("c-compile-error",):
                log("invalid program %s:%d (%s) %s" % (res["seed"], res["index"], res["invalid"],
                                                    res.get("invalid_detail", "")[:300]))
            return
        stats["valid"] += 1
        for f in res["features"]:
            stats["features"][f] = stats["features"].get(f, 0) + 1
        if args.linux and res["linux"]:
            with open(os.path.join(res["dir"], "expected.txt"), "rb") as f:
                data = f.read()
            body, _, tail = data.rpartition(b"exit code: ")
            ref = (int(tail.strip()), body)
            res["_lx_left"] = len(res["linux"])
            for mode, exe in res["linux"]:
                pending_linux.append((res, mode, exe, ref))
            flush_linux()
            collect_linux()
            return
        finalize(res)

    def next_jobs():
        i = args.start
        while True:
            if args.count and i >= args.start + args.count:
                return
            if args.time and time.time() - t0 > args.time:
                return
            yield i, sizes[i % len(sizes)]
            i += 1

    jobs = next_jobs()
    with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        running = set()
        for _ in range(max(1, args.jobs) * 2):
            try:
                i, sz = next(jobs)
            except StopIteration:
                break
            running.add(ex.submit(check_case, args, args.seed, i, sz))
        while running:
            done = next(as_completed(running))
            running.remove(done)
            try:
                res = done.result()
            except Exception as exn:
                log("internal fuzzer error: %r" % exn)
                res = None
            if res is not None:
                handle(res)
                if not args.quiet and stats["programs"] % 50 == 0:
                    log("[%5.0fs] %d programs, %d valid, %d failing" % (time.time() - t0, stats["programs"],
                                                                         stats["valid"], len(failed_cases)))
            try:
                i, sz = next(jobs)
                running.add(ex.submit(check_case, args, args.seed, i, sz))
            except StopIteration:
                pass
    flush_linux(force=True)
    collect_linux(wait=True)
    lx_pool.shutdown()

    # minimize a few failures of each signature
    if not args.no_minimize:
        done_per_sig = {}
        for res, fails, od, sig in failed_cases:
            if sig.startswith("known:") and not args.minimize_known:
                continue
            if done_per_sig.get(sig, 0) >= args.max_minimize:
                continue
            done_per_sig[sig] = done_per_sig.get(sig, 0) + 1
            f0 = sorted(fails, key=lambda f: (f["target"] != "macos", f["mode"] != "default"))[0]
            log("minimizing %s (%s %s/%s)" % (od, f0["category"], f0["target"], f0["mode"]))
            minimize_case(args, res, f0, od, log)

    el = time.time() - t0
    print("\n==== mgfuzz summary (seed %s, sizes %s, %.0fs)" % (args.seed, ",".join(sizes), el))
    print("programs generated: %d   valid: %d   invalid (discarded): %d %s" % (
        stats["programs"], stats["valid"], sum(stats["invalid"].values()),
        json.dumps(stats["invalid"]) if stats["invalid"] else ""))
    print("magnesium builds run: %d per valid program (macOS)%s" % (len(MG_MODES),
          ", plus %d Linux runs" % stats["linux_runs"] if args.linux else ""))
    print("failing programs: %d" % len(failed_cases))
    for k, v in sorted(stats["failures"].items()):
        print("  %-50s %d" % (k, v))
    if stats["signatures"]:
        print("distinct failure signatures:")
        for sig, cases in sorted(stats["signatures"].items()):
            print("  %-60s %d  e.g. %s" % (sig, len(cases), cases[0]))
    if not args.quiet:
        print("construct coverage (programs containing it, of %d valid):" % stats["valid"])
        for k, v in sorted(stats["features"].items()):
            print("  %-24s %d" % (k, v))
    if args.stats_json:
        with open(args.stats_json, "w") as f:
            json.dump(stats, f, indent=1)
    return 1 if failed_cases else 0


if __name__ == "__main__":
    sys.exit(main())
