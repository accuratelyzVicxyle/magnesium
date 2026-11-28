// A check made by a loop condition covers the body only for the same index value.
fn main() i64 {
    var text: [6]u8 = ['a', 'b', 'c', ' ', 'd', 'e'];
    let s = text[..];
    var i = 0;
    while i < s.len && s[i] != ' ' {     // the body reuses this check of s[i]
        print_char(s[i]);
        i += 1;
    }
    println(" ", i);
    while s[i] != 'z' {                  // runs off the end: no 'z' in the text
        i += 1;
        print(s[i], " ");
    }
    println("not reached");
    return 0;
}
