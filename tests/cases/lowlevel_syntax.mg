// Every spelling of the low-level syntax, for the parsers that must agree on it (the compiler,
// mgfmt, mglsp): `union`, `packed`, `align(N)` in all its places, private ones, `asm` with and
// without operands, named and positional operands, constants, clobbers, `nomem`, alignof and
// offsetof with types that only parse as types. The words stay usable as ordinary names.

priv union Hidden { a: u8, b: u16 }
priv packed struct PHidden { a: u8, b: u32 }
priv align(8) var hidden_cell: u8;
align(32) packed union Both { a: u8; b: u64 }
struct Fields {
    a: u8,
    align(16) b: u8;
    align(2 * 2) c: u16,
}
union Generic[T] { value: T, raw: [sizeof(T)]u8 }
const ALIGN = 8;
align(ALIGN) var cell: i64;

// the words are not reserved
fn align(n: i64) i64 { return n + 1; }
var packed: i64 = 3;
var union_count: i64 = 4;

fn asm_names() i64 {
    var asm: i64 = 1; // a variable called asm
    asm = asm + 1;
    let union = 2;
    return asm + union;
}

fn twice(x: i64) i64 {
    var r: i64;
    asm x86_64 (out(reg) r, in(reg) x, nomem) {
        "lea {0}, [{1}+{1}]"
    }
    asm aarch64 (out(reg) r, in(reg) x, nomem) { "add {0}, {1}, {1}" }
    return r;
}

fn shifted(x: i64) i64 {
    var r: i64 = x;
    asm x86_64 (result = inout(reg) r, by = const ALIGN - 5) { "shl {result}, {by}" }
    asm aarch64 (result = inout(reg) r, by = const ALIGN - 5) { "lsl {result}, {result}, #{by}" }
    return r;
}

fn barrier() {
    asm x86_64 { "mfence" }
    asm aarch64 { "dmb ish" }
    asm x86_64 () { "nop" }
    asm aarch64 (clobber(memory, flags)) { "nop" }
}

fn main() {
    align(16) var local: [2]i64;
    align(8) let fixed: i64 = 5;
    local[0] = fixed;
    barrier();
    println(sizeof(Hidden), " ", sizeof(PHidden), " ", alignof(Both), " ", sizeof(Both));
    println(offsetof(Fields, b), " ", offsetof(Fields, c), " ", sizeof(Fields), " ", alignof([4]u16), " ", alignof(*u8));
    println(sizeof(Generic[i32]), " ", alignof(Generic[f64]), " ", offsetof(Generic[u16], raw));
    println(align(packed) + union_count, " ", asm_names(), " ", twice(21), " ", shifted(5), " ", local[0]);
    var g = Generic[i32] { value: -1 };
    println(g.raw[0], " ", g.raw[3]);
    hidden_cell = 1;
    cell = 2;
    println((&cell as u64) % 8 == 0);
}
