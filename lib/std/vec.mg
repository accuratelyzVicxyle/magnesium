// std/vec - growable arrays.
//
//   Vec[T]  a growable array of any element type T: v.push(x), v.get(i), v.items()
//   VecI64  a growable array of i64 (from before generics; Vec[i64] does the same)
//   Bytes   a growable byte buffer
//   Vec     any fixed-size element through pointers: v.push(&elem), v.at(i) as *T
//           (from before generics; Vec[T] is the typed version, a different type)
//
// A zero value (`var v: VecI64;` or `VecI64.new()`) is an empty container that
// allocates on first use; `free` releases the memory. Indexes are checked: an index
// out of range panics. Pointers into a container (`at`, `data`) are invalidated by
// anything that adds elements, since the storage may move.
import "std/sort";

// The next capacity: at least `need`, doubling from `cap`, never below 8 (internal).
fn vec_grow_cap(cap: i64, need: i64) i64 {
    var c = cap * 2;
    if c < 8 { c = 8; }
    while c < need { c *= 2; }
    return c;
}

// ---------------------------------------------------------------- VecI64

struct VecI64 { data: *i64, count: i64, cap: i64 }

// An empty vector.
fn VecI64.new() VecI64 { return VecI64 { }; }

// Number of elements.
fn VecI64.len(self: *VecI64) i64 { return self.count; }

// Make sure the vector can hold `n` elements in total without reallocating.
fn VecI64.reserve(self: *VecI64, n: i64) {
    if n <= self.cap { return; }
    let c = vec_grow_cap(self.cap, n);
    self.data = realloc(self.data, c * sizeof(i64));
    self.cap = c;
}

// Add `v` at the end.
fn VecI64.push(self: *VecI64, v: i64) {
    if self.count == self.cap { self.reserve(self.count + 1); }
    self.data[self.count] = v;
    self.count += 1;
}

// Remove and return the last element (panics when empty).
fn VecI64.pop(self: *VecI64) i64 {
    if self.count == 0 { panic("VecI64.pop: empty"); }
    self.count -= 1;
    return self.data[self.count];
}

// The last element (panics when empty).
fn VecI64.last(self: *VecI64) i64 {
    if self.count == 0 { panic("VecI64.last: empty"); }
    return self.data[self.count - 1];
}

// Element `i`.
fn VecI64.get(self: *VecI64, i: i64) i64 {
    if i < 0 || i >= self.count { panic("VecI64.get: index out of range"); }
    return self.data[i];
}

// Replace element `i` with `v`.
fn VecI64.set(self: *VecI64, i: i64, v: i64) {
    if i < 0 || i >= self.count { panic("VecI64.set: index out of range"); }
    self.data[i] = v;
}

// Insert `v` before element `i` (0 <= i <= len), shifting the rest up.
fn VecI64.insert(self: *VecI64, i: i64, v: i64) {
    if i < 0 || i > self.count { panic("VecI64.insert: index out of range"); }
    if self.count == self.cap { self.reserve(self.count + 1); }
    var j = self.count;
    while j > i {
        self.data[j] = self.data[j - 1];
        j -= 1;
    }
    self.data[i] = v;
    self.count += 1;
}

// Remove element `i` and return it, shifting the rest down (keeps the order).
fn VecI64.remove(self: *VecI64, i: i64) i64 {
    if i < 0 || i >= self.count { panic("VecI64.remove: index out of range"); }
    let v = self.data[i];
    for j in i..self.count - 1 { self.data[j] = self.data[j + 1]; }
    self.count -= 1;
    return v;
}

// Remove element `i` and return it, moving the last element into its place (O(1)).
fn VecI64.swap_remove(self: *VecI64, i: i64) i64 {
    if i < 0 || i >= self.count { panic("VecI64.swap_remove: index out of range"); }
    let v = self.data[i];
    self.count -= 1;
    self.data[i] = self.data[self.count];
    return v;
}

// Index of the first element equal to `v`, or -1.
fn VecI64.index_of(self: *VecI64, v: i64) i64 {
    for i in 0..self.count {
        if self.data[i] == v { return i; }
    }
    return -1;
}

// Sort in ascending order (std/sort's quicksort).
fn VecI64.sort(self: *VecI64) { sort_i64(self.data, self.count); }

// Remove every element, keeping the memory.
fn VecI64.clear(self: *VecI64) { self.count = 0; }

// Release the memory; the vector is empty and reusable afterwards.
fn VecI64.free(self: *VecI64) {
    free(self.data);
    self.data = null;
    self.count = 0;
    self.cap = 0;
}

// ---------------------------------------------------------------- Bytes

struct Bytes { data: *u8, count: i64, cap: i64 }

// An empty buffer.
fn Bytes.new() Bytes { return Bytes { }; }

// Number of bytes.
fn Bytes.len(self: *Bytes) i64 { return self.count; }

// Make sure the buffer can hold `n` bytes in total without reallocating.
fn Bytes.reserve(self: *Bytes, n: i64) {
    if n <= self.cap { return; }
    let c = vec_grow_cap(self.cap, n);
    self.data = realloc(self.data, c);
    self.cap = c;
}

// Add one byte at the end.
fn Bytes.push(self: *Bytes, b: u8) {
    if self.count == self.cap { self.reserve(self.count + 1); }
    self.data[self.count] = b;
    self.count += 1;
}

// Append `n` bytes from `p`.
fn Bytes.append(self: *Bytes, p: *u8, n: i64) {
    self.reserve(self.count + n);
    mem_copy(self.data + self.count, p, n);
    self.count += n;
}

// Append the bytes of a C string (without its NUL).
fn Bytes.append_str(self: *Bytes, s: *u8) { self.append(s, strlen(s)); }

// Remove and return the last byte (panics when empty).
fn Bytes.pop(self: *Bytes) u8 {
    if self.count == 0 { panic("Bytes.pop: empty"); }
    self.count -= 1;
    return self.data[self.count];
}

// Byte `i`.
fn Bytes.get(self: *Bytes, i: i64) u8 {
    if i < 0 || i >= self.count { panic("Bytes.get: index out of range"); }
    return self.data[i];
}

// Replace byte `i` with `b`.
fn Bytes.set(self: *Bytes, i: i64, b: u8) {
    if i < 0 || i >= self.count { panic("Bytes.set: index out of range"); }
    self.data[i] = b;
}

// Change the length to `n`; new bytes are zero.
fn Bytes.resize(self: *Bytes, n: i64) {
    if n < 0 { panic("Bytes.resize: negative length"); }
    if n > self.count {
        self.reserve(n);
        mem_fill(self.data + self.count, 0, n - self.count);
    }
    self.count = n;
}

// Remove every byte, keeping the memory.
fn Bytes.clear(self: *Bytes) { self.count = 0; }

// Hand the heap block to the caller (who frees it), NUL-terminated so it can be used
// as a C string; the buffer is left empty. `len` receives the byte count (may be null).
fn Bytes.take(self: *Bytes, len: *i64) *u8 {
    self.reserve(self.count + 1);
    self.data[self.count] = 0;
    let p = self.data;
    if len != null { *len = self.count; }
    self.data = null;
    self.count = 0;
    self.cap = 0;
    return p;
}

// Release the memory; the buffer is empty and reusable afterwards.
fn Bytes.free(self: *Bytes) {
    free(self.data);
    self.data = null;
    self.count = 0;
    self.cap = 0;
}

// ---------------------------------------------------------------- Vec (any element type)
//
//     struct Point { x: i64, y: i64 }
//     var pts = Vec.new(sizeof(Point));
//     defer pts.free();
//     var p = Point { x: 1, y: 2 };
//     pts.push(&p);                         // copies sizeof(Point) bytes from &p
//     let q = pts.at(0) as *Point;          // pointer into the vector
//     q.x += 10;

struct Vec { data: *u8, count: i64, cap: i64, size: i64 }

// An empty vector of elements of `elem_size` bytes each (use sizeof(T)).
fn Vec.new(elem_size: i64) Vec {
    if elem_size <= 0 { panic("Vec.new: element size must be positive"); }
    return Vec { size: elem_size };
}

// Number of elements.
fn Vec.len(self: *Vec) i64 { return self.count; }

// Make sure the vector can hold `n` elements in total without reallocating.
fn Vec.reserve(self: *Vec, n: i64) {
    if self.size <= 0 { panic("Vec: not created with Vec.new"); }
    if n <= self.cap { return; }
    let c = vec_grow_cap(self.cap, n);
    self.data = realloc(self.data, c * self.size);
    self.cap = c;
}

// Pointer to element `i` (cast it: `v.at(i) as *T`).
fn Vec.at(self: *Vec, i: i64) *void {
    if i < 0 || i >= self.count { panic("Vec.at: index out of range"); }
    return self.data + i * self.size;
}

// Copy the element at `elem` onto the end.
fn Vec.push(self: *Vec, elem: *void) {
    if self.count == self.cap { self.reserve(self.count + 1); }
    mem_copy(self.data + self.count * self.size, elem as *u8, self.size);
    self.count += 1;
}

// Remove the last element, copying it to `out` (may be null). False when empty.
fn Vec.pop(self: *Vec, out: *void) bool {
    if self.count == 0 { return false; }
    self.count -= 1;
    if out != null { mem_copy(out as *u8, self.data + self.count * self.size, self.size); }
    return true;
}

// Overwrite element `i` with a copy of the element at `elem`.
fn Vec.set(self: *Vec, i: i64, elem: *void) {
    mem_copy(self.at(i) as *u8, elem as *u8, self.size);
}

// Insert a copy of the element at `elem` before element `i` (0 <= i <= len).
fn Vec.insert(self: *Vec, i: i64, elem: *void) {
    if i < 0 || i > self.count { panic("Vec.insert: index out of range"); }
    if self.count == self.cap { self.reserve(self.count + 1); }
    let sz = self.size;
    var j = self.count;
    while j > i {
        mem_copy(self.data + j * sz, self.data + (j - 1) * sz, sz);
        j -= 1;
    }
    mem_copy(self.data + i * sz, elem as *u8, sz);
    self.count += 1;
}

// Remove element `i`, copying it to `out` (may be null); the rest shift down.
fn Vec.remove(self: *Vec, i: i64, out: *void) {
    let p = self.at(i) as *u8;
    if out != null { mem_copy(out as *u8, p, self.size); }
    let sz = self.size;
    for j in i..self.count - 1 { mem_copy(self.data + j * sz, self.data + (j + 1) * sz, sz); }
    self.count -= 1;
}

// Stable sort with a caller-supplied ordering: `less(a, b)` says whether the element
// at a belongs before the one at b. Merge sort, O(n log n), any element size.
fn Vec.sort(self: *Vec, less: fn(*void, *void) bool) {
    let n = self.count;
    if n < 2 { return; }
    let sz = self.size;
    var src = self.data;
    var dst: *u8 = alloc(n * sz);
    let spare = dst;
    var width = 1;
    while width < n {
        var lo = 0;
        while lo < n {
            var mid = lo + width;
            if mid > n { mid = n; }
            var hi = mid + width;
            if hi > n { hi = n; }
            var i = lo;
            var j = mid;
            var k = lo;
            while i < mid && j < hi {
                if less(src + j * sz, src + i * sz) {
                    mem_copy(dst + k * sz, src + j * sz, sz);
                    j += 1;
                } else {
                    mem_copy(dst + k * sz, src + i * sz, sz);
                    i += 1;
                }
                k += 1;
            }
            if i < mid { mem_copy(dst + k * sz, src + i * sz, (mid - i) * sz); k += mid - i; }
            if j < hi { mem_copy(dst + k * sz, src + j * sz, (hi - j) * sz); }
            lo = hi;
        }
        let t = src;
        src = dst;
        dst = t;
        width *= 2;
    }
    // `src` holds the result; make sure it ends up in self.data
    if src != self.data {
        mem_copy(self.data, src, n * sz);
        free(src);
    } else {
        free(spare);
    }
}

// Remove every element, keeping the memory.
fn Vec.clear(self: *Vec) { self.count = 0; }

// Release the memory; the vector is empty (same element size) and reusable afterwards.
fn Vec.free(self: *Vec) {
    free(self.data);
    self.data = null;
    self.count = 0;
    self.cap = 0;
}

// Same as v.push(elem).
fn vec_push(v: *Vec, elem: *void) { v.push(elem); }

// Same as v.at(i).
fn vec_at(v: *Vec, i: i64) *void { return v.at(i); }

// ---------------------------------------------------------------- Vec[T]
//
//     var names: Vec[[]u8];
//     defer names.free();
//     names.push("ada");
//     names.push("grace");
//     for n in names.items() { println(n); }
//     let p = names.at(0);                  // *[]u8, a pointer into the vector

struct Vec[T] { data: *T, count: i64, cap: i64 }

// An empty vector (the same as a zero `Vec[T]`).
fn Vec[T].new() Vec[T] { return Vec[T] { }; }

// Number of elements.
fn Vec[T].len(self: *Vec[T]) i64 { return self.count; }

// Make sure the vector can hold `n` elements in total without reallocating.
fn Vec[T].reserve(self: *Vec[T], n: i64) {
    if n <= self.cap { return; }
    let c = vec_grow_cap(self.cap, n);
    self.data = realloc(self.data, c * sizeof(T));
    self.cap = c;
}

// Add `v` at the end.
fn Vec[T].push(self: *Vec[T], v: T) {
    if self.count == self.cap { self.reserve(self.count + 1); }
    self.data[self.count] = v;
    self.count += 1;
}

// Remove and return the last element (panics when empty).
fn Vec[T].pop(self: *Vec[T]) T {
    if self.count == 0 { panic("Vec.pop: empty"); }
    self.count -= 1;
    return self.data[self.count];
}

// The last element (panics when empty).
fn Vec[T].last(self: *Vec[T]) T {
    if self.count == 0 { panic("Vec.last: empty"); }
    return self.data[self.count - 1];
}

// Element `i` (panics when out of range).
fn Vec[T].get(self: *Vec[T], i: i64) T {
    if i < 0 || i >= self.count { panic("Vec.get: index out of range"); }
    return self.data[i];
}

// Pointer to element `i`, valid until the vector grows (panics when out of range).
fn Vec[T].at(self: *Vec[T], i: i64) *T {
    if i < 0 || i >= self.count { panic("Vec.at: index out of range"); }
    return &self.data[i];
}

// Replace element `i` with `v`.
fn Vec[T].set(self: *Vec[T], i: i64, v: T) {
    if i < 0 || i >= self.count { panic("Vec.set: index out of range"); }
    self.data[i] = v;
}

// Insert `v` before element `i` (0 <= i <= len), shifting the rest up.
fn Vec[T].insert(self: *Vec[T], i: i64, v: T) {
    if i < 0 || i > self.count { panic("Vec.insert: index out of range"); }
    if self.count == self.cap { self.reserve(self.count + 1); }
    var j = self.count;
    while j > i {
        self.data[j] = self.data[j - 1];
        j -= 1;
    }
    self.data[i] = v;
    self.count += 1;
}

// Remove and return element `i`; the rest shift down.
fn Vec[T].remove(self: *Vec[T], i: i64) T {
    if i < 0 || i >= self.count { panic("Vec.remove: index out of range"); }
    let v = self.data[i];
    for j in i..self.count - 1 { self.data[j] = self.data[j + 1]; }
    self.count -= 1;
    return v;
}

// Remove and return element `i`, moving the last element into its place (O(1)).
fn Vec[T].swap_remove(self: *Vec[T], i: i64) T {
    if i < 0 || i >= self.count { panic("Vec.swap_remove: index out of range"); }
    let v = self.data[i];
    self.count -= 1;
    self.data[i] = self.data[self.count];
    return v;
}

// The elements as a slice (for `for x in v.items()`), valid until the vector grows.
fn Vec[T].items(self: *Vec[T]) []T {
    if self.count == 0 { return self.data[0..0]; }
    return self.data[0..self.count];
}

// Stable sort with a caller-supplied ordering: `less(a, b)` says whether a belongs before b.
fn Vec[T].sort(self: *Vec[T], less: |T, T| bool) { sort_slice(self.items(), less); }

// Remove every element, keeping the memory.
fn Vec[T].clear(self: *Vec[T]) { self.count = 0; }

// Release the memory; the vector is empty and reusable afterwards.
fn Vec[T].free(self: *Vec[T]) {
    free(self.data);
    self.data = null;
    self.count = 0;
    self.cap = 0;
}

// ---------------------------------------------------------------- traits

// Stable sort in ascending order of T's Ord (`<`).
fn Vec[T: Ord].sort_ord(self: *Vec[T]) { sort_ord(self.items()); }

// `println(v)` and `{}` print the elements: `[1, 2, 3]`.
impl Display for Vec[T: Display] {
    fn fmt(self: *Vec[T], out: *FmtOut) {
        format(out, "[");
        for i in 0..self.count {
            if i > 0 { format(out, ", "); }
            format(out, "{}", self.data[i]);
        }
        format(out, "]");
    }
}
