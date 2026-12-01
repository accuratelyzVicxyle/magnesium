// The heap with 64 KiB kernel pages (some Linux servers on ARM), simulated
// with heap_set_page where the kernel's pages are smaller, in fast mode. What
// is checked, and how: heap_pages/pages.mg.
import "heap_pages/pages";

fn main() i64 {
    let refused = hp_refused();
    let set = heap_set_mode(HEAP_FAST) && heap_set_page(65536);
    return hp_run(65536, refused, set);
}
