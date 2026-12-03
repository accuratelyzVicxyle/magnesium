// The optimizer must treat asm blocks as barriers: memory an asm block may write is not
// forwarded across it, stores it may read are not removed, loads are not hoisted out of loops
// it is in, blocks are never merged, moved or dropped (even `nomem` ones with unused results).

var g: i64;
var arr: [64]i32;

fn set_through(p: *i64, v: i64) {
    asm x86_64 (in(reg) p, in(reg) v) { "mov [{p}], {v}" }
    asm aarch64 (in(reg) p, in(reg) v) { "str {v}, [{p}]" }
}

fn read_through(p: *i64) i64 {
    var v: i64;
    asm x86_64 (in(reg) p, out(reg) v) { "mov {v}, [{p}]" }
    asm aarch64 (in(reg) p, out(reg) v) { "ldr {v}, [{p}]" }
    return v;
}

fn bump_global() {
    let p = &g;
    asm x86_64 (in(reg) p) { "add qword [{p}], 1" }
    asm aarch64 (in(reg) p, clobber(x16)) {
        "ldr x16, [{p}]"
        "add x16, x16, #1"
        "str x16, [{p}]"
    }
}

// counts its own executions in a register: `nomem` blocks are still never dropped or merged
fn count_nomem(n: i64) i64 {
    var c: i64 = 0;
    for i in 0..n {
        asm x86_64 (inout(reg) c, nomem) { "add {c}, 1" }
        asm aarch64 (inout(reg) c, nomem) { "add {c}, {c}, #1" }
    }
    return c;
}

fn main() {
    // forwarding: the value stored before the block is not the value after it
    var x: i64 = 5;
    set_through(&x, 7);
    println("after the asm store: ", x);
    // dead stores: the block reads the first store before the second one overwrites it
    var y: i64 = 1;
    let seen = read_through(&y);
    y = 2;
    println("asm read ", seen, ", now ", y);
    // loops: a load of g is not invariant when the loop contains a block that writes memory
    g = 10;
    var sum: i64 = 0;
    for i in 0..5 {
        sum += g;
        bump_global();
    }
    println("sum of g: ", sum, " g: ", g);
    // the same block twice reads the time twice; nomem blocks run every iteration
    println("nomem count: ", count_nomem(1000));
    // a vectorizable loop next to blocks
    for i in 0..64 { arr[i] = i as i32; }
    var total: i64 = 0;
    bump_global();
    for i in 0..64 { total += arr[i] as i64; }
    bump_global();
    println("vector sum: ", total, " g: ", g);
    // an asm block in a loop that also stores to the array: the loop must stay scalar and exact
    for i in 0..64 {
        arr[i] = arr[i] * 2;
        set_through(&g, i as i64);
    }
    var total2: i64 = 0;
    for i in 0..64 { total2 += arr[i] as i64; }
    println("after doubling: ", total2, " g: ", g);
}
