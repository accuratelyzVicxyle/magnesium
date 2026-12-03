// volatile_load / volatile_store: one access of the pointed-to type each, of every scalar type,
// at aligned and unaligned addresses. (tests/check_volatile.sh checks in the optimized IR that
// none of them is removed, merged or moved out of a loop.)

var cell: i64;
var bytes: [48]u8;

fn store_twice(p: *i64) {
    volatile_store(p, 1);
    volatile_store(p, 2);
}

fn poll(p: *i64, n: i64) i64 {
    var seen: i64 = 0;
    for i in 0..n {
        seen += volatile_load(p);
    }
    return seen;
}

fn ignored_load(p: *u32) {
    volatile_load(p); // the result is not used, the load still happens
}

fn main() {
    store_twice(&cell);
    println("cell: ", cell);
    cell = 5;
    println("poll: ", poll(&cell, 10));
    ignored_load(&bytes[0] as *u32);

    volatile_store(&bytes[1], 0xab as u8);
    volatile_store(&bytes[3] as *u16, 0x1234 as u16);
    volatile_store(&bytes[5] as *u32, 0xdeadbeef as u32);
    volatile_store(&bytes[9] as *i64, -2);
    volatile_store(&bytes[17] as *f64, 2.5);
    volatile_store(&bytes[25] as *f32, -0.25 as f32);
    volatile_store(&bytes[29] as *bool, true);
    var x: i64 = 42;
    volatile_store(&bytes[30] as **i64, &x); // (unaligned pointer store)
    printf("{:x} {:x} {:x} {} {} {} {}\n", volatile_load(&bytes[1]), volatile_load(&bytes[3] as *u16),
           volatile_load(&bytes[5] as *u32), volatile_load(&bytes[9] as *i64), volatile_load(&bytes[17] as *f64),
           volatile_load(&bytes[25] as *f32), volatile_load(&bytes[29] as *bool));
    let back = volatile_load(&bytes[30] as **i64);
    println("through the stored pointer: ", *back);
    var small: i8 = -5;
    volatile_store(&small, volatile_load(&small) - 1);
    println("i8: ", volatile_load(&small));
}
