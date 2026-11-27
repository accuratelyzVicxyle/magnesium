struct Ops {
    name: *u8,
    apply: fn(i64, i64) i64,
}

fn add(a: i64, b: i64) i64 { return a + b; }
fn mul(a: i64, b: i64) i64 { return a * b; }

var ops: [2]Ops = [Ops { name: "add", apply: add }, Ops { name: "mul", apply: mul }];
var slot: i64 = 5;
var slot_ptr: *i64 = &slot;

fn less_i32(a: *void, b: *void) bool {
    return *(a as *i32) < *(b as *i32);
}

// insertion sort over untyped memory, driven by a comparison callback
fn sort(base: *void, n: i64, size: i64, less: fn(*void, *void) bool) {
    let p = base as *u8;
    var tmp: [64]u8 = undefined;
    for i in 1..n {
        mem_copy(&tmp, p + i * size, size);
        var j = i;
        while j > 0 && less(&tmp, p + (j - 1) * size) {
            mem_copy(p + j * size, p + (j - 1) * size, size);
            j -= 1;
        }
        mem_copy(p + j * size, &tmp, size);
    }
}

fn swap(a: *i64, b: *i64) {
    let t = *a;
    *a = *b;
    *b = t;
}

fn fill(buf: *u8, n: i64, c: u8) {
    for i in 0..n { buf[i] = c; }
    buf[n] = 0;
}

fn apply_twice(f: fn(i64, i64) i64, x: i64) i64 {
    return f(f(x, x), x);
}

fn main(argc: i64, argv: **u8) i64 {
    var x = 1;
    var y = 2;
    swap(&x, &y);
    println(x, " ", y);

    // pointer arithmetic
    var arr: [5]i64 = [10, 20, 30, 40, 50];
    let p: *i64 = &arr;
    let q = p + 3;
    println(*q, " ", *(q - 1), " ", q - p);
    var w = p;
    w += 4;
    *w = 55;
    println(arr[4], " ", p[2]);
    let pa = &arr;
    pa[0] = 11;
    println(arr[0]);

    // pointer to pointer
    var pp = &w;
    **pp = 99;
    println(arr[4]);

    // raw bytes
    var buf: [16]u8 = undefined;
    fill(&buf, 5, 'z');
    println(&buf[0], " ", strlen(&buf));

    // heap, defer, void pointers
    let n = 8;
    let heap: *i32 = alloc(n * sizeof(i32));
    defer free(heap);
    for i in 0..n { heap[i] = ((i * 37) % 11) as i32; }
    sort(heap, n, sizeof(i32), less_i32);
    for i in 0..n { print(heap[i], " "); }
    println("");

    // function pointers
    var f: fn(i64, i64) i64 = add;
    print(apply_twice(f, 3), " ");
    f = mul;
    println(apply_twice(f, 3));
    for i in 0..2 { print(ops[i].name, "=", ops[i].apply(6, 7), " "); }
    println("");
    let none: fn(i64, i64) i64 = null;
    if none == null { println("null fn"); }

    // int <-> pointer casts, globals
    let addr = p as u64;
    let back = (addr + 8) as *i64;
    println(*back);
    *slot_ptr += 1;
    println(slot, " ", argc);
    return 0;
}
