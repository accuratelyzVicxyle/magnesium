// Magnesium playground - node tests (run scripts/build-playground.sh first, or pass --test to it).
//
//   node playground/test/run.mjs [--quick] [--no-native]
//
// 1. The WebAssembly compiler writes byte-identical executables to the native one
//    (./magnesium, built with `make` if missing) for every program in examples/ and
//    tests/cases/, for Linux and macOS, normally and with -g; a few flag combinations
//    (--strip, --unchecked, --no-std) on top. tests/errors/ must fail with the same message.
// 2. The listing lines up with the machine code (instruction lengths add up exactly), and
//    the instruction boundaries agree with objdump's disassembly where objdump is installed.
// 3. The executable parser covers every byte and finds the symbols nm finds.
// 4. Share links round-trip.
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const site = join(root, "build/playground");
const quick = process.argv.includes("--quick");
const noNative = process.argv.includes("--no-native");
if (!existsSync(join(site, "magnesium.wasm"))) {
    console.error("run scripts/build-playground.sh first");
    process.exit(2);
}
const imp = (f) => import(pathToFileURL(join(site, f)).href);
const { Compiler } = await imp("compiler.js");
const { STD_FILES } = await imp("std.js");
const { parseExe } = await imp("exefmt.js");
const { annotate } = await imp("listing.js");
const { encodeState, decodeState, toBase64url, fromBase64url } = await imp("share.js");
const { highlightMg, highlightAsm } = await imp("highlight.js");

let pass = 0, fail = 0;
function check(cond, what, detail = "") {
    if (cond) pass++;
    else {
        fail++;
        console.log(`FAIL ${what}${detail ? "\n     " + String(detail).split("\n").slice(0, 6).join("\n     ") : ""}`);
    }
    return !!cond;
}

const mg = await Compiler.load(readFileSync(join(site, "magnesium.wasm")));
const tmp = mkdtempSync(join(tmpdir(), "mgplay-"));
process.on("exit", () => rmSync(tmp, { recursive: true, force: true }));
const has = (tool) => spawnSync("sh", ["-c", `command -v ${tool}`]).status === 0;

// ---------------------------------------------------------------- 1. byte identity with the native compiler
const native = join(root, "magnesium");
if (!noNative && !existsSync(native)) execFileSync("make", ["-s"], { cwd: root, stdio: "inherit" });

// the in-memory file system mirrors the repository at its real path, so file names
// (and with -g the working directory and library paths) are the same in both builds
const libDir = join(root, "lib");
const vfs = {};
for (const [path, text] of Object.entries(STD_FILES)) vfs[libDir + path.slice("/lib".length)] = text;
const list = (dir, ext = ".mg") => readdirSync(join(root, dir)).filter((f) => f.endsWith(ext)).sort().map((f) => `${dir}/${f}`);
const programs = [...list("examples"), ...list("tests/cases")];
for (const p of programs) vfs[join(root, p)] = readFileSync(join(root, p), "utf8");
// files that programs import from directories of their own (tests/cases/modules/*.mg, also
// imported by tests/errors/module_*.mg as ../cases/modules/...): in the file system, but not
// compiled on their own
for (const dir of ["examples", "tests/cases"])
    for (const d of readdirSync(join(root, dir), { withFileTypes: true }))
        if (d.isDirectory())
            for (const f of list(`${dir}/${d.name}`)) vfs[join(root, f)] = readFileSync(join(root, f), "utf8");
check(Object.keys(STD_FILES).length === readdirSync(join(root, "lib/std")).filter((f) => f.endsWith(".mg")).length, "std.js has every lib/std file");

function wasmBuild(p, target, flags) {
    return mg.compile(readFileSync(join(root, p), "utf8"), {
        fileName: p, cwd: root, libDir, files: vfs, target,
        debug: flags.includes("-g"), strip: flags.includes("--strip"), unchecked: flags.includes("--unchecked"), noStd: flags.includes("--no-std"),
    });
}
function nativeBuild(p, target, flags) {
    const out = join(tmp, "native");
    rmSync(out, { force: true });
    const r = spawnSync(native, ["build", p, "--target", target, ...flags, "-o", out], { cwd: root, env: { ...process.env, MAGNESIUM_LIB: libDir }, encoding: "utf8" });
    return { status: r.status, stderr: r.stderr, exe: r.status === 0 ? readFileSync(out) : null };
}

const variants = [[]];
if (!quick) variants.push(["-g"]);
const extra = [
    ["examples/hello.mg", ["--strip"]],
    ["examples/raytracer.mg", ["--unchecked"]],
    ["examples/tiny.mg", ["--no-std"]],
    ["examples/tiny.mg", ["--no-std", "--strip"]],
    ["tests/cases/bounds.mg", ["--unchecked", "-g"]],
];
const jobs = [];
for (const p of quick ? programs.filter((_, i) => i % 6 === 0) : programs) for (const flags of variants) jobs.push([p, flags]);
jobs.push(...extra);

let compiled = 0, aligned = 0, wasmMs = 0;
const built = []; // [program, target, flags, exe, result] for the later checks
for (const [p, flags] of jobs) {
    for (const target of ["linux", "macos"]) {
        const what = `${p} --target ${target} ${flags.join(" ")}`.trim();
        const w = wasmBuild(p, target, flags);
        wasmMs += w.ms;
        if (!check(w.exitCode === 0 && w.exe, `${what}: wasm compile`, w.stderr)) continue;
        compiled++;
        if (!noNative) {
            const n = nativeBuild(p, target, flags);
            if (check(n.status === 0, `${what}: native compile`, n.stderr)) {
                const same = n.exe.length === w.exe.length && n.exe.every((b, i) => b === w.exe[i]);
                let at = 0;
                if (!same) while (at < n.exe.length && n.exe[at] === w.exe[at]) at++;
                check(same, `${what}: byte-identical to the native compiler`, same ? "" : `sizes ${n.exe.length} / ${w.exe.length}, first difference at 0x${at.toString(16)}`);
            }
        }
        // 2. the listing lines up with the code
        const info = parseExe(w.exe);
        const textOff = info.fileOffset(w.meta.textAddr);
        const code = w.exe.subarray(textOff, textOff + w.meta.codeLen);
        const a = annotate(w.listing, code, w.meta);
        if (check(a.ok && textOff > 0, `${what}: listing lines up with the code`, `decoded ${a.decoded} of ${w.meta.codeLen} bytes`)) aligned++;
        built.push([p, target, flags, w.exe, w, info, a]);
    }
}
console.log(`compiled ${compiled} programs in wasm (${(wasmMs / 1000).toFixed(1)} s), ${noNative ? "native comparison skipped" : "compared with the native compiler"}, ${aligned} listings aligned`);

// the source line table is used: some instruction of main() comes from a line of the program
{
    const w = mg.compile("fn main() {\n    var x = 41;\n    x += 1;\n    println(x);\n}\n", { files: STD_FILES });
    const info = parseExe(w.exe);
    const off = info.fileOffset(w.meta.textAddr);
    const a = annotate(w.listing, w.exe.subarray(off, off + w.meta.codeLen), w.meta);
    const mainFile = w.meta.files.indexOf("main.mg");
    check(mainFile > 0, "main.mg is in the line table's files", w.meta.files.join(", "));
    const lines = new Set(a.rows.filter((r) => r.kind === "insn" && r.file === mainFile).map((r) => r.line));
    check(lines.has(4), "line 4 (println) has instructions", [...lines].join(","));
    check(a.rows.some((r) => r.kind === "func" && r.text === "main"), "the listing has main");
}

// errors: same message as the native compiler, exit code 1
let nerr = 0;
for (const p of quick ? list("tests/errors").slice(0, 10) : list("tests/errors")) {
    const src = readFileSync(join(root, p), "utf8");
    vfs[join(root, p)] = src;
    const w = wasmBuild(p, "linux", []);
    const want = src.split("\n")[0].replace(/^\/\/ error: /, "");
    check(w.exitCode === 1 && w.exe === null, `${p}: rejected`, w.stderr);
    check(w.stderr.includes(want), `${p}: message has "${want}"`, w.stderr);
    if (!noNative) {
        const n = nativeBuild(p, "linux", []);
        check(n.stderr === w.stderr, `${p}: same diagnostics as the native compiler`, `native:\n${n.stderr}\nwasm:\n${w.stderr}`);
    }
    nerr++;
}
console.log(`checked ${nerr} rejected programs`);

// ---------------------------------------------------------------- 2b. instruction boundaries vs objdump
const objdump = ["llvm-objdump", "objdump"].find(has);
if (objdump) {
    let compared = 0;
    for (const [p, target, flags, exe, w, info, a] of built) {
        if (flags.length || (quick && compared >= 4) || compared >= 40 || !a.ok) continue;
        const file = join(tmp, "dis");
        execFileSync("sh", ["-c", 'cat > "$1"', "sh", file], { input: exe });
        const r = spawnSync(objdump, ["-d", "--no-show-raw-insn", file], { encoding: "utf8", maxBuffer: 1 << 28 });
        if (r.status !== 0) continue;
        const theirs = new Set();
        for (const m of r.stdout.matchAll(/^\s*([0-9a-f]+):/gm)) theirs.add(parseInt(m[1], 16));
        const ours = a.rows.filter((x) => x.kind === "insn").map((x) => w.meta.textAddr + x.off);
        const missing = ours.filter((x) => !theirs.has(x));
        check(missing.length === 0, `${p} (${target}): every instruction start is one objdump finds`, `${missing.length} differ, first 0x${(missing[0] || 0).toString(16)}`);
        compared++;
    }
    console.log(`compared instruction boundaries with ${objdump} for ${compared} executables`);
} else console.log("objdump not installed: instruction boundaries not cross-checked");

// ---------------------------------------------------------------- 3. executable structure
{
    let n = 0;
    const nm = has("nm") ? "nm" : null;
    for (const [p, target, flags, exe, w, info] of built) {
        const what = `${p} (${target} ${flags.join(" ")})`;
        let at = 0, contiguous = true;
        for (const r of info.regions) {
            if (r.start !== at) contiguous = false;
            at = r.end;
        }
        check(contiguous && at === exe.length, `${what}: regions cover the file`);
        check(info.format === (target === "linux" ? "ELF" : "Mach-O"), `${what}: format`);
        const code = info.regions.find((r) => r.kind === "code");
        const textOff = info.fileOffset(w.meta.textAddr);
        check(code && textOff >= code.start && textOff < code.end, `${what}: the code region holds the code`);
        check(info.fileOffset(info.entry) >= 0, `${what}: entry point is in the file`, info.entry.toString(16));
        if (flags.includes("--strip")) check(info.symbols.length === 0, `${what}: stripped, no symbols`);
        else if (nm && !flags.length && n < (quick ? 4 : 30)) {
            const file = join(tmp, "nm");
            execFileSync("sh", ["-c", 'cat > "$1"', "sh", file], { input: exe });
            const r = spawnSync(nm, [file], { encoding: "utf8" });
            if (r.status === 0) {
                const theirs = new Map();
                for (const m of r.stdout.matchAll(/^([0-9a-f]+) [A-Za-z] (\S+)$/gm))
                    theirs.set(target === "macos" ? m[2].replace(/^_/, "") : m[2], parseInt(m[1], 16));
                const ours = new Map(info.symbols.map((s) => [s.name, s.addr]));
                const diff = [...theirs].filter(([k, v]) => ours.get(k) !== v);
                check(diff.length === 0 && theirs.size > 0, `${what}: symbols match nm`, diff.slice(0, 3).map(([k, v]) => `${k} ${v.toString(16)} vs ${ours.get(k)?.toString(16)}`).join("; "));
                n++;
            }
        }
    }
    console.log(`checked the structure of ${built.length} executables${nm ? `, symbols against nm for ${n}` : ""}`);
}

// ---------------------------------------------------------------- 4. share links
{
    const samples = [
        "",
        "fn main() {}\n",
        readFileSync(join(root, "examples/raytracer.mg"), "utf8"),
        "// unicode: π ≈ 3.14159, emoji 🚀, \"quotes\" & <tags> #hash ?query=1&x=2\n",
        Array.from({ length: 300 }, (_, i) => String.fromCharCode(32 + ((i * 7919) % 95))).join(""),
    ];
    for (const compress of [true, false]) {
        for (const source of samples) {
            for (const st of [
                { source, target: "linux", options: {} },
                { source, target: "macos", options: { g: true, unchecked: true, strip: true, nostd: true } },
            ]) {
                const frag = await encodeState(st, { compress });
                check(/^[A-Za-z0-9_=&,.-]*$/.test(frag), "fragment uses only URL-safe characters", frag.slice(0, 80));
                const back = await decodeState("#" + frag);
                check(back && back.source === st.source && back.target === st.target, `share round trip (compress=${compress}, ${source.length} chars)`);
                for (const k of ["g", "unchecked", "strip", "nostd"]) check(!!back.options[k] === !!st.options[k], `share option ${k}`);
            }
        }
    }
    const big = readFileSync(join(root, "examples/raytracer.mg"), "utf8");
    const frag = await encodeState({ source: big, target: "linux", options: {} });
    check(frag.length < big.length * 0.6, "compression shortens links", `${frag.length} for ${big.length} chars`);
    check((await decodeState("#t=macos")) === null, "a fragment without a program gives null");
    let threw = false;
    try {
        await decodeState("#z=@@@");
    } catch (e) {
        threw = true;
    }
    check(threw, "a damaged link is reported");
    for (let n = 0; n < 200; n++) {
        const bytes = Uint8Array.from({ length: n }, (_, i) => (i * 131 + n) & 255);
        const back = fromBase64url(toBase64url(bytes));
        check(back.length === n && back.every((b, i) => b === bytes[i]), `base64url round trip of ${n} bytes`);
    }
}

// ---------------------------------------------------------------- 5. highlighting keeps the text
{
    const strip = (html) => html.replace(/<[^>]+>/g, "").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&amp;/g, "&");
    for (const p of programs.slice(0, quick ? 5 : programs.length)) {
        const src = readFileSync(join(root, p), "utf8");
        check(strip(highlightMg(src)) === src, `${p}: highlighting keeps every character`);
    }
    for (const [, , , , w] of built.slice(0, quick ? 2 : 20))
        for (const line of w.listing.split("\n").filter((l) => l.startsWith("    ")))
            if (strip(highlightAsm(line.trim())) !== line.trim()) {
                check(false, `asm highlighting keeps "${line.trim()}"`);
                break;
            }
    check(highlightMg("fn Vec.push(self: *Vec) {}").includes('<span class="ty">Vec</span>'), "method receiver type is highlighted as a type");
}

console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
