// The heap with 16 KiB kernel pages (Apple silicon, Raspberry Pi 5, Asahi
// Linux), simulated with heap_set_page where the kernel's pages are 4 KiB, in
// fast mode. What is checked, and how: heap_pages/pages.mg.
import "heap_pages/pages";

fn main() i64 {
    let refused = hp_refused();
    let set = heap_set_page(16384) && heap_set_mode(HEAP_FAST);
    return hp_run(16384, refused, set);
}
