// Magnesium playground - tests the page in a real (headless) Chrome over the DevTools protocol.
//
//   CHROME=/path/to/chrome node playground/test/browser.mjs [--shots DIR]
//
// Serves build/playground on a local port, then: the page loads and compiles the default
// program; the listing, the hex view and the diagnostics react to edits; the target switch
// gives a Mach-O; an example loads; a share link opens the same program in a fresh tab;
// the narrow (phone) layout and both themes render. Needs Chrome or chrome-headless-shell
// (CHROME, or the newest one in ~/.cache/puppeteer that starts). No npm packages.
import { spawn, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, extname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const site = join(root, "build/playground");
const shotsAt = process.argv.indexOf("--shots");
const shots = shotsAt > 0 ? resolve(process.argv[shotsAt + 1]) : null;
if (shots) mkdirSync(shots, { recursive: true });

function findChrome() {
    if (process.env.CHROME) return process.env.CHROME;
    const cands = [];
    const cache = join(homedir(), ".cache/puppeteer");
    for (const kind of ["chrome-headless-shell", "chrome"]) {
        const dir = join(cache, kind);
        if (!existsSync(dir)) continue;
        for (const v of readdirSync(dir).sort().reverse()) {
            for (const p of [
                `${kind}-mac-x64/chrome-headless-shell`, `${kind}-mac-arm64/chrome-headless-shell`, `${kind}-linux64/chrome-headless-shell`,
                "chrome-mac-x64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing", "chrome-linux64/chrome",
            ]) if (existsSync(join(dir, v, p))) cands.push(join(dir, v, p));
        }
    }
    for (const c of ["google-chrome", "chromium", "chromium-browser"]) {
        const r = spawnSync("sh", ["-c", `command -v ${c}`], { encoding: "utf8" });
        if (r.status === 0) cands.push(r.stdout.trim());
    }
    // the newest may not start on an older OS: take the first that answers --version
    for (const c of cands) if (spawnSync(c, ["--version"], { timeout: 20000 }).status === 0) return c;
    return null;
}

const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".wasm": "application/wasm", ".svg": "image/svg+xml" };
const server = createServer((req, res) => {
    let path = decodeURIComponent(new URL(req.url, "http://x").pathname);
    if (path.endsWith("/")) path += "index.html";
    const file = join(site, path);
    if (!file.startsWith(site) || !existsSync(file)) {
        res.writeHead(404).end("not found");
        return;
    }
    res.writeHead(200, { "content-type": TYPES[extname(file)] || "application/octet-stream" }).end(readFileSync(file));
});
await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
const base = `http://127.0.0.1:${server.address().port}/`;

const chrome = findChrome();
if (!chrome) {
    console.log("no Chrome found (set CHROME): browser tests skipped");
    process.exit(0);
}
const profile = mkdtempSync(join(tmpdir(), "mgplay-chrome-"));
const proc = spawn(chrome, ["--headless", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run",
    "--disable-gpu", "--no-default-browser-check", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
const wsUrl = await new Promise((ok, fail) => {
    let err = "";
    proc.stderr.on("data", (d) => {
        err += d;
        const m = err.match(/DevTools listening on (ws:\/\/\S+)/);
        if (m) ok(m[1]);
    });
    proc.on("exit", () => fail(new Error("Chrome exited: " + err.slice(-500))));
    setTimeout(() => fail(new Error("Chrome did not start")), 30000);
});
function cleanup() {
    try { proc.kill(); } catch (e) { /* gone */ }
    server.close();
    setTimeout(() => rmSync(profile, { recursive: true, force: true }), 300);
}

// ---- a minimal DevTools protocol client
const ws = new WebSocket(wsUrl);
await new Promise((ok) => ws.addEventListener("open", ok));
let nextId = 1;
const calls = new Map(), listeners = [];
ws.addEventListener("message", (e) => {
    const m = JSON.parse(e.data);
    if (m.id && calls.has(m.id)) {
        const { ok, fail } = calls.get(m.id);
        calls.delete(m.id);
        if (m.error) fail(new Error(m.error.message));
        else ok(m.result);
    } else for (const l of listeners) l(m);
});
const send = (method, params = {}, sessionId) => new Promise((ok, fail) => {
    const id = nextId++;
    calls.set(id, { ok, fail });
    ws.send(JSON.stringify({ id, method, params, sessionId }));
});

async function openPage(url, { width = 1280, height = 800, mobile = false, dark = false } = {}) {
    const { targetId } = await send("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true });
    const page = {
        errors: [],
        call: (m, p) => send(m, p, sessionId),
        async eval(expr) {
            const r = await send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true }, sessionId);
            if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
            return r.result.value;
        },
        async waitFor(expr, ms = 20000) {
            const t0 = Date.now();
            for (;;) {
                const v = await page.eval(expr).catch(() => false);
                if (v) return v;
                if (Date.now() - t0 > ms) throw new Error("timed out waiting for " + expr);
                await new Promise((r) => setTimeout(r, 100));
            }
        },
        async shot(name) {
            if (!shots) return;
            const { data } = await send("Page.captureScreenshot", { format: "png" }, sessionId);
            writeFileSync(join(shots, name + ".png"), Buffer.from(data, "base64"));
        },
        close: () => send("Target.closeTarget", { targetId }),
    };
    listeners.push((m) => {
        if (m.sessionId !== sessionId) return;
        if (m.method === "Runtime.exceptionThrown") page.errors.push(m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text);
        if (m.method === "Runtime.consoleAPICalled" && m.params.type === "error") page.errors.push(m.params.args.map((a) => a.value ?? a.description).join(" "));
        if (m.method === "Log.entryAdded" && m.params.entry.level === "error" && !/favicon/.test(m.params.entry.url || "")) page.errors.push(m.params.entry.text + " " + (m.params.entry.url || ""));
    });
    await page.call("Runtime.enable");
    await page.call("Log.enable");
    await page.call("Page.enable");
    await page.call("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: mobile ? 2 : 1, mobile });
    await page.call("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: dark ? "dark" : "light" }] });
    if (url) await page.call("Page.navigate", { url });
    return page;
}

let pass = 0, fail = 0;
function check(cond, what, detail = "") {
    if (cond) pass++;
    else {
        fail++;
        console.log(`FAIL ${what}${detail ? "\n     " + String(detail).slice(0, 400) : ""}`);
    }
    return !!cond;
}
const statusOk = `document.getElementById("status").textContent.startsWith("✓")`;
async function typeInEditor(page, text) {
    // replace the editor's text the way typing does: through an input event
    await page.eval(`(() => { const t = document.getElementById("src"); t.value = ${JSON.stringify(text)}; t.dispatchEvent(new Event("input")); })()`);
}

try {
    // 1. first load: the default program compiles, the listing and the hex view fill in
    const page = await openPage(base);
    await page.waitFor(statusOk, 30000);
    check(await page.eval(`document.querySelectorAll("#asm .ins").length > 20`), "the listing shows instructions");
    check(await page.eval(`[...document.querySelectorAll("#asm .fnh")].some(e => e.textContent.startsWith("main:"))`), "the listing has main");
    check(await page.eval(`[...document.querySelectorAll("#asm .fnh")].some(e => e.textContent.startsWith("Point.dist2:"))`) ||
        await page.eval(`document.querySelectorAll("#asm .src").length > 3`), "the listing has the program's functions and source lines");
    check(await page.eval(`document.querySelector("#asm .src .ln") !== null`), "source lines head the instruction groups");
    check(await page.eval(`/ELF executable/.test(document.getElementById("diag").textContent)`), "diagnostics say what was built");
    check(!(await page.eval(`document.getElementById("download").disabled`)), "download is enabled");
    await page.shot("desktop-light-asm");

    // editor cursor on a source line highlights its instructions
    const line = await page.eval(`(() => {
        const lines = document.getElementById("src").value.split("\\n");
        const n = lines.findIndex(l => l.includes("sum += p.dist2()"));
        const t = document.getElementById("src"); t.focus();
        const pos = lines.slice(0, n).join("\\n").length + 6;
        t.setSelectionRange(pos, pos); t.dispatchEvent(new Event("keyup")); return n + 1; })()`);
    await page.waitFor(`document.querySelectorAll("#asm .linked").length > 0`, 5000).catch(() => {});
    check(await page.eval(`document.querySelectorAll("#asm .ins.linked").length > 0`), `cursor on line ${line} marks its instructions`);
    check(await page.eval(`document.querySelectorAll("#marks .ed-mark.linked").length === 1`), "the editor marks the linked line");
    // the highlighted text sits exactly under the textarea's text: same font, same line positions
    check(await page.eval(`(() => { const a = getComputedStyle(document.getElementById("src")), b = getComputedStyle(document.getElementById("hl"));
        return a.fontSize === b.fontSize && a.fontFamily === b.fontFamily && a.lineHeight === b.lineHeight; })()`), "editor text and highlighting have the same font");
    check(await page.eval(`(() => {
        const idx = document.getElementById("src").value.split("\\n").findIndex(r => r.includes("println"));
        const fn = [...document.querySelectorAll("#hl .bi")].find(e => e.textContent === "println").getBoundingClientRect();
        const g = document.querySelectorAll("#gutter div")[idx].getBoundingClientRect();
        return Math.abs(fn.top + fn.height / 2 - (g.top + g.height / 2)) < 2; })()`),
        "highlighted lines line up with the line numbers");
    const markTop = await page.eval(`document.querySelector("#marks .ed-mark.linked").style.top`);
    check(markTop === `${10 + (line - 1) * 20}px`, `the mark is on line ${line}`, markTop);
    check(await page.eval(`document.querySelector("#gutter .cur")?.textContent`) === String(line), `the gutter marks line ${line}`,
        await page.eval(`document.querySelector("#gutter .cur")?.textContent + " / selection " + document.getElementById("src").selectionStart`));

    await page.shot("desktop-light-cursor");
    // clicking an instruction selects its bytes in the executable view
    await page.eval(`document.querySelector("#asm .ins.linked").click()`);
    check(await page.eval(`document.querySelector("#asm .picked") !== null`), "an instruction can be picked");
    await page.eval(`document.querySelector('.tabs [data-tab="hex"]').click()`);
    await page.waitFor(`document.querySelectorAll("#hexrows .hr").length > 10`, 5000);
    check(await page.eval(`document.querySelectorAll("#hexrows i.sel").length > 0`), "the picked instruction's bytes are selected in the hex view");
    check(await page.eval(`[...document.querySelectorAll("#hexmap button .nm")].map(e => e.textContent).includes(".text")`), "the file layout lists .text");
    check(await page.eval(`[...document.querySelectorAll("#hexmap button .nm")].map(e => e.textContent).includes("ELF header")`), "the file layout lists the ELF header");
    await page.eval(`document.querySelector("#hexrows i.sel").dispatchEvent(new MouseEvent("mouseover", { bubbles: true }))`);
    check(await page.eval(`/\\.text/.test(document.getElementById("hexinfo").textContent)`), "pointing at a code byte names its section", await page.eval(`document.getElementById("hexinfo").textContent`));
    await page.shot("desktop-light-hex");
    // scrolling the virtual hex view renders further rows
    const firstRow = await page.eval(`document.querySelector("#hexrows .hr .o").textContent`);
    await page.eval(`(() => { const s = document.getElementById("hexscroll"); s.scrollTop = s.scrollHeight; s.dispatchEvent(new Event("scroll")); })()`);
    await page.waitFor(`document.querySelector("#hexrows .hr .o").textContent !== ${JSON.stringify(firstRow)}`, 3000).catch(() => {});
    check(await page.eval(`document.querySelector("#hexrows .hr .o").textContent`) !== firstRow, "the hex view scrolls");
    await page.eval(`document.querySelector('.tabs [data-tab="asm"]').click()`);

    // 2. an error: diagnostics with a clickable location, the line marked, download off
    await typeInEditor(page, "fn main() {\n    let x: i64 = nope;\n    println(x);\n}\n");
    await page.waitFor(`document.getElementById("status").textContent === "error"`, 10000);
    check(await page.eval(`/undefined name/.test(document.getElementById("diag").textContent)`), "the error message is shown", await page.eval(`document.getElementById("diag").textContent`));
    check(await page.eval(`document.querySelector("#diag .loc")?.dataset.line === "2"`), "the error location links to line 2");
    check(await page.eval(`document.querySelectorAll("#gutter .err").length === 1 && document.querySelectorAll("#gutter div")[1].className === "err"`), "the gutter marks line 2");
    check(await page.eval(`document.getElementById("download").disabled`), "download is disabled while the program has errors");
    await page.shot("desktop-light-error");

    // 3. fixed again, then macOS: a Mach-O
    await typeInEditor(page, "fn main() {\n    let x: i64 = 42;\n    println(x);\n}\n");
    await page.waitFor(statusOk, 10000);
    await page.eval(`document.querySelector('#target [data-target="macos"]').click()`);
    await page.waitFor(`/Mach-O/.test(document.getElementById("diag").textContent)`, 10000);
    await page.eval(`document.querySelector('.tabs [data-tab="hex"]').click()`);
    await page.waitFor(`[...document.querySelectorAll("#hexmap button .nm")].some(e => e.textContent === "__TEXT,__text")`, 5000);
    check(true, "macOS target gives a Mach-O with __TEXT,__text");
    await page.eval(`document.querySelector('.tabs [data-tab="asm"]').click()`);

    // 4. options: -g appears in the share link and survives a reload in a fresh tab
    await page.eval(`(() => { document.getElementById("opts").open = true; const b = document.querySelector('[data-opt="g"]'); b.checked = true; b.dispatchEvent(new Event("change", { bubbles: true })); })()`);
    await page.waitFor(statusOk, 10000);
    await page.eval(`document.getElementById("share").click()`);
    const hash = await page.waitFor(`location.hash.length > 3 && location.hash`, 5000);
    check(/^#z=[A-Za-z0-9_-]+&t=macos&o=g$/.test(hash), "the share link has the program, target and options", hash);
    const src1 = await page.eval(`document.getElementById("src").value`);
    const page2 = await openPage(base + hash);
    await page2.waitFor(statusOk, 30000);
    check((await page2.eval(`document.getElementById("src").value`)) === src1, "the shared link opens the same program");
    check(await page2.eval(`document.querySelector('#target [data-target="macos"]').getAttribute("aria-checked") === "true"`), "the shared link keeps the target");
    check(await page2.eval(`document.querySelector('[data-opt="g"]').checked`), "the shared link keeps -g");
    check(page2.errors.length === 0, "no errors in the console (shared page)", page2.errors.join("\n"));
    await page2.close();

    // 5. an example from the menu; tiny.mg switches --no-std on
    await page.eval(`(() => { const s = document.getElementById("example"); s.value = "tiny"; s.dispatchEvent(new Event("change")); })()`);
    await page.waitFor(statusOk, 10000);
    check(await page.eval(`document.querySelector('[data-opt="nostd"]').checked`), "examples/tiny.mg turns on --no-std");
    check(await page.eval(`document.getElementById("src").value.includes("No runtime at all")`), "the example is in the editor");
    await page.eval(`(() => { const s = document.getElementById("example"); s.value = "raytracer"; s.dispatchEvent(new Event("change")); })()`);
    await page.waitFor(`${statusOk} && document.getElementById("src").value.includes("ray tracer")`, 20000);
    check(await page.eval(`!document.querySelector('[data-opt="nostd"]').checked`), "other examples turn --no-std off");
    check(await page.eval(`document.querySelectorAll("#asm .ins").length > 500`), "the raytracer's listing is shown");
    await page.shot("desktop-light-raytracer");
    // library code toggle
    const before = await page.eval(`document.querySelectorAll("#asm .fnh").length`);
    await page.eval(`(() => { const b = document.getElementById("showlib"); b.checked = true; b.dispatchEvent(new Event("change")); })()`);
    check((await page.eval(`document.querySelectorAll("#asm .fnh").length`)) > before, "library code can be shown");
    check(page.errors.length === 0, "no errors in the console", page.errors.join("\n"));
    await page.close();

    // 6. dark theme and a phone-sized screen
    const dark = await openPage(base, { dark: true });
    await dark.waitFor(statusOk, 30000);
    check(await dark.eval(`getComputedStyle(document.body).backgroundColor !== "rgb(246, 247, 249)"`), "dark theme follows the system");
    await dark.shot("desktop-dark-asm");
    await dark.eval(`document.getElementById("theme").click()`);
    check(await dark.eval(`getComputedStyle(document.body).backgroundColor === "rgb(246, 247, 249)"`), "the theme button switches to light");
    await dark.close();

    const phone = await openPage(base, { width: 390, height: 844, mobile: true, dark: true });
    await phone.waitFor(statusOk, 30000);
    check(await phone.eval(`getComputedStyle(document.querySelector(".mtabs")).display !== "none"`), "phone layout shows the pane tabs");
    check(await phone.eval(`document.documentElement.scrollWidth <= window.innerWidth`), "no sideways scrolling on a phone", await phone.eval(`document.documentElement.scrollWidth + " > " + window.innerWidth`));
    await phone.shot("phone-dark-code");
    await phone.eval(`document.querySelector('.mtabs [data-pane="asm"]').click()`);
    check(await phone.eval(`getComputedStyle(document.getElementById("asm")).display !== "none" && getComputedStyle(document.querySelector(".editor-pane")).display === "none"`), "phone: the Assembly tab shows the listing");
    await phone.shot("phone-dark-asm");
    await phone.eval(`document.querySelector('.mtabs [data-pane="hex"]').click()`);
    await phone.waitFor(`document.querySelectorAll("#hexrows .hr").length > 5`, 5000);
    check(await phone.eval(`document.querySelector("#hexrows .hr .b").textContent.trim().split(/\\s+/).length === 8`), "phone: 8 bytes per hex row");
    check(await phone.eval(`document.getElementById("hexscroll").scrollWidth <= document.getElementById("hexscroll").clientWidth + 1`), "phone: hex rows fit the screen");
    await phone.shot("phone-dark-hex");
    check(phone.errors.length === 0, "no errors in the console (phone)", phone.errors.join("\n"));
    await phone.close();
} catch (e) {
    check(false, "browser test aborted", e.stack || e.message);
} finally {
    cleanup();
}
console.log(`browser (${chrome.replace(/^.*\/(chrome[^/]*\/)?/, "")}): ${pass} passed, ${fail} failed${shots ? `; screenshots in ${shots}` : ""}`);
process.exit(fail ? 1 : 0);
