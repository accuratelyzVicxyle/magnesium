// assert(cond): does nothing when the condition holds, stops the program when it does not.
struct Stack { items: [4]i64, top: i64 }

fn Stack.push(self: *Stack, v: i64) {
    assert(self.top < 4);
    self.items[self.top] = v;
    self.top += 1;
}

fn Stack.pop(self: *Stack) i64 {
    assert(self.top > 0);
    self.top -= 1;
    return self.items[self.top];
}

fn checked_div(a: i64, b: i64) i64 {
    assert(b != 0);
    return a / b;
}

fn main() i64 {
    assert(true);
    assert(1 + 1 == 2);
    assert(!(3 < 2) && (2 < 3 || false));
    var st: Stack;
    for i in 0..4 {
        st.push(i * i);
        assert(st.top == i + 1);
    }
    var sum = 0;
    while st.top > 0 { sum += st.pop(); }
    assert(sum == 14);
    println(sum, " ", checked_div(84, 2));
    let s: []u8 = "assert";
    assert(s.len == 6 && s[0] == 'a');
    println("all assertions held; popping an empty stack now");
    println(st.pop());
    println("not reached");
    return 0;
}
