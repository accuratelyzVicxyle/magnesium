// Magnesium playground - compiles in a worker so typing never waits for the compiler.
//   in:  { id, source, options: { target, debug, strip, unchecked } }
//   out: { id, result } (see compiler.js) or { id, error }
import { Compiler } from "./compiler.js";
import { STD_FILES } from "./std.js";

const ready = Compiler.load(new URL("./magnesium.wasm", import.meta.url));

self.onmessage = async (e) => {
    const { id, source, options } = e.data;
    try {
        const mg = await ready;
        const result = mg.compile(source, { ...options, files: STD_FILES });
        self.postMessage({ id, result }, result.exe ? [result.exe.buffer] : []);
    } catch (err) {
        self.postMessage({ id, error: String(err && err.message ? err.message : err) });
    }
};
