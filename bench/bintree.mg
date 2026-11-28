// Recursion with memory: build, walk and discard binary trees whose nodes come from a
// bump-allocated arena.
const MIN_DEPTH = 4;
const MAX_DEPTH = 20;

struct Node { left: *Node, right: *Node, val: i64 }

var arena: *Node;
var arena_used: i64;

fn node_new(left: *Node, right: *Node, val: i64) *Node {
    let n = arena + arena_used;
    arena_used += 1;
    n.left = left;
    n.right = right;
    n.val = val;
    return n;
}

fn build(depth: i64, val: i64) *Node {
    if depth == 0 { return node_new(null, null, val); }
    let l = build(depth - 1, 2 * val);
    let r = build(depth - 1, 2 * val + 1);
    return node_new(l, r, val);
}

fn check(n: *Node) i64 {
    if n.left == null { return n.val & 7; }
    return (n.val & 7) + check(n.left) - check(n.right);
}

fn height(n: *Node) i64 {
    if n == null { return 0; }
    let l = height(n.left);
    let r = height(n.right);
    if l > r { return l + 1; }
    return r + 1;
}

fn mirror(n: *Node) {
    if n == null { return; }
    let t = n.left;
    n.left = n.right;
    n.right = t;
    mirror(n.left);
    mirror(n.right);
}

fn main() {
    arena = alloc(((2 << MAX_DEPTH) + 8) * sizeof(Node));
    var total = 0;
    var depth = MIN_DEPTH;
    while depth <= MAX_DEPTH {
        let iterations = 1 << (MAX_DEPTH - depth + MIN_DEPTH - 1);
        var sum = 0;
        for i in 0..iterations {
            arena_used = 0;
            let t = build(depth, i);
            sum += check(t);
            if i & 15 == 0 {
                mirror(t);
                sum += check(t) + height(t);
            }
        }
        println(iterations, " trees of depth ", depth, " check: ", sum);
        total += sum;
        depth += 4;
    }
    println(total);
    free(arena);
}
