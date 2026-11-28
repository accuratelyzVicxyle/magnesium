// Slices, for-each, assert and type aliases in one small program: split a
// sentence into words, sort them, and count the letters.
//   magnesium run examples/slices.mg
//   magnesium run examples/slices.mg "your own sentence here"

type Str = []u8;                 // a string with a known length: { ptr, len }

const MAX_WORDS = 32;

// Split `text` at spaces. The words are slices of `text` itself: nothing is copied.
fn split(text: Str, out: []Str) []Str {
    var n = 0;
    var start = 0;
    for i in 0..=text.len {
        if i < text.len && text[i] != ' ' { continue; }
        if i > start {
            assert(n < out.len);
            out[n] = text[start..i];
            n += 1;
        }
        start = i + 1;
    }
    return out[..n];
}

fn less(a: Str, b: Str) bool {
    var i = 0;
    while i < a.len && i < b.len {
        if a[i] != b[i] { return a[i] < b[i]; }
        i += 1;
    }
    return a.len < b.len;
}

fn sort(words: []Str) {
    for i in 1..words.len {
        let w = words[i];
        var j = i;
        while j > 0 && less(w, words[j - 1]) {
            words[j] = words[j - 1];
            j -= 1;
        }
        words[j] = w;
    }
}

fn main(argc: i64, argv: **u8) i64 {
    var text: Str = "the quick brown fox jumps over the lazy dog";
    if argc > 1 { text = argv[1][0..strlen(argv[1])]; }   // a C string becomes a slice

    var storage: [MAX_WORDS]Str;
    let words = split(text, &storage);                     // &array converts to a slice
    sort(words);

    var letters: [26]i64;
    for w in words {
        print(w, " ");
        for c in w {
            if c >= 'a' && c <= 'z' { letters[c - 'a'] += 1; }
        }
    }
    println("(", words.len, " words)");

    var most = 0;
    for i in 1..26 {
        if letters[i] > letters[most] { most = i; }
    }
    print("most frequent letter: ");
    print_char('a' + most as u8);
    println(" (", letters[most], " times)");

    // Every index above was checked. An index that is out of range would stop
    // the program with a message like
    //   panic: index 26 out of range for length 26 at slices.mg:58
    return 0;
}
