enum Tok { Plus, Minus, Star, Num = 10, End }

fn name(t: i32) *u8 {
    match t {
        Tok.Plus => { return "plus"; }
        Tok.Minus, Tok.Star => { return "minus-or-star"; }
        Tok.Num => { return "num"; }
        else => { return "other"; }
    }
}

fn classify(c: u8) i64 {
    var kind = 0;
    match c {
        'a', 'e', 'i', 'o', 'u' => { kind = 1; }
        ' ', '\n', '\t' => { kind = 2; }
        '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' => { kind = 3; }
    }
    return kind;
}

fn main() i64 {
    println(name(Tok.Plus), " ", name(Tok.Star), " ", name(Tok.Num), " ", name(Tok.End), " ", name(99));
    let text = "hello 42 you\n";
    var counts: [4]i64;
    var i = 0;
    while text[i] != 0 {
        counts[classify(text[i])] += 1;
        i += 1;
    }
    println(counts[0], " ", counts[1], " ", counts[2], " ", counts[3]);
    let big: u64 = 5000000000;
    match big {
        5000000000 => { println("big ok"); }
        else => { println("big wrong"); }
    }
    match true {
        false => { println("no"); }
        true => { println("yes"); }
    }
    for n in 0..6 {
        match n % 3 {
            0 => { if n == 3 { continue; } print("fizz "); }
            1 => { defer print("! "); print("one"); }
            else => { break; }
        }
    }
    println("");
    return 0;
}
