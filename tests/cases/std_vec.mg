// std/vec: VecI64, Bytes and Vec (any element type), checked against a plain array model.
import "std/vec";
import "std/rand";

struct Item { key: i64, order: i64, name: [8]u8 }

fn item_less(a: *void, b: *void) bool { return (a as *Item).key < (b as *Item).key; }
fn i64_greater(a: *void, b: *void) bool { return *(a as *i64) > *(b as *i64); }

fn print_vec(v: *VecI64) {
    print("[");
    for i in 0..v.len() {
        if i > 0 { print(" "); }
        print(v.get(i));
    }
    println("] len ", v.len());
}

fn main() i64 {
    // ---- VecI64 basics
    var v = VecI64.new();
    println("empty: ", v.len(), " ", v.index_of(3));
    v.sort();
    v.clear();
    v.free();
    for i in 0..5 { v.push(i * 10); }
    print_vec(&v);
    v.insert(0, -1);
    v.insert(3, 15);
    v.insert(v.len(), 99);
    print_vec(&v);
    println("removed ", v.remove(0), " ", v.remove(2), " ", v.remove(v.len() - 1));
    print_vec(&v);
    v.set(1, 11);
    println("swap_remove ", v.swap_remove(0), " last ", v.last(), " index_of 11: ", v.index_of(11));
    print_vec(&v);
    println("pop ", v.pop(), " ", v.pop());
    print_vec(&v);
    v.clear();
    print_vec(&v);

    // ---- growth across many resizes
    for i in 0..100000 { v.push(i * 3); }
    var ok = v.len() == 100000;
    for i in 0..100000 {
        if v.get(i) != i * 3 { ok = false; }
    }
    println("100000 pushes ok: ", ok, ", cap ", v.cap);
    var popped = 0;
    while v.len() > 0 { popped += v.pop(); }
    println("popped sum ", popped);
    v.free();

    // ---- random workload against a plain array model
    var rng = Rng.new(2024);
    let model: *i64 = alloc(20000 * sizeof(i64));
    defer free(model);
    var n = 0;
    var agree = true;
    for step in 0..30000 {
        let op = rng.below(10);
        if (op < 4 || n == 0) && n < 20000 {
            let x = rng.below(1000) as i64;
            v.push(x);
            model[n] = x;
            n += 1;
        } else if op < 6 && n < 20000 {
            let at = rng.below((n + 1) as u64) as i64;
            let x = rng.below(1000) as i64;
            v.insert(at, x);
            var j = n;
            while j > at { model[j] = model[j - 1]; j -= 1; }
            model[at] = x;
            n += 1;
        } else if op < 8 {
            let at = rng.below(n as u64) as i64;
            let got = v.remove(at);
            if got != model[at] { agree = false; }
            for j in at..n - 1 { model[j] = model[j + 1]; }
            n -= 1;
        } else if op < 9 {
            let at = rng.below(n as u64) as i64;
            if v.swap_remove(at) != model[at] { agree = false; }
            model[at] = model[n - 1];
            n -= 1;
        } else {
            let at = rng.below(n as u64) as i64;
            v.set(at, step);
            model[at] = step;
        }
    }
    if v.len() != n { agree = false; }
    for i in 0..n {
        if v.get(i) != model[i] { agree = false; }
    }
    println("random workload agrees: ", agree, ", final length ", n);
    v.sort();
    var sorted = true;
    for i in 1..v.len() {
        if v.get(i - 1) > v.get(i) { sorted = false; }
    }
    println("sorted: ", sorted);
    v.free();
    println("after free: ", v.len(), " ", v.cap);

    // ---- Bytes
    var b = Bytes.new();
    println("bytes empty: ", b.len());
    b.append_str("hello");
    b.push(' ');
    b.append("worldwide", 5);
    print_bytes(b.data, b.len());
    println(" ", b.len(), " ", b.get(4), " ", b.pop());
    b.set(0, 'J');
    b.resize(12);
    println(b.len(), " zero tail: ", b.get(10), " ", b.get(11));
    b.resize(3);
    print_bytes(b.data, b.len());
    println("");
    b.clear();
    for i in 0..300000 { b.push((i % 251) as u8); }
    var bsum = 0;
    for i in 0..b.len() { bsum += b.get(i) as i64; }
    println("bytes grown ", b.len(), " sum ", bsum);
    var tl = 0;
    let owned = b.take(&tl);
    println("taken ", tl, " last ", owned[tl - 1], " nul ", owned[tl], " left ", b.len());
    free(owned);
    let e = b.take(null);
    println("take of empty: ", strlen(e));
    free(e);
    b.free();

    // ---- Vec of structs
    var items = Vec.new(sizeof(Item));
    println("vec empty: ", items.len(), " pop: ", items.pop(null));
    let keys: [10]i64 = [5, 3, 9, 3, 1, 5, 7, 3, 9, 0];
    for i in 0..10 {
        var it = Item { key: keys[i], order: i };
        it.name[0] = 'a' + i as u8;
        items.push(&it);
    }
    var extra = Item { key: 4, order: 100 };
    extra.name[0] = 'X';
    items.insert(2, &extra);
    var gone: Item;
    items.remove(0, &gone);
    println("removed key ", gone.key, " order ", gone.order);
    (items.at(0) as *Item).key += 1;
    items.sort(item_less);
    for i in 0..items.len() {
        let p = items.at(i) as *Item;
        print(p.key, ":", p.order, ":");
        print_char(p.name[0]);
        print(" ");
    }
    println("");
    var last: Item;
    println("pop ", items.pop(&last), " ", last.key, " len ", items.len());
    items.set(0, &last);
    println("set: ", (vec_at(&items, 0) as *Item).key);
    items.free();

    // Vec of i64 with a custom order, many elements: merge sort is O(n log n) and stable
    var w = Vec.new(sizeof(i64));
    for i in 0..50000 {
        let x = rng.below(100000) as i64;
        vec_push(&w, &x);
    }
    w.sort(i64_greater);
    var desc = true;
    for i in 1..w.len() {
        if *(w.at(i - 1) as *i64) < *(w.at(i) as *i64) { desc = false; }
    }
    println("50000 sorted descending: ", desc);
    w.clear();
    w.sort(i64_greater);
    w.free();

    // out-of-range access panics
    var small = VecI64.new();
    small.push(1);
    println(small.get(1));
    return 0;
}
