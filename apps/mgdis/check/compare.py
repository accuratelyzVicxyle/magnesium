#!/usr/bin/env python3
"""Check mgdis output against ground truth. Used by tests/check_mgdis.sh.

  compare.py listing STRICT.asm PLAIN.asm MGDIS.txt TEXT.bin macos|linux
      The compiler's own listing (`magnesium asm --strict-asm`, plus the
      non-strict listing of the same program for symbol names) against the
      mgdis disassembly of the executable built from the same source.
      Every instruction must match. Prints "OK <instructions>" or a report.

  compare.py objdump OBJDUMP.txt MGDIS.txt [--lenient]
      llvm-objdump (-d -M intel) against mgdis: instruction boundaries,
      bytes, mnemonics and operands. Prints "OK <instructions>"; with
      --lenient prints agreement counts instead of failing (used for
      binaries not produced by the Magnesium compiler).

  compare.py lines OBJDUMP-L.txt MGDIS-L.txt
      Source line annotations of `objdump -dl` against `mgdis -l`: the same
      file:line must be in force at every instruction. Prints "OK <n>".

  compare.py damaged MGDIS WORKDIR FILE...
      Runs mgdis on truncated and corrupted copies of the files; it must
      never crash. compare.py resync MGDIS FILE... patches invalid bytes
      into a function and checks that decoding restarts at the next symbol.

Normalization (the two sides print the same instruction differently; this is
everything that is ignored, and nothing else is):

  * Listing labels are turned into addresses. A label's address is the
    address of the instruction that follows it, taken from mgdis's own
    address column (which is separately required to be contiguous, to start
    at the listing's `org`, and to carry exactly the bytes of the code the
    compiler emitted). `F_name`, `.Ln` and `D_n` operands thus become
    absolute addresses and are compared with the branch targets and
    RIP-relative addresses mgdis computed from the instruction bytes.
  * Number formatting: the listing prints decimal, mgdis hexadecimal, and
    either may print a negative number or its two's complement. Immediates
    are compared modulo 2^(operand size); displacements as signed integers.
  * Memory operand sizes: NASM syntax leaves out the size where a register
    operand implies it (`mov rdi, [rsp]`); mgdis always prints it (`qword
    ptr [rsp]`). The size is inferred for the listing side from the
    mnemonic or the register operand, by rules written down here
    independently of mgdis, and then compared.
  * `short`/`near` on jumps is not printed by mgdis; instead the length of
    the instruction mgdis decoded must be 2 bytes for short jumps and 5 or 6
    for near ones.
  * Symbol names: on macOS the symbol table adds a leading underscore, and
    the entry stub is `start` rather than `_start`.
  * Alignment padding: the listing writes the multi-byte NOPs in a NASM
    spelling that pins their encoding (`nop dword [byte rax+0]`, `o16 nop`).
    mgdis prints them as `nop dword ptr [rax]` / `nop`; the checker requires
    that text and the exact bytes of that NOP (table NOPS below).
  * `xchg` exchanges its operands, so their order does not matter: NASM puts
    the first operand in ModRM.reg (inline assembly writes `xchg rsi, rdi` as
    the programmer did), mgdis prints the r/m operand first. `xchg ax, ax` and
    `xchg rax, rax` (66 90, 48 90) are the one-byte nop with a prefix, and
    mgdis calls them `nop`.
  * objdump only: `movabs` is `mov`; `rep` before `scas`/`cmps` is `repe`; implicit operands of string
    instructions and the implicit count of shift-by-one are dropped/added;
    `8*rcx` is `rcx*8`; llvm's explanatory comments are ignored.
"""
import re
import sys

REG64 = "rax rcx rdx rbx rsp rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15".split()
REG32 = "eax ecx edx ebx esp ebp esi edi r8d r9d r10d r11d r12d r13d r14d r15d".split()
REG16 = "ax cx dx bx sp bp si di r8w r9w r10w r11w r12w r13w r14w r15w".split()
REG8 = "al cl dl bl spl bpl sil dil r8b r9b r10b r11b r12b r13b r14b r15b ah ch dh bh".split()
REGSIZE = {}
for names, size in ((REG64, 8), (REG32, 4), (REG16, 2), (REG8, 1)):
    for n in names:
        REGSIZE[n] = size
SIZEWORDS = {"byte": 1, "word": 2, "dword": 4, "qword": 8, "xmmword": 16, "tbyte": 10}
SIZENAME = {1: "byte", 2: "word", 4: "dword", 8: "qword", 16: "xmmword", 10: "tbyte", 0: ""}

# Size of an unsized memory operand in the listing, by mnemonic. Anything not
# listed takes the size of the instruction's general-purpose register operand.
MEMSIZE_BY_MNEMONIC = {
    "lea": 0,
    "movss": 4, "addss": 4, "subss": 4, "mulss": 4, "divss": 4, "sqrtss": 4, "ucomiss": 4,
    "cvtss2sd": 4, "cvttss2si": 4,
    "movsd": 8, "addsd": 8, "subsd": 8, "mulsd": 8, "divsd": 8, "sqrtsd": 8, "ucomisd": 8,
    "cvtsd2ss": 8, "cvttsd2si": 8,
    "movups": 16, "movaps": 16, "xorps": 16,
}
# packed SSE2 instructions of the vectorizer (a spilled vector is read from its 16-byte slot)
for _m in ("paddb paddw paddd paddq psubb psubw psubd psubq pmullw pmuludq pand pandn por pxor "
           "pminub pmaxub pminsw pmaxsw pcmpgtb pcmpgtw pcmpgtd pshufd punpckldq punpcklqdq punpcklbw "
           "addps addpd subps subpd mulps mulpd divps divpd sqrtps sqrtpd").split():
    MEMSIZE_BY_MNEMONIC[_m] = 16
# what inline assembly may use besides
for _m in ("movdqa movdqu movapd movupd xorpd andps andpd andnps orps orpd pcmpeqb pcmpeqw pcmpeqd "
           "cmpxchg16b").split():
    MEMSIZE_BY_MNEMONIC[_m] = 16
MEMSIZE_BY_MNEMONIC.update({"cmpxchg8b": 8, "minss": 4, "maxss": 4, "comiss": 4, "cvtss2si": 4,
                            "minsd": 8, "maxsd": 8, "comisd": 8, "cvtsd2si": 8, "movq": 8, "movd": 4})


# The alignment padding the compiler emits, as its listing spells it (NASM's
# `byte`/`dword` inside the brackets force the width of a zero displacement,
# `o16` is the operand-size prefix), with the text mgdis should print and the
# exact bytes it should have decoded. These are the standard multi-byte NOPs.
NOPS = {
    "nop word [dword rax+rax+0]": ("nop word[rax+rax]", "660f1f840000000000"),
    "nop dword [dword rax+rax+0]": ("nop dword[rax+rax]", "0f1f840000000000"),
    "nop dword [dword rax+0]": ("nop dword[rax]", "0f1f8000000000"),
    "nop word [byte rax+rax+0]": ("nop word[rax+rax]", "660f1f440000"),
    "nop dword [byte rax+rax+0]": ("nop dword[rax+rax]", "0f1f440000"),
    "nop dword [byte rax+0]": ("nop dword[rax]", "0f1f4000"),
    "nop dword [rax]": ("nop dword[rax]", "0f1f00"),
    "o16 nop": ("nop", "6690"),
    "nop": ("nop", "90"),
}


class Mismatch(Exception):
    pass


def num(s):
    s = s.strip()
    neg = s.startswith("-")
    if neg:
        s = s[1:]
    v = int(s, 16) if s.lower().startswith("0x") else int(s, 10)
    return -v if neg else v


def is_num(s):
    return re.fullmatch(r"-?(0x[0-9a-fA-F]+|\d+)", s.strip()) is not None


def split_operands(s):
    """Split on commas that are not inside brackets."""
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def split_insn(text):
    """'rep movsb' / 'mov rax, rbx' -> (mnemonic, [operands])."""
    text = text.strip()
    parts = text.split(None, 1)
    mnem = parts[0]
    rest = parts[1] if len(parts) > 1 else ""
    if mnem in ("rep", "repe", "repne", "lock") and rest:
        p2 = rest.split(None, 1)
        mnem = mnem + " " + p2[0]
        rest = p2[1] if len(p2) > 1 else ""
    return mnem, split_operands(rest)


def parse_mem_inner(inner):
    """'rdi+rsi*8-0x10' -> (base, index, scale, disp). Registers as written."""
    inner = inner.replace(" ", "")
    terms = re.findall(r"[+-]?[^+-]+", inner)
    base = index = None
    scale = 1
    disp = 0
    for t in terms:
        sign = -1 if t.startswith("-") else 1
        t = t.lstrip("+-")
        if "*" in t:
            a, b = t.split("*")
            if is_num(a):
                a, b = b, a
            index, scale = a, num(b)
        elif is_num(t):
            disp += sign * num(t)
        elif base is None:
            base = t
        else:
            index = t
    return base, index, scale, disp


def canon_mem(size, base, index, scale, disp):
    s = SIZENAME[size] + "["
    parts = []
    if base:
        parts.append(base)
    if index:
        parts.append(index + ("*%d" % scale if scale != 1 else ""))
    s += "+".join(parts)
    if disp or not parts:
        s += "%+d" % disp
    return s + "]"


def mask_imm(v, size):
    bits = 8 * (size if size in (1, 2, 4, 8) else 8)
    return v & ((1 << bits) - 1)


def operand_size(ops_raw):
    """Operand size of an instruction from its first register or sized memory operand."""
    for o in ops_raw:
        if o in REGSIZE:
            return REGSIZE[o]
        m = re.match(r"(byte|word|dword|qword|xmmword|tbyte)\b", o)
        if m:
            return SIZEWORDS[m.group(1)]
    return 8


# ---------------------------------------------------------------- mgdis output

LINE_RE = re.compile(r"^\s*([0-9a-f]+):\s+((?:[0-9a-f]{2} )+)\s+(.*)$")
LABEL_RE = re.compile(r"^([0-9a-f]{16}) <(.*)>:$")


class Insn:
    __slots__ = ("addr", "raw", "text", "comment", "labels")

    def __init__(self, addr, raw, text, comment):
        self.addr, self.raw, self.text, self.comment = addr, raw, text, comment
        self.labels = []


def parse_mgdis(path):
    insns, pending = [], []
    with open(path, errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            m = LABEL_RE.match(line)
            if m:
                pending.append(m.group(2))
                continue
            m = LINE_RE.match(line)
            if not m:
                continue
            text, comment = m.group(3), ""
            if "#" in text:
                text, comment = text.split("#", 1)
            ins = Insn(int(m.group(1), 16), bytes.fromhex(m.group(2).replace(" ", "")), text.strip(), comment.strip())
            ins.labels = pending
            pending = []
            insns.append(ins)
    return insns


def canon_dis_operand(o, ins, opsize, notes):
    """One operand of mgdis (or pre-cleaned objdump) syntax -> canonical string."""
    m = re.match(r"(?:(byte|word|dword|qword|xmmword|tbyte) ptr )?((?:[a-z]s):)?\[(.*)\]$", o)
    if m:
        size = SIZEWORDS[m.group(1)] if m.group(1) else 0
        seg = m.group(2) or ""
        base, index, scale, disp = parse_mem_inner(m.group(3))
        if base == "rip":
            target = (ins.addr + len(ins.raw) + disp) & 0xFFFFFFFFFFFFFFFF
            notes["rip"] = target
            return "%s%s[@%#x]" % (seg, SIZENAME[size], target)
        return seg + canon_mem(size, base, index, scale, disp)
    m = re.match(r"(0x[0-9a-f]+)(?: <(.*)>)?$", o)
    if m and ins.text.split()[0] in BRANCHES:
        notes["target"] = int(m.group(1), 16)
        notes["target_sym"] = m.group(2)
        return "@%#x" % notes["target"]
    if is_num(o):
        return "#%d" % mask_imm(num(o), opsize)
    return o


BRANCHES = set(["jmp", "call", "loop", "loope", "loopne", "jrcxz", "jecxz"] +
               ["j" + c for c in "o no b ae e ne be a s ns p np l ge le g".split()])


def canon_dis(ins):
    """mgdis instruction -> (canonical text, notes)."""
    mnem, ops = split_insn(ins.text)
    opsize = operand_size(ops)
    notes = {}
    cops = [canon_dis_operand(o, ins, opsize, notes) for o in ops]
    return (mnem + " " + ", ".join(cops)).strip(), notes


def check_layout(insns, start, text_bytes):
    """Addresses must be contiguous from `start` and the bytes must be the code."""
    at = start
    blob = bytearray()
    for ins in insns:
        if ins.addr != at:
            raise Mismatch("address gap: expected %#x, mgdis printed %#x" % (at, ins.addr))
        at += len(ins.raw)
        blob += ins.raw
    if text_bytes is not None and bytes(blob) != text_bytes:
        raise Mismatch("bytes printed by mgdis (%d) are not the code the compiler emitted (%d bytes)"
                       % (len(blob), len(text_bytes)))


# ---------------------------------------------------------------- compiler listing

def parse_listing(path):
    """-> (org, [(labels_before, text)], labels_at_end, {D_n: address})"""
    org = None
    items, pending, data = [], [], {}
    in_syms = False
    at = 0
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            s = line.strip()
            if not s or s.startswith(";"):
                continue
            if s.startswith("org "):
                org = num(s.split()[1])
                continue
            if s in ("bits 64", "default rel", "section .text"):
                continue
            if s.startswith("section .syms"):
                in_syms = True
                at = num(s.split("vstart=")[1])
                continue
            if in_syms:
                if s.startswith("resb"):
                    at += num(s.split()[1])
                elif s.endswith(":"):
                    data[s[:-1]] = at
                continue
            if not line.startswith(" ") and s.endswith(":"):
                pending.append(s[:-1])
                continue
            items.append((pending, s))
            pending = []
    return org, items, pending, data


def sym_name(listing_name, macos):
    """Symbol-table name for a listing label / plain-listing name. Generic instances and local
    symbols are labelled `<name with other characters as _>.<number>` (src/code.c, asm_label):
    for those this gives the label without the number, which canon_sym() matches."""
    if listing_name == "_start":
        return "start" if macos else "_start"
    if listing_name.startswith("F_"):
        listing_name = listing_name[2:]
    listing_name = re.sub(r"\.\d+$", "", listing_name)
    return ("_" + listing_name) if macos else listing_name


def canon_sym(name):
    """A symbol reference `name` or `name+0x10` as the listing labels the name (without the
    number; see sym_name)."""
    if name is None:
        return None
    m = re.match(r"(.*?)(\+0x[0-9a-f]+)?$", name)
    return re.sub(r"[^A-Za-z0-9_.]", "_", m.group(1)) + (m.group(2) or "")


def cmd_listing(strict_path, plain_path, mgdis_path, text_path, target):
    macos = target == "macos"
    org, items, tail_labels, data = parse_listing(strict_path)
    _, plain_items, _, _ = parse_listing(plain_path)
    insns = parse_mgdis(mgdis_path)
    with open(text_path, "rb") as f:
        text_bytes = f.read()
    if len(items) != len(insns):
        raise Mismatch("the listing has %d instructions, mgdis printed %d" % (len(items), len(insns)))
    if len(plain_items) != len(items):
        raise Mismatch("strict and plain listings differ in length")
    check_layout(insns, org, text_bytes)
    end = org + len(text_bytes)

    # label addresses: function labels are global, .L labels belong to the function before them
    funcs = []       # (address, listing label), in order
    local = {}       # (function label, .Ln) -> address
    cur = None
    owner = []       # function label of each instruction
    for k, (labels, _) in enumerate(items):
        for lab in labels:
            if lab.startswith(".L"):
                local[(cur, lab)] = insns[k].addr
            else:
                cur = lab
                funcs.append((insns[k].addr, lab))
        owner.append(cur)
    for lab in tail_labels:
        if lab.startswith(".L"):
            local[(cur, lab)] = end
    func_addr = {lab: a for a, lab in funcs}

    def containing(addr):
        best = None
        for a, lab in funcs:
            if a <= addr:
                best = (a, lab)
        return best

    def expect_symref(addr):
        a, lab = containing(addr)
        name = sym_name(lab, macos)
        return name if a == addr else "%s+%#x" % (name, addr - a)

    # mgdis must label exactly the function starts, with the symbol-table names
    for k, (labels, _) in enumerate(items):
        want = [sym_name(l, macos) for l in labels if not l.startswith(".L")]
        if [canon_sym(l) for l in insns[k].labels] != want:
            raise Mismatch("at %#x: mgdis labels %r, listing has %r" % (insns[k].addr, insns[k].labels, want))

    for k, (labels, text) in enumerate(items):
        ins = insns[k]
        got, notes = canon_dis(ins)
        if text in NOPS:
            want, raw = NOPS[text]
            if got != want or ins.raw.hex() != raw:
                raise Mismatch("at %#x: padding `%s` (%s) decoded by mgdis as `%s` (%s)"
                               % (ins.addr, text, raw, ins.text, ins.raw.hex()))
            continue
        mnem, ops = split_insn(text)
        _, plain_ops = split_insn(plain_items[k][1])
        opsize = operand_size(ops)
        cops = []
        want_len = None
        for oi, o in enumerate(ops):
            m = re.match(r"(?:(short|near) )?((?:\.L\d+)|(?:F_\S+)|_start)$", o)
            if m and mnem in BRANCHES:
                lab = m.group(2)
                target = local[(owner[k], lab)] if lab.startswith(".L") else func_addr[lab]
                cops.append("@%#x" % target)
                if m.group(1) == "short":
                    want_len = 2
                elif m.group(1) == "near":
                    want_len = 5 if mnem == "jmp" else 6
                if canon_sym(notes.get("target_sym")) != expect_symref(target):
                    raise Mismatch("at %#x: branch target %#x shown as <%s>, expected <%s>"
                                   % (ins.addr, target, notes.get("target_sym"), expect_symref(target)))
                continue
            m = re.match(r"(?:(byte|word|dword|qword) )?\[(.*)\]$", o)
            if m:
                if m.group(1):
                    size = SIZEWORDS[m.group(1)]
                elif mnem.split()[-1] in MEMSIZE_BY_MNEMONIC: # (`lock cmpxchg8b`: by the instruction, not the prefix)
                    size = MEMSIZE_BY_MNEMONIC[mnem.split()[-1]]
                else:
                    regs = [REGSIZE[x] for x in ops if x in REGSIZE]
                    if not regs:
                        raise Mismatch("at %#x: cannot tell the operand size of `%s`" % (ins.addr, text))
                    size = regs[0]
                inner = m.group(2)
                if inner.startswith("rel "):
                    mm = re.match(r"rel (\S+?)([+-]\d+)?$", inner)
                    lab, off = mm.group(1), int(mm.group(2) or 0)
                    if lab.startswith("D_"):
                        base_addr = data[lab]
                    else:
                        base_addr = func_addr[lab]
                    target = base_addr + off
                    cops.append("%s[@%#x]" % (SIZENAME[size], target))
                    # the comment: "0x403000 <out_len+0x10>", or a quoted string / nothing for unnamed data
                    cm = re.match(r"(0x[0-9a-f]+)(?: <(.*)>)?", ins.comment)
                    if not cm or int(cm.group(1), 16) != target:
                        raise Mismatch("at %#x: RIP-relative operand should resolve to %#x, mgdis says `%s`"
                                       % (ins.addr, target, ins.comment))
                    pm = re.match(r".*\[rel (\S+?)([+-]\d+)?\]$", plain_ops[oi])
                    pname, poff = pm.group(1), int(pm.group(2) or 0)
                    if lab.startswith("D_") and pname.startswith("L_data"):
                        want_sym = None  # a literal: no symbol
                    else:
                        want_sym = sym_name(pname, macos) + ("+%#x" % poff if poff else "")
                    if canon_sym(cm.group(2)) != want_sym:
                        # An address outside its own symbol (one past the end, say) may
                        # legitimately be attributed to a neighbour or to nothing.
                        later = [a for a in data.values() if a > base_addr]
                        extent = (min(later) - base_addr) if later else None
                        inside = off >= 0 and (extent is None or off < extent)
                        if inside or want_sym is None:
                            raise Mismatch("at %#x: %#x shown as <%s>, expected <%s>"
                                           % (ins.addr, target, cm.group(2), want_sym))
                    continue
                base, index, scale, disp = parse_mem_inner(inner)
                cops.append(canon_mem(size, base, index, scale, disp))
                continue
            if is_num(o):
                cops.append("#%d" % mask_imm(num(o), opsize))
                continue
            cops.append(o)
        want = (mnem + " " + ", ".join(cops)).strip()
        if mnem == "xchg" and cops in (["ax", "ax"], ["rax", "rax"]) and got == "nop":
            got = want
        if mnem == "xchg" and got.startswith("xchg ") and len(cops) == 2:
            want = "xchg " + ", ".join(sorted(cops))
            got = "xchg " + ", ".join(sorted(split_operands(got[5:])))
        if got != want:
            raise Mismatch("at %#x (instruction %d):\n  listing: %s\n  mgdis:   %s\n  listing normalized: %s\n  mgdis normalized:   %s"
                           % (ins.addr, k, text, ins.text, want, got))
        if want_len is not None and len(ins.raw) != want_len:
            raise Mismatch("at %#x: `%s` should be %d bytes, mgdis decoded %d" % (ins.addr, text, want_len, len(ins.raw)))
    return len(insns)


# ---------------------------------------------------------------- llvm-objdump

OBJ_RE = re.compile(r"^\s*([0-9a-f]+):\s((?:[0-9a-f]{2} ?)+)\s*\t(.*)$")
# llvm spells out the implicit operands of string instructions: movsb byte ptr es:[rdi], byte ptr [rsi]
STRING_OPS = re.compile(r"^((?:rep[a-z]* )?(?:(?:movs|stos|scas|cmps|ins)[bwdq](?= .*es:\[rdi\])|(?:lods|outs)[bwdq]))\b.*$")


def parse_objdump(path):
    insns = []
    with open(path, errors="replace") as f:
        for line in f:
            m = OBJ_RE.match(line.rstrip("\n"))
            if not m:
                continue
            text = m.group(3)
            comment = ""
            if "#" in text:
                text, comment = text.split("#", 1)
            text = " ".join(text.split())
            insns.append(Insn(int(m.group(1), 16), bytes.fromhex(m.group(2).replace(" ", "")), text, comment.strip()))
    # llvm prints some prefixes on a line of their own; join them to the instruction they belong to
    merged = []
    k = 0
    while k < len(insns):
        ins = insns[k]
        while ins.text in ("lock", "data16", "rep", "repne") and k + 1 < len(insns) \
                and insns[k + 1].addr == ins.addr + len(ins.raw):
            nxt = insns[k + 1]
            text = nxt.text if ins.text == "data16" else ins.text + " " + nxt.text
            ins = Insn(ins.addr, ins.raw + nxt.raw, text, nxt.comment)
            k += 1
        merged.append(ins)
        k += 1
    return merged


def clean_objdump(ins):
    """Rewrite llvm's Intel syntax into mgdis's, textually."""
    t = ins.text
    t = re.sub(r"^movabs\b", "mov", t)
    t = re.sub(r"^fucompi\b", "fucomip", t)
    t = re.sub(r"^fcompi\b", "fcomip", t)
    t = re.sub(r"^wait$", "fwait", t)
    m = STRING_OPS.match(t)
    if m:
        t = m.group(1)
    t = re.sub(r"^rep (scas|cmps)", r"repe \1", t)  # (F3 before scas/cmps is repe)
    # [rax + 8*rcx - 16] -> [rax+rcx*8-16]
    def fix_mem(mm):
        inner = mm.group(1).replace(" ", "")
        inner = re.sub(r"(\d)\*([a-z0-9]+)", r"\2*\1", inner)
        return "[" + inner + "]"
    t = re.sub(r"\[([^\]]*)\]", fix_mem, t)
    mnem = t.split()[0] if t else ""
    if mnem in ("shl", "shr", "sar", "sal", "rol", "ror", "rcl", "rcr") and "," not in t:
        t += ", 1"
    ins.text = t
    return ins


def cmd_objdump(obj_path, mgdis_path, lenient):
    obj = [clean_objdump(i) for i in parse_objdump(obj_path)]
    dis = parse_mgdis(mgdis_path)
    if not lenient:
        if len(obj) != len(dis):
            raise Mismatch("objdump printed %d instructions, mgdis %d" % (len(obj), len(dis)))
        for a, b in zip(obj, dis):
            if a.addr != b.addr or a.raw != b.raw:
                raise Mismatch("instruction boundaries differ at %#x: objdump %s, mgdis %#x %s"
                               % (a.addr, a.raw.hex(), b.addr, b.raw.hex()))
            ca, na = canon_dis(a)
            cb, nb = canon_dis(b)
            if ca != cb:
                raise Mismatch("at %#x:\n  objdump: %s\n  mgdis:   %s\n  objdump normalized: %s\n  mgdis normalized:   %s"
                               % (a.addr, a.text, b.text, ca, cb))
            if na.get("target_sym") != nb.get("target_sym"):
                raise Mismatch("at %#x: branch target symbol differs: objdump <%s>, mgdis <%s>"
                               % (a.addr, na.get("target_sym"), nb.get("target_sym")))
        return len(dis)
    # lenient: align by address and count agreement
    by_addr = {i.addr: i for i in dis}
    total = same_len = same_text = 0
    shown = 0
    # bytes mgdis knows to be data (Mach-O data-in-code) are not instructions: leave them out
    data = set()
    for i in dis:
        if i.text.startswith("."):
            data.update(range(i.addr, i.addr + len(i.raw)))
    skipped = 0
    for a in obj:
        if a.addr in data:
            skipped += 1
            continue
        total += 1
        b = by_addr.get(a.addr)
        if b is None or b.raw != a.raw:
            if shown < 12:
                print("  boundary: %#x objdump `%s` (%s), mgdis `%s`" %
                      (a.addr, a.text, a.raw.hex(), b.text if b else "(not an instruction start)"))
                shown += 1
            continue
        same_len += 1
        try:
            ca, _ = canon_dis(a)
            cb, _ = canon_dis(b)
        except Exception:
            ca, cb = a.text, b.text
        if ca == cb:
            same_text += 1
        elif shown < 40:
            print("  text: %#x %s\n      objdump: %s\n      mgdis:   %s" % (a.addr, a.raw.hex(), a.text, b.text))
            shown += 1
    print("LENIENT %d instructions, %d same boundaries (%.2f%%), %d same text (%.2f%%); %d objdump lines inside data-in-code skipped"
          % (total, same_len, 100.0 * same_len / max(total, 1), same_text, 100.0 * same_text / max(total, 1), skipped))
    return total


def line_map(path, addr_re):
    """address -> 'file.mg:line' in force at that instruction, from `; file:line` comment lines."""
    cur, out = None, {}
    with open(path, errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            m = re.match(r"^; (.*):(\d+)$", line)
            if m:
                cur = "%s:%s" % (m.group(1).rsplit("/", 1)[-1], m.group(2))
                continue
            if re.match(r"^[0-9a-f]{16} <", line):
                continue
            m = addr_re.match(line)
            if m:
                out[int(m.group(1), 16)] = cur
    return out


def cmd_lines(obj_path, mgdis_path):
    """Source lines: `objdump -dl` against `mgdis -l`, instruction by instruction."""
    a = line_map(obj_path, OBJ_RE)
    b = line_map(mgdis_path, LINE_RE)
    if set(a) != set(b):
        raise Mismatch("objdump and mgdis list different instruction addresses")
    with_line = 0
    for addr in sorted(a):
        if a[addr] != b[addr]:
            raise Mismatch("at %#x: objdump says %s, mgdis says %s" % (addr, a[addr], b[addr]))
        if a[addr]:
            with_line += 1
    if with_line == 0:
        raise Mismatch("no source lines found at all")
    return with_line


# ---------------------------------------------------------------- damaged input

def run_mgdis(mgdis, args):
    import subprocess
    return subprocess.run([mgdis] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)


def cmd_damaged(mgdis, workdir, files):
    """Truncated and corrupted copies of `files`: mgdis must exit 0 or 1 (with a message), never crash."""
    import os
    import random
    random.seed(12345)
    crashes = runs = errors = 0
    path = os.path.join(workdir, "fz-case")
    for name in files:
        with open(name, "rb") as f:
            data = f.read()
        cases = []
        # truncations: every length through the headers, then a spread over the rest
        for n in list(range(0, 400)) + [random.randrange(len(data)) for _ in range(100)]:
            cases.append(data[:n])
        # corruptions: a few random bytes replaced, weighted towards the headers and the tables at the end
        for k in range(500):
            b = bytearray(data)
            for _ in range(random.choice((1, 1, 2, 4, 16))):
                region = random.choice((600, len(b), len(b)))
                pos = random.randrange(region) if k % 3 else len(b) - 1 - random.randrange(min(2000, len(b)))
                b[pos] = random.choice((0, 0xFF, 0x7F, 0x80, random.randrange(256)))
            cases.append(bytes(b))
        for i, c in enumerate(cases):
            with open(path, "wb") as f:
                f.write(c)
            for args in (["-a", "-x", "-l"], ["-f", "main"]):
                p = run_mgdis(mgdis, args + [path])
                runs += 1
                if p.returncode not in (0, 1):
                    crashes += 1
                    if crashes <= 5:
                        keep = os.path.join(workdir, "crash-%s-%d" % (os.path.basename(name), i))
                        with open(keep, "wb") as f:
                            f.write(c)
                        print("FAIL damaged %s case %d: mgdis %s exited with status %d (kept as %s)"
                              % (os.path.basename(name), i, " ".join(args), p.returncode, keep))
                elif p.returncode == 1:
                    errors += 1
                    if not p.stderr.startswith(b"mgdis: "):
                        crashes += 1
                        print("FAIL damaged %s case %d: exit status 1 without an error message"
                              % (os.path.basename(name), i))
    if crashes:
        raise Mismatch("%d of %d runs on damaged files went wrong" % (crashes, runs))
    print("ok   damaged files: %d runs on truncated and corrupted ELF and Mach-O files, "
          "%d rejected with a message, no crash" % (runs, errors))
    return runs


def parse_listing_items(text):
    """mgdis disassembly text -> list of ('label', name, line) and ('insn', addr, bytes, line)."""
    items = []
    for line in text.split("\n"):
        m = LABEL_RE.match(line)
        if m:
            items.append(("label", m.group(2), line))
            continue
        m = LINE_RE.match(line)
        if m:
            items.append(("insn", int(m.group(1), 16), bytes.fromhex(m.group(2).replace(" ", "")), line))
    return items


def cmd_resync(mgdis, files):
    """Undecodable bytes must print as (bad), and decoding must pick up again at the next symbol.

    In a function from the middle of each file, the first byte is replaced by 06
    (`push es`, not an instruction in 64-bit mode) and the last instruction by
    nops ending in E8 (a call cut short by the next function). Expected: `(bad)`
    for the 06 and for the E8, and the listing from the next function on
    unchanged, byte for byte.
    """
    for path in files:
        header = run_mgdis(mgdis, ["-h", path]).stdout.decode()
        sect = re.search(r"^\s*\d+ (?:\.text|__text)\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)", header, re.M)
        if not sect:
            raise Mismatch("resynchronization: no .text/__text section in `mgdis -h %s`" % path)
        text_addr, text_off = int(sect.group(1), 16), int(sect.group(3), 16)
        before_text = run_mgdis(mgdis, [path]).stdout.decode()
        items = parse_listing_items(before_text)
        labels = [i for i, it in enumerate(items) if it[0] == "label"]
        # a function with at least three instructions and another function after it, from the middle
        victim = None
        order = sorted(range(1, len(labels) - 1), key=lambda k: abs(k - len(labels) // 2))
        for k in order:
            body = items[labels[k] + 1:labels[k + 1]]
            if len(body) >= 3 and all(it[0] == "insn" for it in body):
                victim = k
                break
        if victim is None:
            raise Mismatch("resynchronization: %s has no function suitable for the test" % path)
        body = items[labels[victim] + 1:labels[victim + 1]]
        name, next_name = items[labels[victim]][1], items[labels[victim + 1]][1]
        first, last = body[0], body[-1]
        with open(path, "rb") as f:
            data = bytearray(f.read())
        data[text_off + first[1] - text_addr] = 0x06
        at = text_off + last[1] - text_addr
        data[at:at + len(last[2])] = b"\x90" * (len(last[2]) - 1) + b"\xe8"
        patched = path + "-patched"
        with open(patched, "wb") as f:
            f.write(data)
        after_text = run_mgdis(mgdis, [patched]).stdout.decode()
        after = parse_listing_items(after_text)

        def from_label(its, label):
            for i, it in enumerate(its):
                if it[0] == "label" and it[1] == label:
                    return i
            raise Mismatch("resynchronization: label <%s> missing from the listing of %s" % (label, path))

        a0 = from_label(after, name)
        a1 = from_label(after, next_name)
        b1 = from_label(items, next_name)
        problems = []
        head = after[a0 + 1]
        if not (head[0] == "insn" and head[2] == b"\x06" and "(bad)" in head[3]):
            problems.append("the 06 byte at the start of <%s> is not shown as (bad): %s" % (name, head[-1].strip()))
        tail = after[a1 - 1]
        if not (tail[0] == "insn" and tail[2] == b"\xe8" and "(bad)" in tail[3]
                and tail[1] == last[1] + len(last[2]) - 1):
            problems.append("the call cut short before <%s> is not one (bad) byte: %s" % (next_name, tail[-1].strip()))
        if [it[-1] for it in after[a1:]] != [it[-1] for it in items[b1:]]:
            problems.append("the listing from <%s> on changed" % next_name)
        if problems:
            raise Mismatch("resynchronization (%s): %s" % (path, "; ".join(problems)))
        print("ok   resynchronization (%s, in <%s>): bad bytes print as (bad), decoding restarts at the next symbol"
              % (path.rsplit("/", 1)[-1], name))
    return len(files)


def main():
    try:
        if len(sys.argv) >= 7 and sys.argv[1] == "listing":
            n = cmd_listing(*sys.argv[2:7])
        elif len(sys.argv) == 4 and sys.argv[1] == "lines":
            n = cmd_lines(sys.argv[2], sys.argv[3])
        elif len(sys.argv) >= 4 and sys.argv[1] == "objdump":
            n = cmd_objdump(sys.argv[2], sys.argv[3], "--lenient" in sys.argv[4:])
        elif len(sys.argv) >= 5 and sys.argv[1] == "damaged":
            cmd_damaged(sys.argv[2], sys.argv[3], sys.argv[4:])  # prints its own `ok` line
            return 0
        elif len(sys.argv) >= 4 and sys.argv[1] == "resync":
            cmd_resync(sys.argv[2], sys.argv[3:])
            return 0
        else:
            sys.stderr.write(__doc__)
            return 2
    except Mismatch as e:
        print("MISMATCH " + str(e))
        return 1
    except Exception as e:  # a construct the checker does not understand: say where, do not dump a traceback
        import traceback
        frame = traceback.extract_tb(e.__traceback__)[-1]
        print("MISMATCH the checker itself failed (%s: %s) at %s line %d: `%s`. "
              "This usually means the compiler's listing or mgdis's output contains something compare.py does not know."
              % (type(e).__name__, e, frame.name, frame.lineno, frame.line))
        return 1
    print("OK %d" % n)
    return 0


if __name__ == "__main__":
    sys.exit(main())
