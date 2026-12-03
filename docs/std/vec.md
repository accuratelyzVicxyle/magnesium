# std/vec

```rust
import "std/vec";
```

Growable arrays (`lib/std/vec.mg`). `Vec[T]` is the typed one, for any element type; the three others come from before the language had [generics](../language.md#generics) and stay for existing programs:

| Type | Holds |
| --- | --- |
| `Vec[T] { data: *T, count: i64, cap: i64 }` | elements of type `T`, any type |
| `VecI64 { data: *i64, count: i64, cap: i64 }` | `i64` values |
| `Bytes { data: *u8, count: i64, cap: i64 }` | bytes: a growable buffer |
| `Vec { data: *u8, count: i64, cap: i64, size: i64 }` | elements of any fixed size (structs, pointers, floats...), copied in and out through pointers |

Common rules:

- A zero value is an empty container: `var v: VecI64;` and `VecI64.new()` are the same (and `var v: Vec[f64];` and `Vec[f64].new()`), and nothing is allocated until the first element arrives. (`Vec` needs `Vec.new(size)` so it knows its element size.)
- Capacity starts at 8 and doubles, so pushing is amortized O(1).
- Every index is checked: an index out of range, or `pop`/`last` on an empty `VecI64`/`Bytes`, panics with a message such as `panic: VecI64.get: index out of range` (exit status 1).
- `free()` releases the memory and leaves an empty, reusable container. Freeing twice is harmless.
- Anything that adds elements may move the storage, so pointers from `at()` or `data` are valid only until the next push or insert.
- `data` and `count` may be read directly (for example to pass `v.data, v.len()` to a function taking a pointer and a length).

## Vec[T]: typed, any element type

`Vec[T]` and the older `Vec` below are different types: the brackets tell them apart (`Vec` is the `*void` one).

| Function | Meaning |
| --- | --- |
| `Vec[T].new() Vec[T]` | an empty vector |
| `v.len() i64` | number of elements |
| `v.reserve(n: i64)` | make room for `n` elements in total |
| `v.push(x: T)` | add at the end |
| `v.pop() T` | remove and return the last element (panics when empty) |
| `v.last() T` | the last element (panics when empty) |
| `v.get(i: i64) T` | element `i` |
| `v.at(i: i64) *T` | pointer to element `i`, valid until the vector grows |
| `v.set(i: i64, x: T)` | replace element `i` |
| `v.insert(i: i64, x: T)` | insert before element `i` (`0 <= i <= len`), shifting the rest up: O(n) |
| `v.remove(i: i64) T` | remove element `i` and return it, keeping the order: O(n) |
| `v.swap_remove(i: i64) T` | remove element `i` by moving the last element into its place: O(1) |
| `v.items() []T` | the elements as a slice (`for x in v.items()`), valid until the vector grows |
| `v.sort(less: \|T, T\| bool)` | stable merge sort, O(n log n), with [`sort_slice`](sort.md) (imports std/sort); `less` is a function or a [closure](../language.md#closures): `v.sort(\|a, b\| a.people > b.people)` |
| `v.sort_ord()` | the same, smallest first by `T`'s [`Ord`](traits.md) (`<`); only for an element type that implements `Ord` |
| `v.clear()` | remove all elements, keeping the memory |
| `v.free()` | release the memory |

`Vec[T]` implements [`Display`](traits.md) when `T` does: `println(v)` prints `[1, 2, 3]`. Every method is instantiated for the element types it is used with; a method that is never called costs nothing. The panic messages are those of `Vec` (`panic: Vec.get: index out of range`).

```rust
import "std/vec";

struct City { name: []u8, people: i64 }

fn bigger(a: City, b: City) bool { return a.people > b.people; }

fn main() {
    var cities: Vec[City];
    defer cities.free();
    cities.push(City { name: "Lyon", people: 522 });
    cities.push(City { name: "Paris", people: 2103 });
    cities.insert(0, City { name: "Nice", people: 342 });
    cities.sort(bigger);
    for c in cities.items() { println(c.name, " ", c.people); }
    cities.at(0).people += 1;
    println(cities.get(0).people, " ", cities.len(), " ", cities.pop().name);

    var grid: Vec[Vec[i64]];        // vectors of vectors
    defer grid.free();
    for i in 0..3 {
        var row: Vec[i64];
        for j in 0..i + 1 { row.push(i * j); }
        grid.push(row);
    }
    println(grid.at(2).get(2), " ", grid.get(1).len());
    for r in grid.items() { r.free(); }
}
```

```text
Paris 2103
Lyon 522
Nice 342
2104 3 Nice
4 2
```

(The last loop frees each row: `r` is a copy of the row's three words, enough to free its memory.)

## VecI64

| Function | Meaning |
| --- | --- |
| `VecI64.new() VecI64` | an empty vector |
| `v.len() i64` | number of elements |
| `v.reserve(n: i64)` | make room for `n` elements in total |
| `v.push(x: i64)` | add at the end |
| `v.pop() i64` | remove and return the last element |
| `v.last() i64` | the last element |
| `v.get(i: i64) i64` | element `i` |
| `v.set(i: i64, x: i64)` | replace element `i` |
| `v.insert(i: i64, x: i64)` | insert before element `i` (`0 <= i <= len`), shifting the rest up: O(n) |
| `v.remove(i: i64) i64` | remove element `i` and return it, keeping the order: O(n) |
| `v.swap_remove(i: i64) i64` | remove element `i` by moving the last element into its place: O(1) |
| `v.index_of(x: i64) i64` | index of the first element equal to `x`, or -1 |
| `v.sort()` | ascending order, with `sort_i64` from std/sort (quicksort) |
| `v.clear()` | remove all elements, keeping the memory |
| `v.free()` | release the memory |

## Bytes

| Function | Meaning |
| --- | --- |
| `Bytes.new() Bytes` | an empty buffer |
| `b.len() i64` | number of bytes |
| `b.reserve(n: i64)` | make room for `n` bytes in total |
| `b.push(x: u8)` | add one byte |
| `b.append(p: *u8, n: i64)` | add `n` bytes from `p` |
| `b.append_str(s: *u8)` | add the bytes of a C string, without its NUL |
| `b.pop() u8` | remove and return the last byte |
| `b.get(i: i64) u8` / `b.set(i: i64, x: u8)` | read / write byte `i` |
| `b.resize(n: i64)` | change the length; new bytes are zero |
| `b.clear()` | remove all bytes, keeping the memory |
| `b.take(len: *i64) *u8` | hand the heap block to the caller (who frees it), NUL-terminated so it also works as a C string; stores the length in `*len` if `len` is not null; the buffer is left empty |
| `b.free()` | release the memory |

## Vec: any element type

`Vec` stores elements of `size` bytes. Elements go in by pointer (`push(&x)` copies `size` bytes from `&x`) and come out as a `*void` that you cast to the element type.

| Function | Meaning |
| --- | --- |
| `Vec.new(elem_size: i64) Vec` | an empty vector of elements of `elem_size` bytes (use `sizeof(T)`) |
| `v.len() i64` | number of elements |
| `v.reserve(n: i64)` | make room for `n` elements in total |
| `v.push(elem: *void)` | append a copy of the element at `elem` |
| `v.at(i: i64) *void` | pointer to element `i` (`v.at(i) as *T`), valid until the next push or insert |
| `v.set(i: i64, elem: *void)` | overwrite element `i` with a copy of `*elem` |
| `v.insert(i: i64, elem: *void)` | insert a copy before element `i` (`0 <= i <= len`) |
| `v.remove(i: i64, out: *void)` | remove element `i`, copying it to `out` first unless `out` is null |
| `v.pop(out: *void) bool` | remove the last element, copying it to `out` unless null; false if empty |
| `v.sort(less: fn(*void, *void) bool)` | stable merge sort, O(n log n), any element size; `less(a, b)` says whether the element at `a` belongs before the one at `b` |
| `v.clear()` | remove all elements, keeping the memory |
| `v.free()` | release the memory (the element size is kept) |
| `vec_push(v: *Vec, elem: *void)` | the same as `v.push(elem)` |
| `vec_at(v: *Vec, i: i64) *void` | the same as `v.at(i)` |

`Vec.sort` is stable and O(n log n) for any element size, so it is usually a better choice than std/sort's `sort_by` (insertion sort, at most 256-byte elements) for more than a few thousand elements. It allocates a temporary copy of the elements.

The pattern for a vector of a struct:

```rust
struct Point { x: i64, y: i64 }

var pts = Vec.new(sizeof(Point));
defer pts.free();
var p = Point { x: 1, y: 2 };
pts.push(&p);                       // copies the struct
let q = pts.at(0) as *Point;        // pointer into the vector
q.x += 10;
```

## Example

```rust
import "std/vec";

struct City { name: *u8, people: i64 }

fn bigger(a: *void, b: *void) bool { return (a as *City).people > (b as *City).people; }

fn main() i64 {
    var cities = Vec.new(sizeof(City));
    defer cities.free();
    var c = City { name: "Lyon", people: 522 };
    cities.push(&c);
    c = City { name: "Paris", people: 2103 };
    cities.push(&c);
    c = City { name: "Nice", people: 342 };
    cities.push(&c);
    cities.sort(bigger);
    for i in 0..cities.len() {
        let p = cities.at(i) as *City;
        println(p.name, " ", p.people);
    }

    var v = VecI64.new();
    defer v.free();
    for i in 0..10 { v.push(i * i); }
    v.remove(0);
    v.insert(0, -1);
    println(v.len(), " ", v.get(0), " ", v.last(), " ", v.index_of(49));

    var b = Bytes.new();
    b.append_str("abc");
    b.push('!');
    var n: i64 = 0;
    let s = b.take(&n);
    println(s, " ", n);
    free(s);
    return 0;
}
```

Output:

```
Paris 2103
Lyon 522
Nice 342
10 -1 81 7
abc! 4
```

## Notes

- Names taken: `VecI64`, `Bytes`, `Vec` and their methods, `vec_push`, `vec_at` and the helper `vec_grow_cap`. Importing std/vec also imports std/sort.
