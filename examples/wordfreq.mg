// Print the 10 most frequent words on stdin with their counts:
//   magnesium run examples/wordfreq.mg < book.txt
// A word is a run of ASCII letters, compared without regard to case. Ties are
// listed alphabetically. Uses MapStr to count and Vec.sort to rank.
import "std/map";
import "std/vec";
import "std/str";

const TOP = 10;
const MAX_WORD = 256;

struct WordCount { word: *u8, count: u64 }

// More frequent first; equal counts in alphabetical order.
fn ranks_before(a: *void, b: *void) bool {
    let x = a as *WordCount;
    let y = b as *WordCount;
    if x.count != y.count { return x.count > y.count; }
    return str_cmp(x.word, y.word) < 0;
}

fn main() i64 {
    var counts = MapStr.new();
    defer counts.free();
    var word: [MAX_WORD]u8;
    var len = 0;
    var total = 0;
    loop {
        let c = read_byte();
        if c >= 0 && char_is_alpha(c as u8) {
            if len < MAX_WORD { word[len] = char_lower(c as u8); }
            len += 1;
            continue;
        }
        if len > 0 {
            var n = len;
            if n > MAX_WORD { n = MAX_WORD; } // overlong words are cut, not dropped
            *counts.entry_n(&word, n) += 1;
            total += 1;
            len = 0;
        }
        if c < 0 { break; }
    }

    var ranked = Vec.new(sizeof(WordCount));
    defer ranked.free();
    var it = 0;
    var wc: WordCount;
    while counts.next(&it, &wc.word, &wc.count) { ranked.push(&wc); }
    ranked.sort(ranks_before);

    var num: [STR_INT_CAP]u8;
    let np: *u8 = &num;
    var shown = ranked.len();
    if shown > TOP { shown = TOP; }
    for i in 0..shown {
        let e = ranked.at(i) as *WordCount;
        let w = str_fmt_u64(np, e.count);
        for pad in w..7 { print_char(' '); }
        println(np, " ", e.word);
    }
    println(total, " words, ", counts.len(), " distinct");
    return 0;
}
