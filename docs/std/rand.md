# std/rand

```rust
import "std/rand";
```

A small, fast pseudo-random number generator (`lib/std/rand.mg`): xorshift64\* with a splitmix64-scrambled seed. It is **deterministic**: the same seed gives the same sequence on every run and on both systems, which makes it good for simulations, tests and games, and useless for anything secret (keys, tokens, passwords). There is no seeding from the clock; pick the seed yourself (for example from a command-line argument).

| | |
| --- | --- |
| `struct Rng { state: u64 }` | The generator's state. Any number of independent generators can exist. |
| `Rng.new(seed: u64) Rng` | A generator for `seed`. The seed is scrambled first, so small seeds such as 0, 1, 2 give unrelated sequences. |
| `rng.next() u64` | The next 64 random bits. |
| `rng.below(n: u64) u64` | A number in `0..n` (0 included, `n` excluded), computed as `next() % n`. The modulo makes small results very slightly more likely when `n` is not a power of two (negligible unless `n` is close to 2^64). `n` must not be 0: that is a division by zero, which traps. |
| `rng.float() f64` | A float in `[0.0, 1.0)`, using the top 53 bits, so every value is a multiple of 2^-53. |

The methods take `self: *Rng`, so the generator must be a `var` (or reached through a pointer).

## Example

```rust
import "std/rand";

fn main() {
    var rng = Rng.new(2026);
    for i in 0..5 { print(rng.below(100), " "); }
    println("");

    // estimate pi by throwing points at the unit square
    var inside = 0;
    let n = 1000000;
    for i in 0..n {
        let x = rng.float();
        let y = rng.float();
        if x * x + y * y < 1.0 { inside += 1; }
    }
    println("pi is about ", 4.0 * inside as f64 / n as f64);

    // the same seed gives the same sequence
    var a = Rng.new(7);
    var b = Rng.new(7);
    println(a.next() == b.next(), " ", a.next() == b.next());
}
```

```text
88 49 77 93 4 
pi is about 3.142112
true true
```
