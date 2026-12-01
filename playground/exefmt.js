// Magnesium playground - reads the structure of the ELF and Mach-O files the compiler writes,
// so the hex view can say what every byte is: headers, load commands, sections, symbols.

function cstr(u8, at, max = 1 << 20) {
    let s = "";
    for (let i = at; i < u8.length && i < at + max && u8[i]; i++) s += String.fromCharCode(u8[i]);
    return s;
}

// kind: "header" | "commands" | "code" | "rodata" | "data" | "debug" | "symbols" | "strings" | "table"
function kindOf(name) {
    if (/^(\.text|__text)$/.test(name)) return "code";
    if (/^(\.rodata|__cstring|__const)$/.test(name)) return "rodata";
    if (/^(\.data|__data)$/.test(name)) return "data";
    if (/debug|eh_frame|__debug/.test(name)) return "debug";
    if (/symtab/.test(name)) return "symbols";
    if (/strtab|shstrtab/.test(name)) return "strings";
    return "rodata";
}

// Fill the gaps between regions (sorted, clipped) so the list covers the whole file.
function finish(regions, size) {
    regions = regions.filter((r) => r.end > r.start && r.start < size).sort((a, b) => a.start - b.start || b.end - a.end);
    const out = [];
    let at = 0;
    for (const r of regions) {
        if (r.start < at) continue; // nested or overlapping: keep the first
        if (r.start > at) out.push({ start: at, end: r.start, name: "padding", kind: "padding" });
        out.push({ ...r, end: Math.min(r.end, size) });
        at = Math.min(r.end, size);
    }
    if (at < size) out.push({ start: at, end: size, name: "padding", kind: "padding" });
    return out;
}

function parseElf(u8, dv) {
    const u64 = (o) => Number(dv.getBigUint64(o, true));
    const entry = u64(24), phoff = u64(32), shoff = u64(40);
    const phnum = dv.getUint16(56, true), shnum = dv.getUint16(60, true), shstrndx = dv.getUint16(62, true);
    const regions = [{ start: 0, end: 64, name: "ELF header", kind: "header" }];
    const segments = [];
    if (phnum) regions.push({ start: phoff, end: phoff + 56 * phnum, name: "program headers", kind: "commands" });
    for (let i = 0; i < phnum; i++) {
        const o = phoff + 56 * i;
        if (dv.getUint32(o, true) !== 1) continue; // PT_LOAD
        const flags = dv.getUint32(o + 4, true);
        segments.push({ offset: u64(o + 8), vaddr: u64(o + 16), filesz: u64(o + 32), memsz: u64(o + 40),
            prot: (flags & 4 ? "r" : "-") + (flags & 2 ? "w" : "-") + (flags & 1 ? "x" : "-") });
    }
    const sections = [];
    const symbols = [];
    if (shnum && shoff) {
        regions.push({ start: shoff, end: shoff + 64 * shnum, name: "section headers", kind: "commands" });
        const sh = (i) => shoff + 64 * i;
        const strOff = shstrndx < shnum ? u64(sh(shstrndx) + 24) : 0;
        for (let i = 1; i < shnum; i++) {
            const o = sh(i);
            const name = cstr(u8, strOff + dv.getUint32(o, true));
            const type = dv.getUint32(o + 4, true);
            const s = { name, type, addr: u64(o + 16), offset: u64(o + 24), size: u64(o + 32), link: dv.getUint32(o + 40, true) };
            sections.push(s);
            if (type !== 8 && s.size) regions.push({ start: s.offset, end: s.offset + s.size, name, kind: kindOf(name) });
            if (type === 2) { // SHT_SYMTAB
                const strtab = u64(sh(s.link) + 24);
                for (let k = 1; k < s.size / 24; k++) {
                    const so = s.offset + 24 * k;
                    const info = u8[so + 4];
                    const nm = cstr(u8, strtab + dv.getUint32(so, true));
                    if (nm && (info & 15) <= 2)
                        symbols.push({ name: nm, addr: u64(so + 8), size: u64(so + 16), func: (info & 15) === 2 });
                }
            }
        }
    } else {
        // stripped: only the segments say what is where
        for (const g of segments)
            regions.push({ start: g.offset, end: g.offset + g.filesz, name: `segment ${g.prot}`, kind: g.prot.includes("x") ? "code" : "data" });
    }
    return { format: "ELF", entry, segments, sections, symbols, regions };
}

function parseMachO(u8, dv) {
    const u64 = (o) => Number(dv.getBigUint64(o, true));
    const ncmds = dv.getUint32(16, true), sizeofcmds = dv.getUint32(20, true);
    const regions = [
        { start: 0, end: 32, name: "Mach-O header", kind: "header" },
        { start: 32, end: 32 + sizeofcmds, name: "load commands", kind: "commands" },
    ];
    const segments = [], sections = [], symbols = [];
    let entry = 0, entryOff = -1, symtab = null;
    for (let i = 0, o = 32; i < ncmds; i++) {
        const cmd = dv.getUint32(o, true), size = dv.getUint32(o + 4, true);
        if (cmd === 0x19) { // LC_SEGMENT_64
            const seg = { name: cstr(u8, o + 8, 16), vaddr: u64(o + 24), memsz: u64(o + 32), offset: u64(o + 40), filesz: u64(o + 48) };
            const prot = dv.getUint32(o + 60, true);
            seg.prot = (prot & 1 ? "r" : "-") + (prot & 2 ? "w" : "-") + (prot & 4 ? "x" : "-");
            segments.push(seg);
            const nsects = dv.getUint32(o + 64, true);
            for (let k = 0; k < nsects; k++) {
                const so = o + 72 + 80 * k;
                const s = { name: cstr(u8, so, 16), segment: cstr(u8, so + 16, 16), addr: u64(so + 32), size: u64(so + 40), offset: dv.getUint32(so + 48, true) };
                s.zerofill = (dv.getUint32(so + 64, true) & 0xff) === 1;
                sections.push(s);
                if (!s.zerofill && s.size && s.offset)
                    regions.push({ start: s.offset, end: s.offset + s.size, name: `${s.segment},${s.name}`, kind: kindOf(s.name) });
            }
        } else if (cmd === 0x2) { // LC_SYMTAB
            symtab = { symoff: dv.getUint32(o + 8, true), nsyms: dv.getUint32(o + 12, true), stroff: dv.getUint32(o + 16, true), strsize: dv.getUint32(o + 20, true) };
            regions.push({ start: symtab.symoff, end: symtab.symoff + 16 * symtab.nsyms, name: "symbol table", kind: "symbols" });
            regions.push({ start: symtab.stroff, end: symtab.stroff + symtab.strsize, name: "string table", kind: "strings" });
        } else if (cmd === 0x80000028) { // LC_MAIN
            entryOff = u64(o + 8);
        } else if (cmd === 0x5) { // LC_UNIXTHREAD: x86_THREAD_STATE64, rip is register 16
            entry = u64(o + 16 + 16 * 8);
        }
        o += size;
    }
    if (symtab) {
        for (let k = 0; k < symtab.nsyms; k++) {
            const so = symtab.symoff + 16 * k;
            const type = u8[so + 4], sect = u8[so + 5];
            if (type & 0xe0 || !sect) continue; // debugging entries, undefined
            let nm = cstr(u8, symtab.stroff + dv.getUint32(so, true));
            if (nm.startsWith("_")) nm = nm.slice(1);
            const sec = sections[sect - 1];
            symbols.push({ name: nm, addr: u64(so + 8), size: 0, func: !!sec && sec.name === "__text" });
        }
        // Mach-O symbols have no sizes: each one runs to the next symbol in the same section
        const sorted = symbols.slice().sort((a, b) => a.addr - b.addr);
        for (let i = 0; i < sorted.length; i++) {
            const sec = sections.find((s) => sorted[i].addr >= s.addr && sorted[i].addr < s.addr + s.size);
            const next = i + 1 < sorted.length ? sorted[i + 1].addr : Infinity;
            if (sec) sorted[i].size = Math.min(next, sec.addr + sec.size) - sorted[i].addr;
        }
    }
    if (entryOff >= 0) {
        const text = segments.find((g) => g.offset === 0 && g.filesz);
        if (text) entry = text.vaddr + entryOff;
    }
    if (!sections.length)
        for (const g of segments)
            if (g.filesz) regions.push({ start: g.offset, end: g.offset + g.filesz, name: `segment ${g.name}`, kind: g.prot.includes("x") ? "code" : "data" });
    return { format: "Mach-O", entry, segments, sections, symbols, regions };
}

// Parse an executable: { format, entry, segments, sections, symbols, regions, fileOffset(vaddr) }
export function parseExe(bytes) {
    const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    const dv = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
    let r;
    if (u8.length >= 64 && u8[0] === 0x7f && u8[1] === 0x45 && u8[2] === 0x4c && u8[3] === 0x46) r = parseElf(u8, dv);
    else if (u8.length >= 32 && dv.getUint32(0, true) === 0xfeedfacf) r = parseMachO(u8, dv);
    else return { format: "unknown", entry: 0, segments: [], sections: [], symbols: [], regions: finish([], u8.length), fileOffset: () => -1 };
    r.regions = finish(r.regions, u8.length);
    r.symbols.sort((a, b) => a.addr - b.addr);
    r.fileOffset = (vaddr) => {
        for (const g of r.segments)
            if (vaddr >= g.vaddr && vaddr < g.vaddr + g.filesz) return g.offset + (vaddr - g.vaddr);
        return -1;
    };
    return r;
}
