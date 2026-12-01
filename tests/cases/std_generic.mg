// std/vec's Vec[T], std/map's Map[K, V] and StrMap[V], std/sort's sort_slice[T].
import "std/vec";
import "std/map";
import "std/sort";

struct P { x: i64, y: f64 }
fn by_y(a: P, b: P) bool { return a.y < b.y; }
fn less_i(a: i64, b: i64) bool { return a < b; }
fn by_len(a: []u8, b: []u8) bool { return a.len < b.len; }

fn main() {
    var v: Vec[i64];
    for i in 0..10 { v.push((i * 7) % 10); }
    v.sort(less_i);
    for x in v.items() { print(x, " "); }
    println("| len ", v.len(), " pop ", v.pop(), " rm ", v.remove(0), " ", v.get(0), " last ", v.last());
    v.insert(0, 100);
    v.set(1, 200);
    println(v.swap_remove(0), " ", v.get(0), " ", v.len());
    v.clear();
    println(v.len(), " ", v.items().len);
    v.free();

    var ps = Vec[P].new();
    ps.push(P { x: 1, y: 3.5 });
    ps.push(P { x: 2, y: -1.0 });
    ps.insert(1, P { x: 3, y: 0.5 });
    ps.sort(by_y);
    for p in ps.items() { print(p.x, ":", p.y, " "); }
    ps.at(0).x = 99;
    println(ps.get(0).x);
    ps.free();

    // a stable sort: equal lengths keep their order
    var words = ["ccc", "a", "bb", "d", "ee", "f"];
    var ws: [6][]u8;
    for i in 0..6 { ws[i] = words[i][0..strlen(words[i])]; }
    sort_slice(&ws, by_len);
    for w in ws { print(w, " "); }
    println("");

    // Map against a plain array as the oracle, with removals
    var m: Map[i64, f64];
    var oracle: [512]f64;
    var present: [512]bool;
    var seed: u64 = 12345;
    for step in 0..5000 {
        seed = seed * 6364136223846793005 + 1442695040888963407;
        let k = ((seed >> 33) % 512) as i64;
        if (seed >> 20) % 3 == 0 {
            let had = m.remove(k);
            if had != present[k] { println("remove mismatch at ", step); }
            present[k] = false;
        } else {
            m.put(k, step as f64);
            oracle[k] = step as f64;
            present[k] = true;
        }
    }
    var n = 0;
    var bad = 0;
    for k in 0..512 {
        var found = false;
        let got = m.get(k, &found);
        if found != present[k] || (found && got != oracle[k]) { bad += 1; }
        if present[k] { n += 1; }
    }
    var it = 0;
    var key: i64;
    var seen = 0;
    while m.next(&it, &key, null) { seen += 1; }
    println(m.len() == n, " ", seen == n, " ", bad, " ", m.ptr(1000) == null, " ", m.get_or(1000, -1.0));
    *m.entry(1000) += 2.5;
    println(m.get_or(1000, 0.0), " ", m.has(1000));
    m.clear();
    println(m.len(), " ", m.has(1000));
    m.free();

    var sm: StrMap[i64];
    let text = ["a", "b", "a", "c", "a", "b"];
    for w in text { *sm.entry(w[0..strlen(w)]) += 1; }
    println(sm.get_or("a", 0), " ", sm.get_or("b", 0), " ", sm.get_or("z", 0), " ", sm.len(), " ", sm.remove("a"), " ",
            sm.len());
    var sit = 0;
    var sk: []u8;
    var sv: i64;
    var total = 0;
    while sm.next(&sit, &sk, &sv) { total += sv; }
    println(total, " ", sm.ptr("c") != null, " ", sm.has("a"));
    sm.free();

    var nested: StrMap[Vec[i64]];       // values of a generic type
    nested.entry("odd").push(1);
    nested.entry("odd").push(3);
    nested.entry("even").push(2);
    println(nested.ptr("odd").len(), " ", nested.ptr("even").get(0));
    var bools: Map[bool, u8];
    bools.put(true, 1);
    bools.put(false, 2);
    bools.put(true, 3);
    println(bools.len(), " ", bools.get_or(true, 0));
}
