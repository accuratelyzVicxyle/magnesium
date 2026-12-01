// Magnesium playground - shareable links: the program and the settings in the URL fragment.
//
//   #z=<base64url of deflate-raw(UTF-8 source)>&t=macos&o=g,unchecked
//   #s=<base64url of the UTF-8 source>   (written where CompressionStream is missing; also read)
//
// The fragment never reaches a server, so the program stays between the people who
// share the link.

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

export function toBase64url(bytes) {
    let s = "";
    for (let i = 0; i < bytes.length; i += 3) {
        const n = (bytes[i] << 16) | ((bytes[i + 1] ?? 0) << 8) | (bytes[i + 2] ?? 0);
        s += B64[(n >> 18) & 63] + B64[(n >> 12) & 63];
        if (i + 1 < bytes.length) s += B64[(n >> 6) & 63];
        if (i + 2 < bytes.length) s += B64[n & 63];
    }
    return s;
}

export function fromBase64url(s) {
    s = s.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    const out = new Uint8Array(Math.floor((s.length * 3) / 4));
    let o = 0, acc = 0, bits = 0;
    for (const c of s) {
        const v = B64.indexOf(c);
        if (v < 0) throw new Error("bad character in link");
        acc = (acc << 6) | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[o++] = (acc >> bits) & 255;
        }
    }
    return out.subarray(0, o);
}

async function pipe(bytes, stream) {
    const chunks = [];
    const reader = new Blob([bytes]).stream().pipeThrough(stream).getReader();
    for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        chunks.push(value);
    }
    const out = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0));
    let at = 0;
    for (const c of chunks) out.set(c, at), (at += c.length);
    return out;
}

const OPTIONS = ["g", "unchecked", "strip", "nostd"];

// state: { source, target: "linux" | "macos", options: { g, unchecked, strip, nostd } }
export async function encodeState(state, { compress = typeof CompressionStream !== "undefined" } = {}) {
    const utf8 = new TextEncoder().encode(state.source);
    const parts = [];
    if (compress) parts.push("z=" + toBase64url(await pipe(utf8, new CompressionStream("deflate-raw"))));
    else parts.push("s=" + toBase64url(utf8));
    if (state.target && state.target !== "linux") parts.push("t=" + state.target);
    const on = OPTIONS.filter((o) => state.options && state.options[o]);
    if (on.length) parts.push("o=" + on.join(","));
    return parts.join("&");
}

// The state in a fragment (with or without the leading "#"), or null if it holds no program.
export async function decodeState(fragment) {
    const params = new Map();
    for (const part of fragment.replace(/^#/, "").split("&")) {
        const eq = part.indexOf("=");
        if (eq > 0) params.set(part.slice(0, eq), part.slice(eq + 1));
    }
    let bytes;
    if (params.has("z")) {
        if (typeof DecompressionStream === "undefined") throw new Error("this browser cannot open compressed links");
        bytes = await pipe(fromBase64url(params.get("z")), new DecompressionStream("deflate-raw"));
    } else if (params.has("s")) bytes = fromBase64url(params.get("s"));
    else return null;
    const source = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    const target = params.get("t") === "macos" ? "macos" : "linux";
    const options = {};
    for (const o of (params.get("o") || "").split(",")) if (OPTIONS.includes(o)) options[o] = true;
    return { source, target, options };
}
