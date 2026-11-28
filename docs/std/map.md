# std/map

```rust
import "std/map";
```

Hash maps (`lib/std/map.mg`):

| Type | Keys | Values |
| --- | --- | --- |
| `MapU64` | any `u64` (0 and all-ones included) | `u64` |
| `MapStr` | C strings, copied into the map when first inserted | `u64` |

A `u64` value can also hold an `i64` (`as`), a pointer (`p as u64`, back with `v as *T`) or an index into a `Vec`, so these two cover most needs.

How they work: open addressing with linear probing in a power-of-two table, which doubles when it would become more than 3/4 full (it starts at 16 slots and never shrinks; `free` gives the memory back). Integer keys are scrambled with MurmurHash3's 64-bit finalizer, so sequential keys or keys whose low bits are all zero spread out well. String keys are hashed with FNV-1a and the same finalizer; each slot keeps the full hash, so growing never rehashes the strings and most mismatches are rejected without a string comparison. Removal uses **backward-shift deletion**: the entries after the removed one are moved back to close the gap, so there are no tombstones and lookups stay fast however many keys come and go.

A zero value (`var m: MapU64;` or `MapU64.new()`) is an empty map that allocates on first insert.

## MapU64

| Function | Meaning |
| --- | --- |
| `MapU64.new() MapU64` | an empty map |
| `m.len() i64` | number of keys |
| `m.put(key: u64, val: u64) bool` | set the value; true if the key is new, false if an old value was replaced |
| `m.get(key: u64, found: *bool) u64` | the value, or 0 if absent; `*found` says which (pass null to skip it) |
| `m.get_or(key: u64, default: u64) u64` | the value, or `default` if absent |
| `m.has(key: u64) bool` | the key is present |
| `m.entry(key: u64) *u64` | pointer to the value, inserting the key with value 0 if absent; valid until the next insertion. `*m.entry(k) += 1;` counts |
| `m.remove(key: u64) bool` | remove the key; true if it was there |
| `m.next(it: *i64, key: *u64, val: *u64) bool` | iteration, see below |
| `m.clear()` | remove all keys, keeping the table |
| `m.free()` | release the memory; the map is empty and reusable |

## MapStr

The map owns copies of its keys: the string you pass to `put` or `entry` can be changed or freed afterwards. `remove`, `clear` and `free` free the copies.

| Function | Meaning |
| --- | --- |
| `MapStr.new() MapStr` | an empty map |
| `m.len() i64` | number of keys |
| `m.put(key: *u8, val: u64) bool` | set the value (copying the key if new); true if the key is new |
| `m.get(key: *u8, found: *bool) u64` | the value, or 0 if absent; `*found` says which (null to skip) |
| `m.get_or(key: *u8, default: u64) u64` | the value, or `default` if absent |
| `m.get_n(p: *u8, n: i64, found: *bool) u64` | like `get` for the `n`-byte key at `p` (need not be NUL-terminated) |
| `m.has(key: *u8) bool` | the key is present |
| `m.entry(key: *u8) *u64` | pointer to the value, inserting a copy of the key with value 0 if absent; valid until the next insertion |
| `m.entry_n(p: *u8, n: i64) *u64` | like `entry` for the `n`-byte key at `p`, for example a word inside a larger buffer |
| `m.remove(key: *u8) bool` | remove the key and free its copy; true if it was there |
| `m.next(it: *i64, key: **u8, val: *u64) bool` | iteration; `*key` is the map's own copy: do not free or change it |
| `m.clear()` | remove all keys (freeing them), keeping the table |
| `m.free()` | release everything; the map is empty and reusable |

Keys are compared as bytes: `"Word"` and `"word"` are different keys, and a key cannot contain a NUL byte.

## Iteration

Start an index at 0 and call `next` until it returns false. Each call stores the next entry through `key` and `val` (either may be null):

```rust
var it = 0;
var k: u64 = 0;
var v: u64 = 0;
while m.next(&it, &k, &v) {
    println(k, " -> ", v);
}
```

The order is unspecified (it is the table order). Do not insert or remove keys while iterating: insertion can move every entry and removal shifts entries backwards. Changing values is fine, for example through `entry`.

## Example

```rust
import "std/map";

fn main() i64 {
    // count words
    var counts = MapStr.new();
    defer counts.free();
    let words: [7]*u8 = ["to", "be", "or", "not", "to", "be", "!"];
    for i in 0..7 { *counts.entry(words[i]) += 1; }
    counts.remove("!");
    var found = false;
    let n = counts.get("be", &found);
    println("be: ", n, " ", found, ", distinct: ", counts.len(), ", 'maybe': ", counts.get_or("maybe", 0));

    // u64 -> u64: squares, then drop the odd ones
    var sq = MapU64.new();
    defer sq.free();
    for i in 0..1000 { sq.put(i as u64, (i * i) as u64); }
    for i in 0..1000 {
        if i % 2 == 1 { sq.remove(i as u64); }
    }
    var it = 0;
    var k: u64 = 0;
    var v: u64 = 0;
    var total: u64 = 0;
    while sq.next(&it, &k, &v) { total += v; }
    println(sq.len(), " keys, sum of values ", total, ", has 999: ", sq.has(999));
    return 0;
}
```

Output:

```
be: 2 true, distinct: 4, 'maybe': 0
500 keys, sum of values 166167000, has 999: false
```

## Notes

- Names taken: `MapU64`, `MapStr` and their methods (including the internal `find`, `find_n` and `resize`), `map_mix64`, `map_hash_bytes`, `map_in_range` and `MAP_MIN_CAP`. `map_mix64(k) u64` is a good general-purpose integer hash.
- Memory: a MapU64 uses 17 bytes per slot and a MapStr 24 bytes per slot plus one heap block per key.
