# std/sort

```rust
import "std/sort";
```

Sorting arrays in memory (`lib/std/sort.mg`).

| Function | |
| --- | --- |
| `sort_i64(xs: *i64, n: i64)` | Sorts `n` integers in ascending order, in place. Quicksort with a median-of-three pivot, finishing ranges of 16 or fewer elements with insertion sort; it recurses into the smaller half and loops on the larger, so the stack depth stays logarithmic. Not stable (irrelevant for plain integers). |
| `sort_by(base: *void, n: i64, size: i64, less: fn(*void, *void) bool)` | Sorts `n` elements of `size` bytes each, starting at `base`, in place, by the order `less(a, b)` ("does `a` belong before `b`?"), which receives pointers to two elements. **Insertion sort**: stable, but quadratic, so it suits up to a few thousand elements. `size` must be at most 256 bytes, or it panics. |
| `sort_slice[T](xs: []T, less: \|T, T\| bool)` | Sorts the slice `xs` in place by the order `less(a, b)`, which receives the two elements themselves: a function or a [closure](../language.md#closures) (`sort_slice(xs, \|a, b\| a.len < b.len)`). [Generic](../language.md#generics): `T` is any type (`sort_slice(names, shorter)` with `names: [][]u8`). **Merge sort**: stable and O(n log n); it allocates a temporary copy of the slice. This is what `Vec[T].sort` uses. |
| `sort_ord[T: Ord](xs: []T)` | Sorts the slice `xs` in place, smallest first, by `T`'s [`Ord`](traits.md) (`<`): `sort_slice` with that order, so stable and O(n log n). Works for the built-in numeric and pointer types and for any type that implements `Ord` (`impl Ord for Card {}` orders by the fields). This is what `Vec[T].sort_ord` uses. |

The module also defines `sort_insertion(xs, lo, hi)` and `sort_range(xs, lo, hi)`, the helpers of `sort_i64` (both bounds inclusive). They are public like every name, so those names are taken in a program that imports `std/sort` (as is `sort_ord`; its helper `sort_ord_less` is private).

`less` must be a strict ordering (return false for equal elements); with `<=` the sort still terminates but is no longer stable.

## Example

```rust
import "std/sort";

struct Player { name: *u8, score: i64 }

fn by_score_desc(a: *void, b: *void) bool {
    let x = a as *Player;
    let y = b as *Player;
    return x.score > y.score;
}

fn main() {
    var nums = [42, -7, 19, 0, 3, 19, 100, -50];
    sort_i64(&nums, 8);
    for i in 0..8 { print(nums[i], " "); }
    println("");

    var team = [
        Player { name: "ada", score: 30 },
        Player { name: "bob", score: 50 },
        Player { name: "cy", score: 30 },
        Player { name: "dee", score: 70 },
    ];
    sort_by(&team, 4, sizeof(Player), by_score_desc);
    for i in 0..4 { print(team[i].name, ":", team[i].score, " "); }
    println("");
}
```

```text
-50 -7 0 3 19 19 42 100 
dee:70 bob:50 ada:30 cy:30 
```

`ada` stays before `cy`: equal elements keep their order.
