// The heap with 16 KiB kernel pages in strict mode (retained huge blocks are
// made inaccessible with mprotect, and a request to the kernel that is not
// whole pages would be a heap error in any case). heap_pages/pages.mg has the checks.
import "heap_pages/pages";

fn main() i64 {
    let refused = hp_refused();
    let set = heap_set_mode(HEAP_STRICT) && heap_set_page(16384);
    return hp_run(16384, refused, set);
}
