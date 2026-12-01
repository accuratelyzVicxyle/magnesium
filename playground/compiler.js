// Magnesium playground - runs the compiler (magnesium.wasm, a WASI command) in memory.
//
// Works in browsers (main thread or worker) and in node. Every compile gets a fresh
// instance of the module: the compiler keeps its state in globals and leaves through
// exit() on the first error, exactly like the command-line program.
//
//   const mg = await Compiler.load(urlOrBytes);
//   const r = mg.compile(source, { target: "linux", files: STD_FILES });
//   r.exitCode, r.stderr (diagnostics), r.exe (Uint8Array or null), r.listing, r.meta
//
// Only the handful of WASI calls the compiler makes are implemented, over a tiny
// in-memory file system: one directory tree, preopened as "/".

const E = { SUCCESS: 0, BADF: 8, EXIST: 20, INVAL: 28, ISDIR: 31, NOENT: 44, NOSYS: 52, NOTDIR: 54, SPIPE: 70 };
const FT = { CHAR: 2, DIR: 3, FILE: 4 };
const O_CREAT = 1, O_DIRECTORY = 2, O_EXCL = 4, O_TRUNC = 8;
const ALL_RIGHTS = 0x1fffffffn;

class Exit {
    constructor(code) { this.code = code; }
}

function normalize(path) {
    const out = [];
    for (const part of path.split("/")) {
        if (part === "" || part === ".") continue;
        if (part === "..") out.pop();
        else out.push(part);
    }
    return "/" + out.join("/");
}

// One run of the module: memory views, file descriptors, captured output.
class Run {
    constructor(files, args, env) {
        this.files = files;           // Map: absolute path -> Uint8Array
        this.args = args;
        this.env = env;
        this.fds = [
            { kind: "out", buf: [] },  // 0: stdin (empty)
            { kind: "out", buf: [] },  // 1: stdout
            { kind: "out", buf: [] },  // 2: stderr
            { kind: "dir", path: "/", preopen: true },
        ];
        this.mem = null;
    }

    isDir(path) {
        if (path === "/") return true;
        const prefix = path + "/";
        for (const k of this.files.keys()) if (k.startsWith(prefix)) return true;
        return false;
    }

    view() { return new DataView(this.mem.buffer); }
    bytes() { return new Uint8Array(this.mem.buffer); }
    str(ptr, len) { return new TextDecoder().decode(this.bytes().subarray(ptr, ptr + len)); }

    writeStrings(list, ptrs, buf) {
        const dv = this.view(), u8 = this.bytes(), enc = new TextEncoder();
        for (const s of list) {
            dv.setUint32(ptrs, buf, true);
            ptrs += 4;
            const b = enc.encode(s);
            u8.set(b, buf);
            u8[buf + b.length] = 0;
            buf += b.length + 1;
        }
        return E.SUCCESS;
    }
    sizes(list, countPtr, sizePtr) {
        const dv = this.view(), enc = new TextEncoder();
        dv.setUint32(countPtr, list.length, true);
        dv.setUint32(sizePtr, list.reduce((n, s) => n + enc.encode(s).length + 1, 0), true);
        return E.SUCCESS;
    }

    resolve(dirfd, ptr, len) {
        const d = this.fds[dirfd];
        if (!d || d.kind !== "dir") return null;
        return normalize(d.path + "/" + this.str(ptr, len));
    }

    imports() {
        const run = this;
        const env = Object.entries(this.env).map(([k, v]) => `${k}=${v}`);
        return {
            wasi_snapshot_preview1: {
                args_get: (argv, buf) => run.writeStrings(run.args, argv, buf),
                args_sizes_get: (c, s) => run.sizes(run.args, c, s),
                environ_get: (envp, buf) => run.writeStrings(env, envp, buf),
                environ_sizes_get: (c, s) => run.sizes(env, c, s),
                clock_time_get(id, precision, out) {
                    run.view().setBigUint64(out, BigInt(Date.now()) * 1000000n, true);
                    return E.SUCCESS;
                },
                proc_exit(code) { throw new Exit(code); },
                fd_prestat_get(fd, out) {
                    const f = run.fds[fd];
                    if (!f || !f.preopen) return E.BADF;
                    const dv = run.view();
                    dv.setUint8(out, 0);
                    dv.setUint32(out + 4, new TextEncoder().encode(f.path).length, true);
                    return E.SUCCESS;
                },
                fd_prestat_dir_name(fd, ptr, len) {
                    const f = run.fds[fd];
                    if (!f || !f.preopen) return E.BADF;
                    run.bytes().set(new TextEncoder().encode(f.path).subarray(0, len), ptr);
                    return E.SUCCESS;
                },
                fd_fdstat_get(fd, out) {
                    const f = run.fds[fd];
                    if (!f) return E.BADF;
                    const dv = run.view();
                    dv.setUint8(out, f.kind === "dir" ? FT.DIR : f.kind === "file" ? FT.FILE : FT.CHAR);
                    dv.setUint16(out + 2, 0, true);
                    dv.setBigUint64(out + 8, ALL_RIGHTS, true);
                    dv.setBigUint64(out + 16, ALL_RIGHTS, true);
                    return E.SUCCESS;
                },
                fd_fdstat_set_flags: () => E.SUCCESS,
                fd_close(fd) {
                    const f = run.fds[fd];
                    if (!f) return E.BADF;
                    if (f.kind === "file" && f.dirty) run.files.set(f.path, f.data.slice(0, f.size));
                    run.fds[fd] = undefined;
                    return E.SUCCESS;
                },
                fd_read(fd, iovs, n, nread) {
                    const f = run.fds[fd];
                    if (!f) return E.BADF;
                    if (f.kind === "dir") return E.ISDIR;
                    const dv = run.view(), u8 = run.bytes();
                    let total = 0;
                    if (f.kind === "file") {
                        for (let i = 0; i < n; i++) {
                            const p = dv.getUint32(iovs + 8 * i, true), l = dv.getUint32(iovs + 8 * i + 4, true);
                            const k = Math.max(0, Math.min(l, f.size - f.pos));
                            u8.set(f.data.subarray(f.pos, f.pos + k), p);
                            f.pos += k;
                            total += k;
                            if (k < l) break;
                        }
                    }
                    dv.setUint32(nread, total, true);
                    return E.SUCCESS;
                },
                fd_write(fd, iovs, n, nwritten) {
                    const f = run.fds[fd];
                    if (!f) return E.BADF;
                    if (f.kind === "dir") return E.ISDIR;
                    const dv = run.view(), u8 = run.bytes();
                    let total = 0;
                    for (let i = 0; i < n; i++) {
                        const p = dv.getUint32(iovs + 8 * i, true), l = dv.getUint32(iovs + 8 * i + 4, true);
                        const chunk = u8.slice(p, p + l);
                        if (f.kind === "out") f.buf.push(chunk);
                        else {
                            if (f.append) f.pos = f.size;
                            const need = f.pos + l;
                            if (need > f.data.length) {
                                const grown = new Uint8Array(Math.max(need, f.data.length * 2, 4096));
                                grown.set(f.data.subarray(0, f.size));
                                f.data = grown;
                            }
                            f.data.set(chunk, f.pos);
                            f.pos += l;
                            f.size = Math.max(f.size, f.pos);
                            f.dirty = true;
                        }
                        total += l;
                    }
                    dv.setUint32(nwritten, total, true);
                    return E.SUCCESS;
                },
                fd_seek(fd, offset, whence, out) {
                    const f = run.fds[fd];
                    if (!f) return E.BADF;
                    if (f.kind !== "file") return E.SPIPE;
                    const base = whence === 0 ? 0 : whence === 1 ? f.pos : f.size;
                    const pos = base + Number(offset);
                    if (pos < 0) return E.INVAL;
                    f.pos = pos;
                    run.view().setBigUint64(out, BigInt(pos), true);
                    return E.SUCCESS;
                },
                path_filestat_get(dirfd, flags, ptr, len, out) {
                    const path = run.resolve(dirfd, ptr, len);
                    if (path === null) return E.BADF;
                    const data = run.files.get(path);
                    if (!data && !run.isDir(path)) return E.NOENT;
                    const dv = run.view();
                    for (let i = 0; i < 64; i += 8) dv.setBigUint64(out + i, 0n, true);
                    dv.setUint8(out + 16, data ? FT.FILE : FT.DIR);
                    dv.setBigUint64(out + 24, 1n, true);
                    dv.setBigUint64(out + 32, BigInt(data ? data.length : 0), true);
                    return E.SUCCESS;
                },
                path_open(dirfd, dirflags, ptr, len, oflags, rights, inherit, fdflags, out) {
                    const path = run.resolve(dirfd, ptr, len);
                    if (path === null) return E.BADF;
                    let data = run.files.get(path);
                    let entry;
                    if (data === undefined && run.isDir(path)) {
                        if (oflags & (O_CREAT | O_TRUNC)) return E.ISDIR;
                        entry = { kind: "dir", path };
                    } else {
                        if (oflags & O_DIRECTORY) return data === undefined ? E.NOENT : E.NOTDIR;
                        if (data === undefined) {
                            if (!(oflags & O_CREAT)) return E.NOENT;
                            data = new Uint8Array(0);
                            run.files.set(path, data);
                        } else if (oflags & O_EXCL) return E.EXIST;
                        if (oflags & O_TRUNC) {
                            data = new Uint8Array(0);
                            run.files.set(path, data);
                        }
                        entry = { kind: "file", path, data: data.slice(), size: data.length, pos: 0, append: !!(fdflags & 1) };
                    }
                    let fd = run.fds.indexOf(undefined, 4);
                    if (fd < 0) fd = run.fds.length;
                    run.fds[fd] = entry;
                    run.view().setUint32(out, fd, true);
                    return E.SUCCESS;
                },
                path_readlink: () => E.INVAL,
            },
        };
    }

    output(fd) {
        const parts = this.fds[fd] ? this.fds[fd].buf : [];
        const all = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
        let at = 0;
        for (const p of parts) all.set(p, at), (at += p.length);
        return new TextDecoder().decode(all);
    }
}

// Run a WASI command module once: returns { exitCode, stdout, stderr, files }.
export function runWasi(module, { args = [], env = {}, files = new Map() } = {}) {
    const run = new Run(files, args, env);
    const inst = new WebAssembly.Instance(module, run.imports());
    run.mem = inst.exports.memory;
    let exitCode = 0;
    try {
        inst.exports._start();
    } catch (e) {
        if (e instanceof Exit) exitCode = e.code;
        else {
            run.fds[2].buf.push(new TextEncoder().encode(`magnesium: internal error: ${e && e.message ? e.message : e}\n`));
            exitCode = 70;
        }
    }
    return { exitCode, stdout: run.output(1), stderr: run.output(2), files };
}

function parseMeta(text) {
    const meta = { textAddr: 0, codeLen: 0, files: [""], lines: [] };
    for (const line of text.split("\n")) {
        const w = line.split(" ");
        if (w[0] === "text_addr") meta.textAddr = parseInt(w[1], 16);
        else if (w[0] === "code_len") meta.codeLen = +w[1];
        else if (w[0] === "file") meta.files[+w[1]] = w.slice(2).join(" ");
        else if (w[0] === "line") meta.lines.push({ off: +w[1], file: +w[2], line: +w[3] });
    }
    return meta;
}

export class Compiler {
    constructor(module) { this.module = module; }

    // `source`: a URL, Response, ArrayBuffer or Uint8Array with magnesium.wasm
    static async load(source) {
        let bytes = source;
        if (typeof source === "string" || source instanceof URL) bytes = await fetch(source);
        if (typeof Response !== "undefined" && bytes instanceof Response) {
            if (!bytes.ok) throw new Error(`cannot load the compiler: HTTP ${bytes.status}`);
            bytes = await bytes.arrayBuffer();
        }
        return new Compiler(await WebAssembly.compile(bytes));
    }

    // options: target ("linux" | "macos"), debug, strip, unchecked, noStd, noInline,
    //          files ({ "/lib/std/core.mg": text, ... }), libDir (default "/lib"),
    //          fileName (default "main.mg"), cwd (working directory for relative names, default "/")
    compile(source, opts = {}) {
        const libDir = opts.libDir || "/lib";
        const fileName = opts.fileName || "main.mg";
        const enc = new TextEncoder();
        const files = new Map();
        for (const [path, text] of Object.entries(opts.files || {}))
            files.set(normalize(path), typeof text === "string" ? enc.encode(text) : text);
        const cwd = opts.cwd || "/";
        files.set(normalize(fileName.startsWith("/") ? fileName : cwd + "/" + fileName), enc.encode(source));
        const args = ["mgplay", fileName, "--target", opts.target || "linux"];
        if (opts.debug) args.push("-g");
        if (opts.strip) args.push("--strip");
        if (opts.unchecked) args.push("--unchecked");
        if (opts.noStd) args.push("--no-std");
        if (opts.noInline) args.push("--no-inline");
        const t0 = typeof performance !== "undefined" ? performance.now() : Date.now();
        const r = runWasi(this.module, { args, env: { MAGNESIUM_LIB: libDir, MGPLAY_CWD: cwd }, files });
        const ms = (typeof performance !== "undefined" ? performance.now() : Date.now()) - t0;
        const dec = new TextDecoder();
        const ok = r.exitCode === 0;
        return {
            exitCode: r.exitCode,
            stdout: r.stdout,
            stderr: r.stderr,
            exe: ok ? files.get("/out/prog") || null : null,
            listing: ok && files.has("/out/listing.s") ? dec.decode(files.get("/out/listing.s")) : "",
            meta: ok && files.has("/out/meta.txt") ? parseMeta(dec.decode(files.get("/out/meta.txt"))) : null,
            ms,
        };
    }
}
