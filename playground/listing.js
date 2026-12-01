// Magnesium playground - ties the assembly listing to the machine code and the source.
//
// The listing (`magnesium asm`) has a line per instruction and label, in code order; the
// compiler's line table says at which code offset each source line starts. Walking the
// code with insnLength() gives every instruction line its offset and bytes.

import { insnLength } from "./x86len.js";

// rows: [{ kind: "label" | "func" | "insn", text, off, len, file, line }]
// ok: false if the listing and the code did not line up (rows then carry no offsets past that point)
export function annotate(listing, code, meta) {
    const rows = [];
    const lines = meta ? meta.lines : [];
    let li = 0, off = 0, ok = true;
    let file = 0, line = 0;
    for (const raw of listing.split("\n")) {
        if (!raw.trim()) continue;
        if (raw.startsWith("    ")) {
            const text = raw.trim();
            if (text.startsWith(";")) {
                rows.push({ kind: "comment", text, off: -1, len: 0, file: 0, line: 0 });
                continue;
            }
            while (li < lines.length && lines[li].off <= off) {
                file = lines[li].file;
                line = lines[li].line;
                li++;
            }
            const len = ok ? insnLength(code, off) : 0;
            if (!len) ok = false;
            rows.push({ kind: "insn", text, off: ok ? off : -1, len, file, line });
            off += len;
        } else {
            const text = raw.replace(/:$/, "");
            rows.push({ kind: text.startsWith(".") ? "label" : "func", text, off: ok ? off : -1, len: 0, file: 0, line: 0 });
        }
    }
    if (code && off !== code.length) ok = false;
    return { rows, ok, decoded: off };
}

// Group instruction rows into runs that come from the same source line (for the side-by-side view).
export function sourceRuns(rows) {
    const runs = [];
    let cur = null;
    for (const r of rows) {
        const key = r.kind === "insn" ? `${r.file}:${r.line}` : null;
        if (!cur || (key !== null && key !== cur.key)) {
            cur = { key: key || cur?.key || "0:0", file: r.file, line: r.line, rows: [] };
            runs.push(cur);
        }
        cur.rows.push(r);
    }
    return runs;
}
