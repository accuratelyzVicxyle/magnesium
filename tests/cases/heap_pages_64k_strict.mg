// The heap with 64 KiB kernel pages in strict mode. heap_pages/pages.mg has the checks.
import "heap_pages/pages";

fn main() i64 {
    let refused = hp_refused();
    let set = heap_set_page(65536) && heap_set_mode(HEAP_STRICT);
    return hp_run(65536, refused, set);
}
