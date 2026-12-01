// Magnesium playground - the page: editor, live compile, assembly, executable bytes, links.
import { STD_FILES, VERSION } from "./std.js";
import { EXAMPLES } from "./examples.js";
import { highlightMg, highlightAsm, escapeHtml } from "./highlight.js";
import { annotate } from "./listing.js";
import { parseExe } from "./exefmt.js";
import { encodeState, decodeState } from "./share.js";

const $ = (id) => document.getElementById(id);
const els = {
    main: $("main"), src: $("src"), hl: $("hl"), gutter: $("gutter"), marks: $("marks"), edScroll: $("ed-scroll"),
    diag: $("diag"), status: $("status"), asm: $("asm"), example: $("example"), target: $("target"), opts: $("opts"),
    share: $("share"), download: $("download"), theme: $("theme"), showlib: $("showlib"),
    hexmap: $("hexmap"), hexscroll: $("hexscroll"), hexspace: $("hexspace"), hexrows: $("hexrows"), hexinfo: $("hexinfo"),
};
const FILE_NAME = "main.mg";
const LH = 20; // editor line height (style.css --lh)
const HEX_ROW = 18;

const DEFAULT_SOURCE = `// Edit the program: the machine code on the right follows as you type.
// Click an instruction to find its source line and its bytes in the executable.

struct Point {
    x: i64,
    y: i64,
}

fn Point.dist2(self: *Point) i64 {
    return self.x * self.x + self.y * self.y;
}

fn main() {
    var p = Point { x: 3, y: 4 };
    var sum = 0;
    for i in 1..=10 {
        p.x += i;
        sum += p.dist2();
    }
    println("sum = ", sum);
}
`;

const state = {
    source: "",
    target: "linux",
    options: { g: false, unchecked: false, strip: false, nostd: false },
    result: null,   // last successful or failed compile
    view: null,     // { exe, info, ann, code, textOff, mainFile, source }
    errLine: 0,
    curLine: 0,
};

// ------------------------------------------------------------------ storage (best effort)
function save(key, value) {
    try { localStorage.setItem(key, value); } catch (e) { /* private mode, blocked storage */ }
}
function load(key) {
    try { return localStorage.getItem(key); } catch (e) { return null; }
}

// ------------------------------------------------------------------ compiler (in a worker when possible)
let compileImpl;
function startCompiler() {
    let worker = null;
    try {
        worker = new Worker(new URL("./worker.js", import.meta.url), { type: "module" });
    } catch (e) {
        worker = null;
    }
    if (worker) {
        const waiting = new Map();
        let nextId = 1;
        worker.onmessage = (e) => {
            const w = waiting.get(e.data.id);
            waiting.delete(e.data.id);
            if (!w) return;
            if (e.data.error) w.reject(new Error(e.data.error));
            else w.resolve(e.data.result);
        };
        worker.onerror = (e) => {
            for (const w of waiting.values()) w.reject(new Error(e.message || "the compiler worker failed"));
            waiting.clear();
        };
        compileImpl = (source, options) => new Promise((resolve, reject) => {
            const id = nextId++;
            waiting.set(id, { resolve, reject });
            worker.postMessage({ id, source, options });
        });
    } else {
        const ready = import("./compiler.js").then(({ Compiler }) => Compiler.load(new URL("./magnesium.wasm", import.meta.url)));
        compileImpl = async (source, options) => (await ready).compile(source, { ...options, files: STD_FILES });
    }
}

function compileOptions() {
    const o = state.options;
    return { target: state.target, debug: o.g, unchecked: o.unchecked, strip: o.strip, noStd: o.nostd, fileName: FILE_NAME };
}

let pending = null, running = false, timer = 0;
function scheduleCompile(delay = 300) {
    clearTimeout(timer);
    setStatus("…", "");
    timer = setTimeout(() => {
        pending = { source: state.source, options: compileOptions() };
        pump();
    }, delay);
}
async function pump() {
    if (running || !pending) return;
    running = true;
    const job = pending;
    pending = null;
    setStatus("compiling…", "");
    try {
        const r = await compileImpl(job.source, job.options);
        if (!pending) show(r, job);
    } catch (e) {
        setStatus("compiler failed", "err");
        els.diag.className = "diag err";
        els.diag.textContent = `The compiler could not run: ${e.message}`;
    }
    running = false;
    pump();
}

// ------------------------------------------------------------------ editor
function lineCount(s) {
    let n = 1;
    for (let i = s.indexOf("\n"); i >= 0; i = s.indexOf("\n", i + 1)) n++;
    return n;
}

function renderEditor() {
    const s = state.source;
    els.hl.innerHTML = highlightMg(s) + "\n";
    const n = lineCount(s);
    if (els.gutter.childElementCount !== n) {
        let h = "";
        for (let i = 1; i <= n; i++) h += `<div>${i}</div>`;
        els.gutter.innerHTML = h;
    }
    renderMarks();
}

function renderMarks() {
    let h = "";
    if (state.errLine) h += `<div class="ed-mark error" style="top:${10 + (state.errLine - 1) * LH}px"></div>`;
    if (state.linkLine && state.linkLine !== state.errLine) h += `<div class="ed-mark linked" style="top:${10 + (state.linkLine - 1) * LH}px"></div>`;
    els.marks.innerHTML = h;
    const g = els.gutter.children;
    for (const el of els.gutter.querySelectorAll(".err, .cur")) el.className = "";
    if (state.errLine && g[state.errLine - 1]) g[state.errLine - 1].className = "err";
    if (state.curLine && g[state.curLine - 1] && state.curLine !== state.errLine) g[state.curLine - 1].className = "cur";
}

function cursorLine() {
    const ta = els.src;
    return lineCount(ta.value.slice(0, ta.selectionStart));
}

function setSource(text, { compile = true } = {}) {
    state.source = text;
    els.src.value = text;
    state.errLine = 0;
    state.linkLine = 0;
    renderEditor();
    if (compile) scheduleCompile(0);
}

function insertText(text) {
    els.src.focus();
    // execCommand keeps the browser's undo history; setRangeText is the fallback
    if (!document.execCommand || !document.execCommand("insertText", false, text)) {
        const ta = els.src, a = ta.selectionStart;
        ta.setRangeText(text, a, ta.selectionEnd, "end");
        ta.dispatchEvent(new Event("input"));
    }
}

function scrollEditorTo(line) {
    const top = 10 + (line - 1) * LH, sc = els.edScroll;
    if (top < sc.scrollTop + LH || top > sc.scrollTop + sc.clientHeight - 3 * LH)
        sc.scrollTop = Math.max(0, top - sc.clientHeight / 3);
}

function gotoLine(line, col = 1) {
    const lines = state.source.split("\n");
    let pos = 0;
    for (let i = 0; i < line - 1 && i < lines.length; i++) pos += lines[i].length + 1;
    pos += Math.min(col - 1, (lines[line - 1] || "").length);
    showPane("editor");
    els.src.focus({ preventScroll: true });
    els.src.setSelectionRange(pos, pos);
    scrollEditorTo(line);
    onCursor();
}

function onCursor() {
    const line = cursorLine();
    if (line === state.curLine) return;
    state.curLine = line;
    linkSourceLine(line, { scroll: true });
}

// ------------------------------------------------------------------ results
function setStatus(text, cls) {
    els.status.textContent = text;
    els.status.className = "status" + (cls ? " " + cls : "");
}

function fmtBytes(n) {
    return n.toLocaleString("en-US") + " bytes";
}
const hex = (n, w = 0) => n.toString(16).padStart(w, "0");

function show(r, job) {
    state.result = r;
    state.errLine = 0;
    if (r.exitCode !== 0 || !r.exe) {
        setStatus("error", "err");
        renderDiagnostics(r.stderr || r.stdout || `the compiler stopped with exit code ${r.exitCode}`);
        els.download.disabled = true;
        renderMarks();
        return; // keep the last good listing on screen while the program is being edited
    }
    const exe = parseExe(r.exe);
    const textOff = exe.fileOffset(r.meta.textAddr);
    const code = textOff >= 0 ? r.exe.subarray(textOff, textOff + r.meta.codeLen) : new Uint8Array(0);
    const ann = annotate(r.listing, code, r.meta);
    const mainFile = r.meta.files.indexOf(FILE_NAME);
    state.view = { r, exe, ann, code, textOff, mainFile, source: job.source, sel: null, picked: -1 };
    const ninsn = ann.rows.filter((x) => x.kind === "insn").length;
    setStatus(`✓ ${Math.round(r.ms)} ms · ${fmtBytes(r.exe.length)}`, "ok");
    const os = job.options.target === "macos" ? "macOS" : "Linux";
    const run = job.options.target === "macos"
        ? "chmod +x main && ./main   (x86-64; Rosetta on Apple Silicon)"
        : "chmod +x main && ./main   (any x86-64 Linux)";
    els.diag.className = "diag";
    els.diag.innerHTML = `<span class="okmark">✓</span> ${escapeHtml(`${os} ${exe.format} executable, ${fmtBytes(r.exe.length)}: ` +
        `${fmtBytes(r.meta.codeLen)} of machine code, ${ninsn.toLocaleString("en-US")} instructions. Compiled in your browser in ${Math.round(r.ms)} ms.`)}` +
        (r.stderr ? `\n${escapeHtml(r.stderr)}` : "") + `\nDownload, then run:  ${escapeHtml(run)}`;
    els.download.disabled = false;
    renderMarks();
    renderAsm();
    renderHex();
    state.curLine = 0;
    if (document.activeElement === els.src) onCursor();
}

function renderDiagnostics(text) {
    els.diag.className = "diag err";
    let first = 0;
    const html = escapeHtml(text).replace(/^(main\.mg):(\d+):(\d+):/gm, (all, f, l, c) => {
        if (!first) first = +l;
        return `<span class="loc" data-line="${l}" data-col="${c}">${f}:${l}:${c}</span>:`;
    });
    els.diag.innerHTML = html;
    state.errLine = first;
}

// ------------------------------------------------------------------ assembly
function sourceText(file, line) {
    const v = state.view;
    if (!v.srcLines) v.srcLines = new Map();
    if (!v.srcLines.has(file)) {
        const name = v.r.meta.files[file];
        const text = file === v.mainFile ? v.source : STD_FILES[name];
        v.srcLines.set(file, typeof text === "string" ? text.split("\n") : []);
    }
    return (v.srcLines.get(file)[line - 1] || "").trim();
}

function renderAsm() {
    const v = state.view;
    if (!v) return;
    const rows = v.ann.rows;
    const showLib = els.showlib.checked;
    // split into functions
    const funcs = [];
    let cur = null;
    rows.forEach((r, i) => {
        if (r.kind === "func" || !cur) funcs.push((cur = { name: r.kind === "func" ? r.text : "", start: i, end: i, user: false }));
        cur.end = i + 1;
        if (r.kind === "insn" && v.mainFile > 0 && r.file === v.mainFile) cur.user = true;
    });
    const out = [];
    const hidden = [];
    for (const f of funcs) {
        if (!f.user && !showLib) {
            hidden.push(f.name);
            continue;
        }
        let key = "";
        for (let i = f.start; i < f.end; i++) {
            const r = rows[i];
            if (r.kind === "func") {
                out.push(`<div class="fnh">${escapeHtml(r.text)}:${f.user ? "" : '<span class="lib">library</span>'}</div>`);
                key = "";
            } else if (r.kind === "label") out.push(`<div class="lbl">${escapeHtml(r.text)}:</div>`);
            else if (r.kind === "comment") out.push(`<div class="lbl">${escapeHtml(r.text)}</div>`);
            else {
                const k = `${r.file}:${r.line}`;
                if (k !== key && r.line) {
                    key = k;
                    const isMain = r.file === v.mainFile;
                    const where = isMain ? `${r.line}` : `${(v.r.meta.files[r.file] || "?").replace(/^.*\//, "")}:${r.line}`;
                    out.push(`<div class="src${isMain ? "" : " libsrc"}" data-k="${k}"><span class="ln">${escapeHtml(where)}</span><span class="tx">${highlightMg(sourceText(r.file, r.line))}</span></div>`);
                }
                const bytes = r.off >= 0 ? Array.from(v.code.subarray(r.off, r.off + r.len), (b) => hex(b, 2)).join(" ") : "";
                const addr = r.off >= 0 ? hex(v.r.meta.textAddr + r.off) : "";
                out.push(`<div class="ins" data-i="${i}" data-k="${k}"><span class="ad">${addr}</span><span class="by" title="${bytes}">${bytes}</span><span>${highlightAsm(r.text)}</span></div>`);
            }
        }
    }
    if (hidden.length)
        out.push(`<div class="more">${hidden.length} library function${hidden.length === 1 ? "" : "s"} not shown (${escapeHtml(hidden.slice(0, 6).join(", "))}${hidden.length > 6 ? ", …" : ""}). <button type="button" data-showlib>Show them</button></div>`);
    if (!v.ann.ok)
        out.push(`<div class="note">The instruction addresses could not be worked out past one instruction; please report this program.</div>`);
    if (!out.length) out.push(`<div class="empty">No code.</div>`);
    els.asm.innerHTML = out.join("");
    state.linkLine = 0;
    if (state.curLine) linkSourceLine(state.curLine, { scroll: false });
}

function linkSourceLine(line, { scroll }) {
    const v = state.view;
    for (const el of els.asm.querySelectorAll(".linked")) el.classList.remove("linked");
    state.linkLine = 0;
    if (!v || v.mainFile < 1) return renderMarks();
    const els2 = els.asm.querySelectorAll(`[data-k="${v.mainFile}:${line}"]`);
    if (els2.length) {
        state.linkLine = line;
        for (const el of els2) el.classList.add("linked");
        if (scroll && els.main.dataset.tab === "asm") {
            const box = els.asm.getBoundingClientRect(), r = els2[0].getBoundingClientRect();
            if (r.top < box.top || r.bottom > box.bottom) els.asm.scrollTop += r.top - box.top - box.height / 3;
        }
    }
    renderMarks();
}

function pickRow(i) {
    const v = state.view;
    const r = v.ann.rows[i];
    for (const el of els.asm.querySelectorAll(".picked")) el.classList.remove("picked");
    const el = els.asm.querySelector(`[data-i="${i}"]`);
    if (el) el.classList.add("picked");
    v.picked = i;
    if (r.off >= 0 && v.textOff >= 0) {
        v.sel = [v.textOff + r.off, v.textOff + r.off + r.len];
        hexScrollTo(v.sel[0]);
    }
    if (r.file === v.mainFile && r.line) {
        for (const x of els.asm.querySelectorAll(".linked")) x.classList.remove("linked");
        for (const x of els.asm.querySelectorAll(`[data-k="${r.file}:${r.line}"]`)) x.classList.add("linked");
        state.linkLine = r.line;
        renderMarks();
        scrollEditorTo(r.line);
    }
}

els.asm.addEventListener("click", (e) => {
    if (e.target.closest("[data-showlib]")) {
        els.showlib.checked = true;
        save("mg-showlib", "1");
        renderAsm();
        return;
    }
    const ins = e.target.closest(".ins");
    if (ins) return pickRow(+ins.dataset.i);
    const src = e.target.closest(".src");
    if (src && state.view) {
        const [file, line] = src.dataset.k.split(":").map(Number);
        if (file === state.view.mainFile) gotoLine(line);
    }
});
els.showlib.addEventListener("change", () => {
    save("mg-showlib", els.showlib.checked ? "1" : "0");
    renderAsm();
});

// ------------------------------------------------------------------ executable bytes
let hexState = null;

function renderHex() {
    const v = state.view;
    const bytes = v.r.exe, info = v.exe;
    const kinds = ["header", "commands", "code", "rodata", "data", "debug", "symbols", "strings", "padding"];
    const kindOf = new Uint8Array(bytes.length);
    for (const g of info.regions) kindOf.fill(Math.max(0, kinds.indexOf(g.kind)), g.start, g.end);
    // labels that start in each row: regions and symbols
    const marks = [];
    for (const g of info.regions) if (g.kind !== "padding") marks.push({ off: g.start, name: g.name });
    const syms = [];
    for (const s of info.symbols) {
        const off = info.fileOffset(s.addr);
        if (off >= 0) {
            syms.push({ off, end: off + (s.size || 0), name: s.name, func: s.func });
            marks.push({ off, name: s.name });
        }
    }
    marks.sort((a, b) => a.off - b.off);
    hexState = { bytes, kinds, kindOf, marks, syms, rowBytes: 16, hover: -1 };

    const typeName = info.format === "ELF" ? "ELF 64-bit, x86-64, static" : info.format === "Mach-O" ? "Mach-O 64-bit, x86-64, static" : "unknown format";
    let h = `<div class="fmt">${escapeHtml(typeName)}<span>${fmtBytes(bytes.length)} · entry 0x${hex(info.entry)}</span></div><h3>File layout</h3>`;
    info.regions.forEach((g, i) => {
        h += `<button type="button" data-region="${i}" title="${escapeHtml(g.name)}: file offsets 0x${hex(g.start)}–0x${hex(g.end)}"><span class="sw bg-${g.kind}"></span><span class="nm">${escapeHtml(g.name)}</span><span class="sz">${g.end - g.start}</span></button>`;
    });
    if (syms.length) {
        h += `<details><summary>Symbols (${syms.length})</summary>`;
        for (const s of syms) h += `<button type="button" data-sym="${s.off}"><span class="sw bg-${s.func ? "code" : "data"}"></span><span class="nm">${escapeHtml(s.name)}</span><span class="sz">${s.end - s.off}</span></button>`;
        h += `</details>`;
    } else h += `<h3>Symbols</h3><div class="fmt"><span>none (--strip)</span></div>`;
    els.hexmap.innerHTML = h;
    layoutHex();
}

function layoutHex() {
    if (!hexState) return;
    // 16 bytes a row (offset, bytes, text) when that fits, else 8
    if (!hexState.ch) {
        const probe = document.createElement("span");
        probe.className = "hr";
        probe.style.cssText = "position:absolute;visibility:hidden;padding:0";
        probe.textContent = "0".repeat(40);
        els.hexscroll.append(probe);
        hexState.ch = probe.getBoundingClientRect().width / 40 || 7.5;
        probe.remove();
    }
    const w = els.hexscroll.clientWidth;
    hexState.rowBytes = !w || w >= (9 + 50 + 17) * hexState.ch + 30 ? 16 : 8;
    els.hexrows.style.setProperty("--bw", hexState.rowBytes === 16 ? "50ch" : "25ch");
    els.hexrows.style.setProperty("--aw", hexState.rowBytes + 1 + "ch");
    els.hexspace.style.height = Math.ceil(hexState.bytes.length / hexState.rowBytes) * HEX_ROW + 40 + "px";
    drawHex();
}

function drawHex() {
    const hs = hexState;
    if (!hs) return;
    const v = state.view, sel = v && v.sel;
    const n = hs.bytes.length, rb = hs.rowBytes;
    const first = Math.max(0, Math.floor(els.hexscroll.scrollTop / HEX_ROW) - 8);
    const last = Math.min(Math.ceil(n / rb), first + Math.ceil((els.hexscroll.clientHeight || 600) / HEX_ROW) + 16);
    let mi = lowerBound(hs.marks, first * rb);
    const out = [];
    for (let row = first; row < last; row++) {
        const a = row * rb;
        let b = "", asc = "";
        for (let o = a; o < a + rb; o++) {
            if (o >= n) {
                b += "   ";
                continue;
            }
            const x = hs.bytes[o];
            let cls = "k-" + hs.kinds[hs.kindOf[o]];
            if (sel && o >= sel[0] && o < sel[1]) cls += " sel";
            b += `<i class="${cls}" data-o="${o}">${hex(x, 2)}</i>` + (o + 1 < a + rb ? (rb === 16 && o % 16 === 7 ? "  " : " ") : "");
            asc += x >= 32 && x < 127 ? escapeHtml(String.fromCharCode(x)) : ".";
        }
        const names = [];
        while (mi < hs.marks.length && hs.marks[mi].off < a + rb) {
            if (hs.marks[mi].off >= a) names.push(hs.marks[mi].name);
            mi++;
        }
        out.push(`<div class="hr"><span class="o">${hex(a, 8)}</span><span class="b">${b}</span><span class="a">${asc}</span><span class="n">${escapeHtml(names.join(", "))}</span></div>`);
    }
    els.hexrows.style.top = first * HEX_ROW + "px";
    els.hexrows.innerHTML = out.join("");
}

function lowerBound(arr, off) {
    let lo = 0, hi = arr.length;
    while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (arr[mid].off < off) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

function hexScrollTo(off) {
    if (!hexState) return;
    const top = Math.floor(off / hexState.rowBytes) * HEX_ROW;
    const sc = els.hexscroll;
    if (top < sc.scrollTop || top > sc.scrollTop + sc.clientHeight - 2 * HEX_ROW) sc.scrollTop = Math.max(0, top - sc.clientHeight / 3);
    drawHex();
}

function describeByte(o) {
    const v = state.view, hs = hexState;
    const g = v.exe.regions.find((x) => o >= x.start && o < x.end);
    let s = `<b>0x${hex(o)}</b>  ${hex(hs.bytes[o], 2)}  ${g ? escapeHtml(g.name) + (o > g.start ? `+0x${hex(o - g.start)}` : "") : ""}`;
    const sym = hs.syms.find((x) => o >= x.off && o < Math.max(x.end, x.off + 1));
    if (sym) s += `  ·  <b>${escapeHtml(sym.name)}</b>${o > sym.off ? `+0x${hex(o - sym.off)}` : ""}`;
    const insn = insnAt(o);
    if (insn) s += `  ·  ${highlightAsm(insn.text)}`;
    return s;
}

function insnAt(fileOff) {
    const v = state.view;
    if (!v || v.textOff < 0) return null;
    const off = fileOff - v.textOff;
    if (off < 0 || off >= v.code.length) return null;
    for (const r of v.ann.rows) if (r.kind === "insn" && r.off >= 0 && off >= r.off && off < r.off + r.len) return r;
    return null;
}

els.hexscroll.addEventListener("scroll", () => requestAnimationFrame(drawHex), { passive: true });
els.hexrows.addEventListener("mouseover", (e) => {
    const t = e.target.closest("i[data-o]");
    if (t) els.hexinfo.innerHTML = describeByte(+t.dataset.o);
});
els.hexrows.addEventListener("click", (e) => {
    const t = e.target.closest("i[data-o]");
    if (!t) return;
    const o = +t.dataset.o, insn = insnAt(o);
    els.hexinfo.innerHTML = describeByte(o);
    if (insn) {
        const i = state.view.ann.rows.indexOf(insn);
        if (!els.asm.querySelector(`[data-i="${i}"]`)) {
            els.showlib.checked = true;
            renderAsm();
        }
        pickRow(i);
        const el = els.asm.querySelector(`[data-i="${i}"]`);
        showTab("asm");
        if (el) el.scrollIntoView({ block: "center" });
    } else {
        const g = state.view.exe.regions.find((x) => o >= x.start && o < x.end);
        if (g) {
            state.view.sel = [g.start, g.end];
            drawHex();
        }
    }
});
els.hexmap.addEventListener("click", (e) => {
    const b = e.target.closest("button");
    if (!b || !state.view) return;
    if (b.dataset.region !== undefined) {
        const g = state.view.exe.regions[+b.dataset.region];
        state.view.sel = [g.start, g.end];
        els.hexinfo.innerHTML = `<b>${escapeHtml(g.name)}</b>  file offsets 0x${hex(g.start)}–0x${hex(g.end - 1)}, ${fmtBytes(g.end - g.start)}`;
        hexScrollTo(g.start);
        els.hexscroll.scrollTop = Math.floor(g.start / hexState.rowBytes) * HEX_ROW;
    } else if (b.dataset.sym !== undefined) {
        const s = hexState.syms.find((x) => x.off === +b.dataset.sym);
        state.view.sel = [s.off, Math.max(s.end, s.off + 1)];
        els.hexinfo.innerHTML = `<b>${escapeHtml(s.name)}</b>  file offset 0x${hex(s.off)}, ${fmtBytes(s.end - s.off)}`;
        els.hexscroll.scrollTop = Math.floor(s.off / hexState.rowBytes) * HEX_ROW;
    }
    drawHex();
});
new ResizeObserver(() => layoutHex()).observe(els.hexscroll);

// ------------------------------------------------------------------ tabs and panes
function showTab(tab) {
    els.main.dataset.tab = tab;
    for (const b of document.querySelectorAll(".tabs [role=tab]")) b.setAttribute("aria-selected", String(b.dataset.tab === tab));
    if (els.main.dataset.pane !== "editor") showPane(tab);
    if (tab === "hex") {
        layoutHex();
        // a selection made while the view was hidden could not scroll it
        const v = state.view;
        if (v && v.sel) hexScrollTo(v.sel[0]);
    }
}
function showPane(pane) {
    els.main.dataset.pane = pane;
    for (const b of document.querySelectorAll(".mtabs button")) b.setAttribute("aria-pressed", String(b.dataset.pane === pane));
    if (pane !== "editor" && els.main.dataset.tab !== pane) showTab(pane);
}
for (const b of document.querySelectorAll(".tabs [role=tab]")) b.addEventListener("click", () => showTab(b.dataset.tab));
for (const b of document.querySelectorAll(".mtabs button")) b.addEventListener("click", () => showPane(b.dataset.pane));

// ------------------------------------------------------------------ toolbar
function setTarget(t) {
    state.target = t === "macos" ? "macos" : "linux";
    for (const b of els.target.querySelectorAll("button")) b.setAttribute("aria-checked", String(b.dataset.target === state.target));
}
function setOptions(o) {
    for (const k of Object.keys(state.options)) state.options[k] = !!(o && o[k]);
    for (const box of els.opts.querySelectorAll("input[data-opt]")) box.checked = state.options[box.dataset.opt];
    if (Object.values(state.options).some(Boolean)) els.opts.dataset.on = "";
    else delete els.opts.dataset.on;
}
function persist() {
    save("mg-state", JSON.stringify({ source: state.source, target: state.target, options: state.options }));
}

els.target.addEventListener("click", (e) => {
    const b = e.target.closest("button");
    if (!b) return;
    setTarget(b.dataset.target);
    persist();
    scheduleCompile(0);
});
els.target.addEventListener("keydown", (e) => {
    if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
        setTarget(state.target === "linux" ? "macos" : "linux");
        els.target.querySelector(`[data-target="${state.target}"]`).focus();
        persist();
        scheduleCompile(0);
    }
});
els.opts.addEventListener("change", (e) => {
    const box = e.target.closest("input[data-opt]");
    if (!box) return;
    setOptions({ ...state.options, [box.dataset.opt]: box.checked });
    persist();
    scheduleCompile(0);
});
document.addEventListener("click", (e) => {
    if (els.opts.open && !els.opts.contains(e.target)) els.opts.open = false;
});

for (const name of Object.keys(EXAMPLES)) {
    const o = document.createElement("option");
    o.value = name;
    o.textContent = name + ".mg";
    els.example.append(o);
}
els.example.addEventListener("change", () => {
    const name = els.example.value;
    if (!name) return;
    const text = EXAMPLES[name];
    // examples/tiny.mg is built without the runtime
    setOptions({ ...state.options, nostd: /--no-std/.test(text.split("\n").slice(0, 4).join("\n")) });
    if (location.hash) history.replaceState(null, "", location.pathname + location.search);
    setSource(text);
    persist();
    els.example.value = "";
    els.edScroll.scrollTop = 0;
});

function toast(msg) {
    const t = document.createElement("div");
    t.className = "toast";
    t.setAttribute("role", "status");
    t.textContent = msg;
    document.body.append(t);
    setTimeout(() => t.remove(), 2600);
}

els.share.addEventListener("click", async () => {
    const frag = await encodeState({ source: state.source, target: state.target, options: state.options });
    const url = location.href.replace(/#.*$/, "") + "#" + frag;
    history.replaceState(null, "", "#" + frag);
    try {
        await navigator.clipboard.writeText(url);
        toast(`Link copied (${url.length.toLocaleString("en-US")} characters)`);
    } catch (e) {
        toast("The link is in the address bar: copy it from there");
    }
});

els.download.addEventListener("click", () => {
    const r = state.result;
    if (!r || !r.exe) return;
    const a = document.createElement("a");
    a.href = URL.createObjectURL(new Blob([r.exe], { type: "application/octet-stream" }));
    a.download = "main";
    document.body.append(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 10000);
});

function effectiveTheme() {
    const t = document.documentElement.dataset.theme;
    if (t) return t;
    return matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
}
els.theme.addEventListener("click", () => {
    const t = effectiveTheme() === "dark" ? "light" : "dark";
    document.documentElement.dataset.theme = t;
    save("mg-theme", t);
});

els.diag.addEventListener("click", (e) => {
    const loc = e.target.closest(".loc");
    if (loc) gotoLine(+loc.dataset.line, +loc.dataset.col);
});

// ------------------------------------------------------------------ editor events
els.src.addEventListener("input", () => {
    state.source = els.src.value;
    renderEditor();
    persist();
    scheduleCompile();
});
els.src.addEventListener("keydown", (e) => {
    const ta = els.src;
    if (e.key === "Tab" && !e.ctrlKey && !e.metaKey && !e.altKey) {
        if (e.shiftKey) return; // leave the editor with Shift+Tab
        e.preventDefault();
        insertText("    ");
    } else if (e.key === "Enter" && !e.ctrlKey && !e.metaKey && !e.altKey && !e.isComposing) {
        // keep the indentation of the line, one level more after `{`
        const before = ta.value.slice(0, ta.selectionStart);
        const line = before.slice(before.lastIndexOf("\n") + 1);
        let indent = line.match(/^[ \t]*/)[0];
        if (/\{\s*$/.test(line)) indent += "    ";
        e.preventDefault();
        insertText("\n" + indent);
    } else if (e.key === "Escape") {
        ta.blur();
    }
});
for (const ev of ["keyup", "click", "focus", "select"]) els.src.addEventListener(ev, onCursor);
document.addEventListener("selectionchange", () => {
    if (document.activeElement === els.src) onCursor();
});

window.addEventListener("hashchange", async () => {
    try {
        const s = await decodeState(location.hash);
        if (s) applyState(s);
    } catch (e) {
        toast("This link could not be read: " + e.message);
    }
});

function applyState(s) {
    setTarget(s.target);
    setOptions(s.options);
    setSource(s.source);
}

// ------------------------------------------------------------------ start
async function init() {
    document.title = `Magnesium ${VERSION} Playground`;
    els.showlib.checked = load("mg-showlib") === "1";
    startCompiler();
    let s = null;
    if (location.hash.length > 1) {
        try {
            s = await decodeState(location.hash);
        } catch (e) {
            toast("This link could not be read: " + e.message);
        }
    }
    if (!s) {
        try {
            const saved = JSON.parse(load("mg-state") || "null");
            if (saved && typeof saved.source === "string") s = saved;
        } catch (e) { /* ignore */ }
    }
    applyState(s || { source: DEFAULT_SOURCE, target: "linux", options: {} });
}
init();
