// A bump allocator on memory taken straight from the kernel:
// manual memory management with raw pointers and `defer`.

struct Arena {
    base: *u8,
    used: i64,
    cap: i64,
}

fn Arena.new(cap: i64) Arena {
    return Arena { base: sys_mmap(cap), cap: cap };
}

fn Arena.release(self: *Arena) {
    sys_munmap(self.base, self.cap);
    self.base = null;
}

// Hand out `size` bytes aligned to 8; null when the arena is full.
fn Arena.take(self: *Arena, size: i64) *void {
    let start = (self.used + 7) & ~7;
    if start + size > self.cap { return null; }
    self.used = start + size;
    return self.base + start;
}

struct Node {
    value: i64,
    left: *Node,
    right: *Node,
}

fn insert(arena: *Arena, root: *Node, value: i64) *Node {
    if root == null {
        let n: *Node = arena.take(sizeof(Node));
        *n = Node { value: value };
        return n;
    }
    if value < root.value { root.left = insert(arena, root.left, value); }
    else { root.right = insert(arena, root.right, value); }
    return root;
}

fn print_sorted(n: *Node) {
    if n == null { return; }
    print_sorted(n.left);
    print(n.value, " ");
    print_sorted(n.right);
}

fn main() {
    var arena = Arena.new(64 * 1024);
    defer arena.release(); // one call releases every node

    var root: *Node = null;
    var seed: u64 = 42;
    for i in 0..20 {
        seed = seed * 6364136223846793005 + 1442695040888963407;
        root = insert(&arena, root, (seed >> 40) as i64 % 1000);
    }
    print_sorted(root);
    println("");
    println("arena: ", arena.used, " of ", arena.cap, " bytes used");
}
