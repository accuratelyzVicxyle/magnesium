// Hashing: byte-wise FNV-1a and a 64-bit mixer driving an open-addressing hash table.
const CAP = 262144; // slots, a power of two
const KEYS = 150_000;
const LOOKUPS = 6_000_000;

struct Table {
    keys: *u64, // 0 = empty slot
    vals: *i64,
    mask: u64,
    len: i64,
}

fn fnv1a(p: *u8, n: i64) u64 {
    var h: u64 = 14695981039346656037;
    for i in 0..n { h = (h ^ (p[i] as u64)) * 1099511628211; }
    return h;
}

fn mix64(x: u64) u64 {
    var h = x;
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    h *= 0xc4ceb9fe1a85ec53;
    h ^= h >> 33;
    return h;
}

fn hash_key(key: u64, bytewise: bool) u64 {
    if bytewise {
        var k = key;
        return fnv1a(&k as *u8, 8);
    }
    return mix64(key);
}

fn Table.put(self: *Table, key: u64, val: i64, bytewise: bool) {
    var i = hash_key(key, bytewise) & self.mask;
    while self.keys[i] != 0 {
        if self.keys[i] == key {
            self.vals[i] += val;
            return;
        }
        i = (i + 1) & self.mask;
    }
    self.keys[i] = key;
    self.vals[i] = val;
    self.len += 1;
}

fn Table.get(self: *Table, key: u64, bytewise: bool) i64 {
    var i = hash_key(key, bytewise) & self.mask;
    while self.keys[i] != 0 {
        if self.keys[i] == key { return self.vals[i]; }
        i = (i + 1) & self.mask;
    }
    return -1;
}

fn next_key(state: *u64) u64 {
    var x = *state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    return (x >> 20) | 1;
}

fn run(bytewise: bool) i64 {
    var t: Table;
    t.keys = alloc_zeroed(CAP * 8);
    t.vals = alloc_zeroed(CAP * 8);
    t.mask = CAP - 1;
    var rng: u64 = 88172645463325252;
    for i in 0..KEYS { t.put(next_key(&rng) % 400_000 + 1, i, bytewise); }
    var sum = 0;
    var hits = 0;
    rng = 1234567;
    for i in 0..LOOKUPS {
        let v = t.get(next_key(&rng) % 800_000 + 1, bytewise);
        if v >= 0 {
            hits += 1;
            sum += v & 0xffff;
        }
    }
    let len = t.len;
    free(t.keys);
    free(t.vals);
    return sum + hits * 1000 + len;
}

fn main() {
    println(run(true));
    println(run(false));
}
