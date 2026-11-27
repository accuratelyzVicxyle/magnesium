fn trace(s: *u8) { print(s, " "); }

fn early(n: i64) i64 {
    defer trace("d1");
    if n > 0 {
        defer trace("d2");
        if n > 1 { return 2; }
        trace("body");
    }
    defer trace("d3");
    return 1;
}

fn loops() {
    for i in 0..4 {
        defer print("end", i, " ");
        if i == 1 { continue; }
        if i == 3 { break; }
        print("it", i, " ");
    }
    println("");
}

fn shadow() {
    let x = 1;
    defer println("deferred x=", x);
    let x = 2;
    print("x=", x, " ");
}

fn counted() i64 {
    var n = 10;
    defer n += 100;   // runs after the return value is fixed
    return n;
}

fn main() {
    println("-> ", early(0));
    println("-> ", early(1));
    println("-> ", early(2));
    loops();
    shadow();
    {
        defer { trace("block"); println(""); }
        trace("inside");
    }
    println(counted());
}
