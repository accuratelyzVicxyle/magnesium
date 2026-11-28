// A check that passed says nothing once the index variable has changed.
struct Counter { hits: [4]i64, slots: []i64 }

fn main() i64 {
    var c: Counter;
    c.slots = c.hits[..];
    var i = 1;
    c.hits[i] += 1;
    c.hits[i] += 1;
    println(c.hits[i], " ", c.slots[i]);
    if c.hits[i] == 2 { i += 2; }
    c.hits[i] = 5;
    println(c.hits[i], " ", c.slots[i]);
    i += 1;
    println("now i = ", i);
    println(c.slots[i]);
    println("not reached");
    return 0;
}
