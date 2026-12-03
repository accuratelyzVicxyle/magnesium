// error: operator `==` cannot be applied to `T`: the type parameter `T` is not known to implement `Eq` (add it to its bounds)
// Generics with bounds are checked at their definition: only what the bounds provide applies
// to a value of a type parameter. None of these is ever called.
struct Sorted[T: Ord] { items: [8]T, n: i64 }
fn Sorted[T].has(self: *Sorted[T], x: T) bool {
    for i in 0..self.n { if self.items[i] == x { return true; } }
    return false;
}
struct Pair[A, B] { a: A, b: B }
impl Display for Pair[A: Display, B] {
    fn fmt(self: *Pair[A, B], out: *FmtOut) { format(out, "({}, {})", self.a, self.b); }
}
fn show_all[T: Ord](xs: []T) {
    for x in xs { println(x); }
}
fn mix[K: Hash, V](k: K, v: V) u64 { return k.hash() + v.hash(); }
fn main() {}
