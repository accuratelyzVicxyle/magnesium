// Magnesium playground - syntax highlighting for Magnesium source and the x86-64 listing.
// The Magnesium rules follow editors/vscode/syntaxes/magnesium.tmLanguage.json.

export function escapeHtml(s) {
    return s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
}

const KEYWORDS = new Set(["if", "else", "while", "for", "in", "loop", "break", "continue", "return", "defer", "match",
    "import", "fn", "struct", "enum", "let", "var", "const", "as", "sizeof", "type"]);
const TYPES = new Set(["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "isize", "usize", "f32", "f64", "bool", "void"]);
const CONSTANTS = new Set(["true", "false", "null", "undefined", "OS_MACOS", "OS_LINUX", "ARCH_X86_64", "ARCH_AARCH64"]);
const BUILTINS = new Set(["print", "println", "syscall", "sqrt", "mem_copy", "mem_fill", "assert"]);

const ESC = String.raw`\\(?:[ntr0e\\"']|x[0-9A-Fa-f]{2})`;
const TOKEN = new RegExp(
    [
        String.raw`(?<comment>//[^\n]*|/\*[\s\S]*?(?:\*/|$))`,
        String.raw`(?<string>"(?:[^"\\\n]|\\.)*(?:"|$))`,
        String.raw`(?<char>'(?:[^'\\\n]|${ESC})')`,
        String.raw`(?<number>\b(?:0[xX][0-9A-Fa-f_]+|0[bB][01_]+|0[oO][0-7_]+|[0-9][0-9_]*(?:\.[0-9][0-9_]*(?:[eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+)?)\b)`,
        String.raw`(?<word>[A-Za-z_][A-Za-z0-9_]*)`,
        String.raw`(?<op>=>|\.\.=?|(?:<<|>>|[-+*/%&|^])=|==|!=|<=|>=|&&|\|\||<<|>>|[-+*/%&|^~!<>=])`,
    ].join("|"),
    "gm",
);

const NEXT = /\s*([(.])/y;

// HTML for Magnesium source, one string (newlines kept).
export function highlightMg(src) {
    let out = "", at = 0, prevWord = "";
    TOKEN.lastIndex = 0;
    for (let m; (m = TOKEN.exec(src)); ) {
        if (m.index > at) out += escapeHtml(src.slice(at, m.index));
        const text = m[0], g = m.groups;
        let cls = "";
        if (g.comment) cls = "cm";
        else if (g.string) cls = "st";
        else if (g.char) cls = "st";
        else if (g.number) cls = "nu";
        else if (g.op) cls = "op";
        else if (g.word) {
            NEXT.lastIndex = TOKEN.lastIndex;
            const next = (NEXT.exec(src) || [])[1];
            if (KEYWORDS.has(text)) cls = "kw";
            else if (TYPES.has(text)) cls = "ty";
            else if (CONSTANTS.has(text)) cls = "co";
            else if (BUILTINS.has(text) && next === "(") cls = "bi";
            else if (prevWord === "fn" && next === ".") cls = "ty"; // fn Type.method(
            else if (next === "(" || prevWord === "fn") cls = "fn";
            else if (prevWord === "struct" || prevWord === "enum" || prevWord === "type" || /^[A-Z][a-z0-9]/.test(text)) cls = "ty";
        }
        prevWord = g.word ? text : "";
        out += cls ? `<span class="${cls}">${escapeHtml(text)}</span>` : escapeHtml(text);
        at = TOKEN.lastIndex;
    }
    return out + escapeHtml(src.slice(at));
}

const REG = /^(?:[re]?(?:ax|bx|cx|dx|si|di|sp|bp)|[abcd][lh]|(?:si|di|sp|bp)l|r(?:[89]|1[0-5])[dwb]?|xmm(?:[0-9]|1[0-5])|rip)$/;

// HTML for one instruction of the listing (NASM syntax).
export function highlightAsm(text) {
    const m = text.match(/^((?:rep |lock |o16 )?[a-z0-9]+)(.*)$/);
    if (!m) return escapeHtml(text);
    const ops = m[2].replace(/(\.L[0-9]+)|([A-Za-z_][A-Za-z0-9_.]*)|(-?\b(?:0x[0-9a-fA-F]+|[0-9]+)\b)|([^A-Za-z0-9_.-]+|.)/g, (all, label, word, num, other) => {
        if (label) return `<span class="lb">${label}</span>`;
        if (word) {
            if (REG.test(word)) return `<span class="rg">${word}</span>`;
            if (/^(?:byte|word|dword|qword|rel|short|near)$/.test(word)) return `<span class="sz">${word}</span>`;
            return `<span class="sy">${escapeHtml(word)}</span>`;
        }
        if (num) return `<span class="nu">${num}</span>`;
        return escapeHtml(other);
    });
    return `<span class="mn">${escapeHtml(m[1])}</span>${ops}`;
}
