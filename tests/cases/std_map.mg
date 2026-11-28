// std/map: MapU64 and MapStr, checked against plain-array models, including
// colliding keys that wrap around the end of the table and heavy deletion.
import "std/map";
import "std/str";
import "std/rand";

// Keys whose home slot in a 16-slot table is 15, so their probe run wraps to slot 0.
fn colliding_u64(out: *u64, want: i64) {
    var k: u64 = 0;
    var n = 0;
    while n < want {
        if (map_mix64(k) as i64) & 15 == 15 {
            out[n] = k;
            n += 1;
        }
        k += 1;
    }
}

fn main() i64 {
    // ---- MapU64 basics and the empty map
    var m = MapU64.new();
    var found = true;
    println("empty: len ", m.len(), " get ", m.get(7, &found), " found ", found, " has ", m.has(7),
            " remove ", m.remove(7), " get_or ", m.get_or(7, 99));
    var it = 0;
    var k: u64 = 0;
    var val: u64 = 0;
    println("iterate empty: ", m.next(&it, &k, &val));
    m.clear();
    m.free();
    println("put new ", m.put(1, 100), " put again ", m.put(1, 101), " put zero key ", m.put(0, 5),
            " max key ", m.put(0xffffffffffffffff, 6));
    println("get ", m.get(1, &found), " ", found, " ", m.get(0, null), " ", m.get(0xffffffffffffffff, null), " len ", m.len());
    *m.entry(1) += 1;
    *m.entry(2) += 1;
    println("entry: ", m.get(1, null), " ", m.get(2, null), " len ", m.len());
    m.free();

    // ---- colliding keys wrapping around the end of a 16-slot table
    var ck: [12]u64;
    colliding_u64(&ck, 12);
    for i in 0..12 { m.put(ck[i], i as u64); }
    println("12 colliding keys: len ", m.len(), " cap ", m.cap);
    // remove from the front, the middle and the end of the run; the rest must stay reachable
    let order: [12]i64 = [0, 5, 11, 1, 6, 10, 2, 7, 9, 3, 8, 4];
    var all_ok = true;
    for r in 0..12 {
        if !m.remove(ck[order[r]]) { all_ok = false; }
        if m.remove(ck[order[r]]) { all_ok = false; }
        for q in r + 1..12 {
            var f = false;
            if m.get(ck[order[q]], &f) != order[q] as u64 || !f { all_ok = false; }
        }
        // put some back and take them out again: no tombstones pile up
        m.put(ck[order[r]], 1000);
        if m.get(ck[order[r]], null) != 1000 { all_ok = false; }
        m.remove(ck[order[r]]);
    }
    println("removal in collision run ok: ", all_ok, " len ", m.len(), " cap ", m.cap);
    m.free();

    // ---- many resizes, then a random workload against a presence-array model
    for i in 0..200000 { m.put((i * 2654435761) as u64, i as u64); }
    var ok = m.len() == 200000;
    for i in 0..200000 {
        if m.get((i * 2654435761) as u64, null) != i as u64 { ok = false; }
    }
    println("200000 keys: ok ", ok, " cap ", m.cap);
    for i in 0..200000 {
        if i % 3 != 0 { m.remove((i * 2654435761) as u64); }
    }
    ok = m.len() == 66667;
    for i in 0..200000 {
        if m.has((i * 2654435761) as u64) != (i % 3 == 0) { ok = false; }
    }
    println("after removing 2/3: ok ", ok, " len ", m.len());
    m.free();

    let universe = 5000;
    let present: *bool = alloc_zeroed(universe);
    let model: *u64 = alloc_zeroed(universe * 8);
    defer free(present);
    defer free(model);
    var rng = Rng.new(99);
    var count = 0;
    var agree = true;
    for step in 0..200000 {
        let key = rng.below(universe as u64) as i64;
        let op = rng.below(10);
        let mk = (key as u64) << 32; // low bits all zero: a poor key for a weak hash
        if op < 5 {
            let v = rng.next();
            if m.put(mk, v) == present[key] { agree = false; }
            if !present[key] { count += 1; }
            present[key] = true;
            model[key] = v;
        } else if op < 9 {
            if m.remove(mk) != present[key] { agree = false; }
            if present[key] { count -= 1; }
            present[key] = false;
        } else {
            var f = false;
            let got = m.get(mk, &f);
            if f != present[key] || (f && got != model[key]) { agree = false; }
        }
    }
    var seen = 0;
    var vsum: u64 = 0;
    var wsum: u64 = 0;
    it = 0;
    while m.next(&it, &k, &val) {
        seen += 1;
        let key = (k >> 32) as i64;
        if !present[key] || model[key] != val { agree = false; }
        vsum += val;
    }
    for i in 0..universe {
        if present[i] { wsum += model[i]; }
    }
    println("random workload agrees: ", agree, " len ", m.len(), " model ", count, " iterated ", seen,
            " sums equal ", vsum == wsum);
    m.clear();
    println("cleared: ", m.len(), " has ", m.has(0));
    m.free();

    // ---- MapStr
    var s = MapStr.new();
    println("str empty: ", s.len(), " ", s.has(""), " ", s.get("x", &found), " ", found, " ", s.remove("x"));
    var key: [32]u8;
    let kp: *u8 = &key;
    str_copy(kp, 32, "alpha");
    println("put ", s.put(kp, 1), " ", s.put("beta", 2), " ", s.put("", 3), " ", s.put("alpha", 10));
    str_copy(kp, 32, "changed"); // the map holds its own copy of "alpha"
    println("get ", s.get("alpha", &found), " ", found, " ", s.get("", null), " ", s.get_or("gamma", 77),
            " has changed ", s.has("changed"), " len ", s.len());
    *s.entry("beta") += 5;
    *s.entry_n("betamax", 4) += 1;
    println("beta ", s.get("beta", null), " get_n ", s.get_n("alphabet", 5, &found), " ", found);
    var names: [4]*u8;
    var vals: [4]u64;
    it = 0;
    var ks: *u8 = null;
    var nn = 0;
    while s.next(&it, &ks, &val) {
        names[nn] = ks;
        vals[nn] = val;
        nn += 1;
    }
    // print in a fixed order
    for want in 0..3 {
        let w: [3]*u8 = ["", "alpha", "beta"];
        for i in 0..nn {
            if str_eq(names[i], w[want]) { print("'", names[i], "'=", vals[i], " "); }
        }
    }
    println("(", nn, " entries)");
    println("remove ", s.remove("alpha"), " ", s.remove("alpha"), " len ", s.len());
    s.free();

    // many string keys, removal, re-insertion
    var buf: [32]u8;
    let bp: *u8 = &buf;
    for i in 0..50000 {
        str_fmt_i64(bp, i);
        s.put(bp, (i * 7) as u64);
    }
    ok = s.len() == 50000;
    for i in 0..50000 {
        str_fmt_i64(bp, i);
        if s.get(bp, null) != (i * 7) as u64 { ok = false; }
    }
    for i in 0..50000 {
        if i % 2 == 1 {
            str_fmt_i64(bp, i);
            if !s.remove(bp) { ok = false; }
        }
    }
    for i in 0..50000 {
        str_fmt_i64(bp, i);
        if s.has(bp) != (i % 2 == 0) { ok = false; }
    }
    println("50000 string keys: ok ", ok, " len ", s.len(), " cap ", s.cap);
    s.clear();
    println("cleared: ", s.len(), " has 0: ", s.has("0"));
    s.put("again", 1);
    println("reused: ", s.get("again", null), " ", s.len());
    s.free();
    return 0;
}
