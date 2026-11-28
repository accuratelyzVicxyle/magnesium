// Optimizer stress test: reuse of loaded/stored values, aliasing, loads moved out of loops.
// Every result is compared with the C reference in tests/ref/opt_memory.c.

struct Rec { a: i64, b: i32, c: u8, d: u16, e: i64 }
struct Node { next: *Node, val: i64 }

var recs: [8]Rec;
var words: [16]i64;
var bytes: [32]u8;
var counter: i64;
var gptr: *i64;

fn show(name: *u8, v: i64) { println(name, " ", v); }

// --- two pointers that may or may not be the same object
fn two_ptrs(p: *Rec, q: *Rec) i64 {
    p.a = 10;
    q.a = 20;          // overwrites p.a when p == q
    let x = p.a;
    q.e = 7;
    p.e = p.e + x;     // reads q.e's store when p == q
    return p.a * 1000 + q.e;
}

// --- fields of different elements of one array never overlap, same element does
fn fields(i: i64, j: i64) i64 {
    let p = &recs[i];
    let q = &recs[j];
    p.a = 1;
    q.e = 2;
    p.a += q.e;        // p.a is still 1 here
    q.a = 50;          // ... but this one hits p.a when i == j
    return p.a + q.e * 100;
}

// --- a store through a narrower or shifted view of the same bytes
fn views(k: i64) i64 {
    words[k] = 0x1122334455667788;
    let b: *u8 = (&words[k]) as *u8;
    b[2] = 0xAA;                       // partial overwrite
    let lo = words[k];
    let h: *i32 = (&words[k]) as *i32;
    h[1] = -2;                         // upper half
    let w16: *u16 = (&words[k]) as *u16;
    let mid = w16[1] as i64;           // bytes 2..3
    return (lo >> 8) + words[k] + mid;
}

// --- narrow stores read back with every signedness
fn narrow(v: i64) i64 {
    var acc = 0;
    bytes[0] = v as u8;
    acc += bytes[0] as i64;
    let sb: *i8 = (&bytes[0]) as *i8;
    acc = acc * 3 + (sb[0] as i64);
    let r = &recs[1];
    r.d = v as u16;
    acc = acc * 3 + (r.d as i64);
    r.b = v as i32;
    acc = acc * 3 + (r.b as i64);
    let ub: *u32 = (&r.b) as *u32;
    acc = acc * 3 + (ub[0] as i64);
    r.c = (v >> 3) as u8;
    r.c += 200;                        // wraps in 8 bits
    acc = acc * 3 + (r.c as i64);
    return acc;
}

// --- a call between store and load can change globals and anything a pointer reaches
fn bump() { counter += 1; words[3] += 5; }
fn poke(p: *i64) { *p = *p * 2 + 1; }

fn across_calls() i64 {
    counter = 4;
    words[3] = 100;
    let a = counter;
    bump();
    let b = counter;                   // must be reloaded
    var local = 9;
    poke(&local);                      // local lives in memory and changes
    let c = local;
    gptr = &words[3];
    poke(gptr);
    return a * 1000000 + b * 10000 + c * 100 + words[3];
}

// --- loads that look loop-invariant
fn loop_invariant(p: *Rec, q: *Rec, n: i64) i64 {
    var s = 0;
    for i in 0..n {
        s += p.a;                      // changes when q == p
        q.a += 1;
        s += p.e;                      // really invariant
    }
    return s;
}

fn guarded(p: *Rec, n: i64) i64 {      // p may be null: the load must stay behind the test
    var s = 0;
    for i in 0..n {
        if p != null { s += p.a; }
        s += i;
    }
    return s;
}

fn zero_trip(p: *Rec, n: i64) i64 {    // with n == 0 nothing may be read through p
    var s = 5;
    var i = 0;
    while i < n {
        s += p.e;
        i += 1;
    }
    return s;
}

// --- a load whose result replaces its own address
fn chase(head: *Node) i64 {
    var p = head;
    var s = 0;
    while p != null {
        s = s * 2 + p.val;
        p = p.next;
    }
    return s;
}

// --- copies of whole objects and block operations between a store and a load
fn copies() i64 {
    recs[2] = Rec { a: 1, b: 2, c: 3, d: 4, e: 5 };
    let x = recs[2].a;
    recs[3] = recs[2];
    recs[3].a = 77;
    recs[2] = recs[3];                 // recs[2].a is 77 now
    var arr: [4]i64 = [1, 2, 3, 4];
    let first = arr[0];
    mem_copy(&arr[0], &arr[2], 16);    // arr = 3, 4, 3, 4
    let second = arr[0];
    mem_fill(&arr[1], 1, 8);           // arr[1] = 0x0101010101010101
    return x + recs[2].a * 10 + first * 1000 + second * 10000 + (arr[1] & 0xff) * 100000;
}

// --- read-modify-write of memory at every width, with wrap-around
fn rmw(k: i64, v: i64) i64 {
    bytes[k] = 250;
    bytes[k] += v as u8;
    bytes[k + 1] -= 3;
    bytes[k] ^= 0x0f;
    let r = &recs[k];
    r.d = 65530;
    r.d += v as u16;
    r.b = 2147483647;
    r.b += v as i32;
    r.a = 5;
    r.a -= v;
    r.a |= 0x100;
    r.e &= 0xff00;
    words[k] += words[k + 1];
    words[k] -= 1000000;
    return (bytes[k] as i64) + (bytes[k + 1] as i64) * 256 + (r.d as i64) * 65536 + (r.b as i64) + r.a * 3 + r.e + words[k];
}

// --- comparing narrow values in memory with constants at the edges of their range
fn edges() i64 {
    var acc = 0;
    let sb: *i8 = (&bytes[8]) as *i8;
    let r = &recs[5];
    for round in 0..4 {
        bytes[8] = (round * 85) as u8;         // 0, 85, 170, 255
        r.d = (round * 21845) as u16;          // 0, 21845, 43690, 65535
        r.b = (round as i32) * 1431655765 - 2147483647;
        if bytes[8] == 255 { acc += 1; }
        if bytes[8] > 127 { acc += 2; }
        if bytes[8] < 86 { acc += 4; }
        if sb[0] < 0 { acc += 8; }
        if sb[0] == -1 { acc += 16; }
        if sb[0] >= 85 { acc += 32; }
        if r.d >= 43690 { acc += 64; }
        if r.d != 65535 { acc += 128; }
        if r.b < 0 { acc += 256; }
        if r.b > 1000000000 { acc += 512; }
        if r.b == -2147483647 { acc += 1024; }
        if bytes[8] & 0x80 != 0 { acc += 2048; }
        if r.d & 0x8001 == 0 { acc += 4096; }
        acc = acc * 3;
    }
    return acc;
}

fn main() {
    for i in 0..8 { recs[i] = Rec { a: i * 3, b: (i * 7) as i32, c: i as u8, d: (i * 100) as u16, e: i * 11 }; }
    for i in 0..16 { words[i] = i * 1000 + 1; }
    for i in 0..32 { bytes[i] = (i * 9) as u8; }

    show("two_ptrs same", two_ptrs(&recs[1], &recs[1]));
    show("two_ptrs diff", two_ptrs(&recs[1], &recs[2]));
    show("fields same", fields(4, 4));
    show("fields diff", fields(4, 6));
    show("views", views(5));
    show("narrow", narrow(0x12345));
    show("narrow neg", narrow(-3));
    show("across_calls", across_calls());
    recs[6].a = 3;
    recs[6].e = 4;
    show("loop same", loop_invariant(&recs[6], &recs[6], 5));
    recs[6].a = 3;
    show("loop diff", loop_invariant(&recs[6], &recs[7], 5));
    show("guarded null", guarded(null, 6));
    show("guarded", guarded(&recs[6], 6));
    show("zero_trip", zero_trip(null, 0));
    show("zero_trip 3", zero_trip(&recs[6], 3));
    var n3 = Node { next: null, val: 3 };
    var n2 = Node { next: &n3, val: 2 };
    var n1 = Node { next: &n2, val: 1 };
    show("chase", chase(&n1));
    show("chase null", chase(null));
    show("copies", copies());
    show("rmw", rmw(2, 9));
    show("rmw neg", rmw(3, -70000));
    show("edges", edges());
    show("counter", counter);
}
