# std/map

```rust
import "std/map";
```

Hash maps (`lib/std/map.mg`):

| Type | Keys | Values |
| --- | --- | --- |
| `Map[K, V]` | integers, enums, `bool`, pointers (floats too, see below), and any type that implements [`Eq` and `Hash`](traits.md) | any type `V` |
| `StrMap[V]` | text (`[]u8`), copied into the map when first inserted | any type `V` |
| `MapU64` | any `u64` (0 and all-ones included) | `u64` |
| `MapStr` | C strings, copied into the map when first inserted | `u64` |

`Map` and `StrMap` are [generic](../language.md#generics): `Map[i64, f64]`, `StrMap[Vec[i64]]`. `MapU64` and `MapStr` come from before generics; a `u64` value can also hold an `i64` (`as`), a pointer (`p as u64`, back with `v as *T`) or an index into a `Vec`.

How they work: open addressing with linear probing in a power-of-two table, which doubles when it would become more than 3/4 full (it starts at 16 slots and never shrinks; `free` gives the memory back). Integer keys are scrambled with MurmurHash3's 64-bit finalizer, so sequential keys or keys whose low bits are all zero spread out well. String keys are hashed with FNV-1a and the same finalizer; each slot keeps the full hash, so growing never rehashes the strings and most mismatches are rejected without a string comparison. Removal uses **backward-shift deletion**: the entries after the removed one are moved back to close the gap, so there are no tombstones and lookups stay fast however many keys come and go.

A zero value (`var m: MapU64;` or `MapU64.new()`, `var m: Map[i64, i64];`) is an empty map that allocates on first insert.

## Map[K, V] and StrMap[V]

The same operations as `MapU64` and `MapStr`, with typed keys and values. Values that are absent read as the zero value of `V`.

| Function | Meaning |
| --- | --- |
| `Map[K, V].new()`, `StrMap[V].new()` | an empty map |
| `m.len() i64` | number of keys |
| `m.put(key, val: V) bool` | set the value; true if the key is new (a `StrMap` copies a new key) |
| `m.get(key, found: *bool) V` | the value, or a zero `V` if absent; `*found` says which (null to skip) |
| `m.get_or(key, default: V) V` | the value, or `default` if absent |
| `m.ptr(key) *V` | pointer to the value, or null if absent; valid until the next insertion |
| `m.has(key) bool` | the key is present |
| `m.entry(key) *V` | pointer to the value, inserting the key with a zero value if absent; `*m.entry(k) += 1;` counts |
| `m.remove(key) bool` | remove the key (a `StrMap` frees its copy); true if it was there |
| `m.next(it: *i64, key: *K, val: *V) bool` | iteration, as below (a `StrMap` gives `key: *[]u8`, the map's own copy) |
| `m.clear()`, `m.free()` | remove all keys keeping the table; release everything |

`key` is a `K` for `Map` and a `[]u8` for `StrMap` (a string literal converts; for a C string `s`, pass `s[0..strlen(s)]`). The copy a `StrMap` keeps has a NUL after it, so `key.ptr` is also a C string.

`Map` compares keys with `==` and hashes them. A scalar key (an integer, an enum, `bool`, a pointer, a float) is hashed from its bits with the same finalizer as `MapU64`; float keys work, but `0.0` and `-0.0` are then two keys and a NaN key is never found. Any other key type must implement [`Eq` and `Hash`](traits.md): for a struct or an enum with payloads, `impl Eq for Point {}` and `impl Hash for Point {}` derive both from the fields (equal values must have equal hashes, which the derived pair guarantees). Anything else, an array or a slice, is refused when the map is used, with an error inside std/map that the instantiation notes trace back to your code (for text use `StrMap`):

```text
lib/std/map.mg:...: error: `Point` has no method `hash`: `Point` does not implement `Hash`
  ... | priv fn map_key_hash[K](key: K) u64 { if K: Scalar {} else { return key.hash(); }
      = help: add `impl Hash for Point {}` (derived: hashes the fields), or write `fn hash(self: *Point) u64` in it
      = note: in `map_key_hash[Point]`, instantiated at lib/std/map.mg:...
      = note: in `Map[Point, i64].entry`, instantiated at lib/std/map.mg:...
      = note: in `Map[Point, i64].put`, instantiated at prog.mg:7:6
```

```rust
import "std/map";

enum Color { Red, Green, Blue }

fn main() {
    var seen: Map[Color, bool];
    defer seen.free();
    seen.put(Color.Blue, true);
    println(seen.get_or(Color.Blue, false), " ", seen.get_or(Color.Red, false), " ", seen.len());

    var index: StrMap[[]u8];
    defer index.free();
    index.put("mg", "Magnesium");
    index.put("fe", "Iron");
    *index.entry("mg") = "magnesium";
    let p = index.ptr("fe");
    println(index.get_or("mg", "?"), " ", *p, " ", index.ptr("zz") == null);

    var it = 0;
    var k: []u8;
    var n = 0;
    while index.next(&it, &k, null) { n += k.len; }
    println(n, " ", index.remove("fe"), " ", index.len());
}
```

```text
true false 1
magnesium Iron true
4 true 1
```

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
