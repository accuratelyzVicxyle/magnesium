// Byte and string processing: scanning, classifying, rewriting and searching a text buffer.
const SIZE = 4_000_000;
const ROUNDS = 16;

var hist: [256]i64;

fn fill_text(buf: *u8, n: i64) {
    var seed: u64 = 12345;
    var i = 0;
    while i < n {
        seed = seed * 6364136223846793005 + 1442695040888963407;
        let len = ((seed >> 33) % 9) as i64 + 1;
        var k = 0;
        while k < len && i < n {
            seed = seed * 6364136223846793005 + 1442695040888963407;
            buf[i] = ((seed >> 40) % 26) as u8 + 'a';
            i += 1;
            k += 1;
        }
        if i < n {
            if (seed >> 20) % 11 == 0 { buf[i] = '\n'; } else { buf[i] = ' '; }
            i += 1;
        }
    }
    buf[n] = 0;
}

fn count_words(s: *u8) i64 {
    var words = 0;
    var in_word = false;
    var i = 0;
    while s[i] != 0 {
        let c = s[i];
        if c == ' ' || c == '\n' || c == '\t' {
            in_word = false;
        } else if !in_word {
            in_word = true;
            words += 1;
        }
        i += 1;
    }
    return words;
}

fn count_lines(s: *u8, n: i64) i64 {
    var lines = 0;
    for i in 0..n {
        if s[i] == '\n' { lines += 1; }
    }
    return lines;
}

fn histogram(s: *u8, n: i64) {
    for i in 0..n { hist[s[i] as i64] += 1; }
}

fn swap_case(s: *u8, n: i64) {
    for i in 0..n {
        let c = s[i];
        if c >= 'a' && c <= 'z' {
            s[i] = c - 32;
        } else if c >= 'A' && c <= 'Z' {
            s[i] = c + 32;
        }
    }
}

fn count_matches(s: *u8, n: i64, pat: *u8) i64 {
    let m = strlen(pat);
    var found = 0;
    var i = 0;
    while i + m <= n {
        var k = 0;
        while k < m && s[i + k] == pat[k] { k += 1; }
        if k == m { found += 1; }
        i += 1;
    }
    return found;
}

fn checksum(s: *u8, n: i64) u64 {
    var h: u64 = 14695981039346656037;
    for i in 0..n { h = (h ^ (s[i] as u64)) * 1099511628211; }
    return h;
}

fn main() {
    let buf: *u8 = alloc(SIZE + 1);
    fill_text(buf, SIZE);
    var words = 0;
    var lines = 0;
    var matches = 0;
    var h: u64 = 0;
    for r in 0..ROUNDS {
        words += count_words(buf);
        lines += count_lines(buf, SIZE);
        histogram(buf, SIZE);
        matches += count_matches(buf, SIZE, "the") + count_matches(buf, SIZE, "QU");
        h ^= checksum(buf, SIZE);
        swap_case(buf, SIZE);
    }
    println(words, " ", lines, " ", matches, " ", h);
    println(hist['a' as i64], " ", hist['Z' as i64], " ", hist[' ' as i64]);
    free(buf);
}
