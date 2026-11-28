// std/map - hash maps with open addressing.
//
//   MapU64  u64 keys -> u64 values
//   MapStr  C-string keys (copied into the map on insert) -> u64 values
//
// Both use linear probing in a power-of-two table that doubles when it is 3/4 full.
// Removal uses backward-shift deletion, so there are no tombstones and lookups stay
// fast however many keys come and go. A zero value (`var m: MapU64;` or
// `MapU64.new()`) is an empty map that allocates on first insert; `free` releases it.
//
// Iterate with an index that starts at 0:
//     var it = 0; var k: u64; var v: u64;
//     while m.next(&it, &k, &v) { ... }
// Do not add or remove keys while iterating (changing values through `entry` is fine).
// The order is unspecified.

const MAP_MIN_CAP = 16;

// Spread the bits of a 64-bit key (MurmurHash3's finalizer).
fn map_mix64(key: u64) u64 {
    var k = key;
    k ^= k >> 33;
    k *= 0xff51afd7ed558ccd;
    k ^= k >> 33;
    k *= 0xc4ceb9fe1a85ec53;
    k ^= k >> 33;
    return k;
}

// FNV-1a over `n` bytes, then mixed: the hash MapStr uses for its keys.
fn map_hash_bytes(p: *u8, n: i64) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..n {
        h ^= p[i] as u64;
        h *= 0x100000001b3;
    }
    return map_mix64(h);
}

// True if slot `home` is cyclically within (gap, j]: an entry there may not move to `gap`.
fn map_in_range(gap: i64, home: i64, j: i64) bool {
    if gap <= j { return gap < home && home <= j; }
    return gap < home || home <= j;
}

// ---------------------------------------------------------------- MapU64

struct MapU64 { keys: *u64, vals: *u64, used: *u8, cap: i64, count: i64 }

// An empty map.
fn MapU64.new() MapU64 { return MapU64 { }; }

// Number of keys.
fn MapU64.len(self: *MapU64) i64 { return self.count; }

// Slot holding `key`, or -1.
fn MapU64.find(self: *MapU64, key: u64) i64 {
    if self.cap == 0 { return -1; }
    let mask = self.cap - 1;
    var i = (map_mix64(key) as i64) & mask;
    while self.used[i] != 0 {
        if self.keys[i] == key { return i; }
        i = (i + 1) & mask;
    }
    return -1;
}

// Move every entry into a new table of `cap` slots (internal).
fn MapU64.resize(self: *MapU64, cap: i64) {
    let ok = self.keys;
    let ov = self.vals;
    let ou = self.used;
    let ocap = self.cap;
    self.keys = alloc(cap * sizeof(u64));
    self.vals = alloc(cap * sizeof(u64));
    self.used = alloc_zeroed(cap);
    self.cap = cap;
    let mask = cap - 1;
    for j in 0..ocap {
        if ou[j] != 0 {
            var i = (map_mix64(ok[j]) as i64) & mask;
            while self.used[i] != 0 { i = (i + 1) & mask; }
            self.used[i] = 1;
            self.keys[i] = ok[j];
            self.vals[i] = ov[j];
        }
    }
    free(ok);
    free(ov);
    free(ou);
}

// Pointer to the value for `key`, inserting the key with value 0 if absent.
// Valid until the next insertion: `*m.entry(k) += 1;` counts occurrences.
fn MapU64.entry(self: *MapU64, key: u64) *u64 {
    if (self.count + 1) * 4 > self.cap * 3 {
        var c = self.cap * 2;
        if c < MAP_MIN_CAP { c = MAP_MIN_CAP; }
        self.resize(c);
    }
    let mask = self.cap - 1;
    var i = (map_mix64(key) as i64) & mask;
    while self.used[i] != 0 {
        if self.keys[i] == key { return &self.vals[i]; }
        i = (i + 1) & mask;
    }
    self.used[i] = 1;
    self.keys[i] = key;
    self.vals[i] = 0;
    self.count += 1;
    return &self.vals[i];
}

// Set the value for `key`. True if the key is new, false if an old value was replaced.
fn MapU64.put(self: *MapU64, key: u64, val: u64) bool {
    let before = self.count;
    *self.entry(key) = val;
    return self.count != before;
}

// The value for `key`, or 0 if absent; `*found` (if not null) says whether it was there.
fn MapU64.get(self: *MapU64, key: u64, found: *bool) u64 {
    let i = self.find(key);
    if found != null { *found = i >= 0; }
    if i < 0 { return 0; }
    return self.vals[i];
}

// The value for `key`, or `default` if absent.
fn MapU64.get_or(self: *MapU64, key: u64, default: u64) u64 {
    let i = self.find(key);
    if i < 0 { return default; }
    return self.vals[i];
}

// True if `key` is in the map.
fn MapU64.has(self: *MapU64, key: u64) bool { return self.find(key) >= 0; }

// Remove `key`. True if it was there.
fn MapU64.remove(self: *MapU64, key: u64) bool {
    var gap = self.find(key);
    if gap < 0 { return false; }
    let mask = self.cap - 1;
    var j = gap;
    loop {
        j = (j + 1) & mask;
        if self.used[j] == 0 { break; }
        let home = (map_mix64(self.keys[j]) as i64) & mask;
        if map_in_range(gap, home, j) { continue; }
        self.keys[gap] = self.keys[j];
        self.vals[gap] = self.vals[j];
        gap = j;
    }
    self.used[gap] = 0;
    self.count -= 1;
    return true;
}

// Advance the iterator `*it` (start it at 0) to the next entry and store it in
// `*key` and `*val` (either may be null). False when there are no more.
fn MapU64.next(self: *MapU64, it: *i64, key: *u64, val: *u64) bool {
    var i = *it;
    while i < self.cap {
        if self.used[i] != 0 {
            if key != null { *key = self.keys[i]; }
            if val != null { *val = self.vals[i]; }
            *it = i + 1;
            return true;
        }
        i += 1;
    }
    *it = i;
    return false;
}

// Remove every key, keeping the memory.
fn MapU64.clear(self: *MapU64) {
    if self.cap > 0 { mem_fill(self.used, 0, self.cap); }
    self.count = 0;
}

// Release the memory; the map is empty and reusable afterwards.
fn MapU64.free(self: *MapU64) {
    free(self.keys);
    free(self.vals);
    free(self.used);
    self.keys = null;
    self.vals = null;
    self.used = null;
    self.cap = 0;
    self.count = 0;
}

// ---------------------------------------------------------------- MapStr

struct MapStr { keys: **u8, hashes: *u64, vals: *u64, cap: i64, count: i64 }

// An empty map.
fn MapStr.new() MapStr { return MapStr { }; }

// Number of keys.
fn MapStr.len(self: *MapStr) i64 { return self.count; }

// Slot holding the `n`-byte key at `p` (whose hash is `h`), or -1.
fn MapStr.find_n(self: *MapStr, p: *u8, n: i64, h: u64) i64 {
    if self.cap == 0 { return -1; }
    let mask = self.cap - 1;
    var i = (h as i64) & mask;
    while self.keys[i] != null {
        if self.hashes[i] == h {
            let k = self.keys[i];
            if mem_eq(k, p, n) && k[n] == 0 { return i; }
        }
        i = (i + 1) & mask;
    }
    return -1;
}

// Slot holding `key`, or -1.
fn MapStr.find(self: *MapStr, key: *u8) i64 {
    let n = strlen(key);
    return self.find_n(key, n, map_hash_bytes(key, n));
}

// Move every entry into a new table of `cap` slots (internal).
fn MapStr.resize(self: *MapStr, cap: i64) {
    let ok = self.keys;
    let oh = self.hashes;
    let ov = self.vals;
    let ocap = self.cap;
    self.keys = alloc_zeroed(cap * sizeof(*u8));
    self.hashes = alloc(cap * sizeof(u64));
    self.vals = alloc(cap * sizeof(u64));
    self.cap = cap;
    let mask = cap - 1;
    for j in 0..ocap {
        if ok[j] != null {
            var i = (oh[j] as i64) & mask;
            while self.keys[i] != null { i = (i + 1) & mask; }
            self.keys[i] = ok[j];
            self.hashes[i] = oh[j];
            self.vals[i] = ov[j];
        }
    }
    free(ok);
    free(oh);
    free(ov);
}

// Like `entry`, but the key is the `n` bytes at `p` (need not be NUL-terminated).
fn MapStr.entry_n(self: *MapStr, p: *u8, n: i64) *u64 {
    if (self.count + 1) * 4 > self.cap * 3 {
        var c = self.cap * 2;
        if c < MAP_MIN_CAP { c = MAP_MIN_CAP; }
        self.resize(c);
    }
    let h = map_hash_bytes(p, n);
    let mask = self.cap - 1;
    var i = (h as i64) & mask;
    while self.keys[i] != null {
        if self.hashes[i] == h {
            let k = self.keys[i];
            if mem_eq(k, p, n) && k[n] == 0 { return &self.vals[i]; }
        }
        i = (i + 1) & mask;
    }
    let copy: *u8 = alloc(n + 1);
    mem_copy(copy, p, n);
    copy[n] = 0;
    self.keys[i] = copy;
    self.hashes[i] = h;
    self.vals[i] = 0;
    self.count += 1;
    return &self.vals[i];
}

// Pointer to the value for `key`, inserting a copy of the key with value 0 if absent.
// Valid until the next insertion: `*m.entry(word) += 1;` counts occurrences.
fn MapStr.entry(self: *MapStr, key: *u8) *u64 { return self.entry_n(key, strlen(key)); }

// Set the value for `key` (copied if new). True if the key is new.
fn MapStr.put(self: *MapStr, key: *u8, val: u64) bool {
    let before = self.count;
    *self.entry(key) = val;
    return self.count != before;
}

// The value for `key`, or 0 if absent; `*found` (if not null) says whether it was there.
fn MapStr.get(self: *MapStr, key: *u8, found: *bool) u64 {
    let i = self.find(key);
    if found != null { *found = i >= 0; }
    if i < 0 { return 0; }
    return self.vals[i];
}

// Like `get`, but the key is the `n` bytes at `p`.
fn MapStr.get_n(self: *MapStr, p: *u8, n: i64, found: *bool) u64 {
    let i = self.find_n(p, n, map_hash_bytes(p, n));
    if found != null { *found = i >= 0; }
    if i < 0 { return 0; }
    return self.vals[i];
}

// The value for `key`, or `default` if absent.
fn MapStr.get_or(self: *MapStr, key: *u8, default: u64) u64 {
    let i = self.find(key);
    if i < 0 { return default; }
    return self.vals[i];
}

// True if `key` is in the map.
fn MapStr.has(self: *MapStr, key: *u8) bool { return self.find(key) >= 0; }

// Remove `key` and free the map's copy of it. True if it was there.
fn MapStr.remove(self: *MapStr, key: *u8) bool {
    var gap = self.find(key);
    if gap < 0 { return false; }
    free(self.keys[gap]);
    let mask = self.cap - 1;
    var j = gap;
    loop {
        j = (j + 1) & mask;
        if self.keys[j] == null { break; }
        let home = (self.hashes[j] as i64) & mask;
        if map_in_range(gap, home, j) { continue; }
        self.keys[gap] = self.keys[j];
        self.hashes[gap] = self.hashes[j];
        self.vals[gap] = self.vals[j];
        gap = j;
    }
    self.keys[gap] = null;
    self.count -= 1;
    return true;
}

// Advance the iterator `*it` (start it at 0) to the next entry and store it in
// `*key` (the map's own copy: do not free or change it) and `*val` (either may be
// null). False when there are no more.
fn MapStr.next(self: *MapStr, it: *i64, key: **u8, val: *u64) bool {
    var i = *it;
    while i < self.cap {
        if self.keys[i] != null {
            if key != null { *key = self.keys[i]; }
            if val != null { *val = self.vals[i]; }
            *it = i + 1;
            return true;
        }
        i += 1;
    }
    *it = i;
    return false;
}

// Remove every key (freeing the copies), keeping the table.
fn MapStr.clear(self: *MapStr) {
    for i in 0..self.cap {
        if self.keys[i] != null {
            free(self.keys[i]);
            self.keys[i] = null;
        }
    }
    self.count = 0;
}

// Release all memory, keys included; the map is empty and reusable afterwards.
fn MapStr.free(self: *MapStr) {
    self.clear();
    free(self.keys);
    free(self.hashes);
    free(self.vals);
    self.keys = null;
    self.hashes = null;
    self.vals = null;
    self.cap = 0;
}
