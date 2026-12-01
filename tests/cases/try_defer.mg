// try and errdefer with defer, loops and nested scopes. Every scenario is written twice:
// with `try` / `errdefer`, and by hand with `if` and explicit clean-up. For every failure
// point both must leave the same trace and return the same value.

var trace: [2048]u8;
var trace_len: i64;

fn log(s: *u8) {
    let n = strlen(s);
    mem_copy(&trace[trace_len], s, n);
    trace_len += n;
    trace[trace_len] = ' ';
    trace_len += 1;
}

fn logn(s: *u8, i: i64) {
    var tmp: [32]u8;
    format(&tmp, "{}{}", s, i);
    log(&tmp);
}

var fail_at: i64; // the step that fails (-1: none)
var steps: i64;

// Step number `steps`: fails with -(10 + step) when it is the chosen one.
fn step() i64 {
    let s = steps;
    steps += 1;
    logn("s", s);
    if s == fail_at { return -(10 + s); }
    return s;
}

fn step_ok() bool { return step() >= 0; }

fn step_ptr() *u8 {
    if step() < 0 { return null; }
    return "ptr";
}

// ---- 1. defers and errdefers in one scope and a nested one

fn order_try() i64 {
    defer log("d1");
    errdefer log("e1");
    let a = try step();
    {
        errdefer log("e2");
        defer log("d2");
        try step();
        errdefer log("e3");
    }
    errdefer log("e4");
    defer log("d3");
    let b = try step();
    return a + b;
}

fn order_hand() i64 {
    let a = step();
    if a < 0 {
        log("e1");
        log("d1");
        return a;
    }
    {
        let r = step();
        if r < 0 {
            log("d2");
            log("e2");
            log("e1");
            log("d1");
            return r;
        }
        log("d2");
    }
    let b = step();
    if b < 0 {
        log("d3");
        log("e4");
        log("e1");
        log("d1");
        return b;
    }
    log("d3");
    log("d1");
    return a + b;
}

// ---- 2. loops: break and continue run defers but never errdefers

fn loop_hand() i64 {
    var total = 0;
    for i in 0..5 {
        if i == 1 {
            logn("d", i);
            continue;
        }
        if i == 4 {
            logn("d", i);
            break;
        }
        let r = step();
        if r < 0 {
            logn("d", i);
            logn("e", i);
            log("fn-end");
            return r;
        }
        total += r;
        logn("d", i);
    }
    var j = 0;
    while j < 2 {
        j += 1;
        if !step_ok() {
            log("we");
            log("fn-end");
            return 0; // the `else 0` of loop_try
        }
    }
    log("fn-end");
    return total;
}

// (a failed bool cannot pass on as an i64 by itself: `else 0` says what to return)
fn loop_try() i64 {
    var total = 0;
    defer log("fn-end");
    for i in 0..5 {
        errdefer logn("e", i);
        defer logn("d", i);
        if i == 1 { continue; }
        if i == 4 { break; }
        total += try step();
    }
    var j = 0;
    while j < 2 {
        errdefer log("we");
        j += 1;
        if try step_ok() else 0 { continue; }
    }
    return total;
}

// ---- 3. nested scopes: an if inside a loop inside a block

fn nested_try() i64 {
    errdefer log("outer");
    var sum = 0;
    {
        defer log("block");
        for i in 0..3 {
            if i != 1 {
                errdefer logn("if", i);
                defer logn("ifd", i);
                sum += try step() * 10;
            } else {
                let p = try step_ptr() else -99;
                sum += strlen(p);
            }
        }
    }
    return sum;
}

fn nested_hand() i64 {
    var sum = 0;
    {
        for i in 0..3 {
            if i != 1 {
                let r = step();
                if r < 0 {
                    logn("ifd", i);
                    logn("if", i);
                    log("block");
                    log("outer");
                    return r;
                }
                sum += r * 10;
                logn("ifd", i);
            } else {
                let p = step_ptr();
                if p == null {
                    log("block");
                    log("outer");
                    return -99;
                }
                sum += strlen(p);
            }
        }
        log("block");
    }
    return sum;
}

// ---- 4. the value is fixed before the defers run; try inside an expression

fn fixed_try() i64 {
    var v = 100;
    defer v = 0;
    errdefer logn("v", v);
    v += try step();
    return v + (try step()) * (try step());
}

fn fixed_hand() i64 {
    var v = 100;
    let a = step();
    if a < 0 {
        logn("v", v);
        return a;
    }
    v += a;
    let b = step();
    if b < 0 {
        logn("v", v);
        return b;
    }
    let c = step();
    if c < 0 {
        logn("v", v);
        return c;
    }
    return v + b * c;
}

// ---- 5. bool and pointer functions pass their failure on

fn ok_chain_try() bool {
    errdefer log("bool-err");
    try step_ok();
    try step_ok();
    return true;
}

fn ok_chain_hand() bool {
    if !step_ok() {
        log("bool-err");
        return false;
    }
    if !step_ok() {
        log("bool-err");
        return false;
    }
    return true;
}

fn ptr_chain_try() *u8 {
    defer log("ptr-d");
    let a = try step_ptr();
    try step_ptr();
    return a;
}

fn ptr_chain_hand() *u8 {
    let a = step_ptr();
    if a == null {
        log("ptr-d");
        return null;
    }
    if step_ptr() == null {
        log("ptr-d");
        return null;
    }
    log("ptr-d");
    return a;
}

// ---- 6. a struct result: only with `else`

struct Res { code: i64, text: *u8 }

fn res_try() Res {
    errdefer log("res-err");
    let a = try step() else Res { code: -1, text: "first" };
    let b = try step() else Res { code: -2, text: "second" };
    return Res { code: a + b, text: "ok" };
}

fn res_hand() Res {
    let a = step();
    if a < 0 {
        log("res-err");
        return Res { code: -1, text: "first" };
    }
    let b = step();
    if b < 0 {
        log("res-err");
        return Res { code: -2, text: "second" };
    }
    return Res { code: a + b, text: "ok" };
}

// ---- running them

var mismatches: i64;

fn compare(name: *u8, fa: i64, r1: i64, r2: i64, t1: *u8, n1: i64, t2: *u8, n2: i64) {
    let same = r1 == r2 && n1 == n2 && mem_eq(t1, t2, n1);
    let shown: []u8 = t1[0..n1];
    printfln("{:<8} fail@{:<2} -> {:>4}  {}{}", name, fa, r1, shown, if_str(same, "", "  MISMATCH"));
    if !same {
        mismatches += 1;
        let other: []u8 = t2[0..n2];
        printfln("    by hand: {:>4}  {}", r2, other);
    }
}

fn if_str(c: bool, a: *u8, b: *u8) *u8 {
    if c { return a; }
    return b;
}

var saved: [2048]u8;

// Run scenario `k` with try (first) and by hand (second) for one failure point.
fn run(name: *u8, k: i64, fa: i64) {
    var r: [2]i64;
    var n1 = 0;
    for pass in 0..2 {
        fail_at = fa;
        steps = 0;
        trace_len = 0;
        let hand = pass == 1;
        var v: i64 = 0;
        match k {
            1 => { if hand { v = order_hand(); } else { v = order_try(); } }
            2 => { if hand { v = loop_hand(); } else { v = loop_try(); } }
            3 => { if hand { v = nested_hand(); } else { v = nested_try(); } }
            4 => { if hand { v = fixed_hand(); } else { v = fixed_try(); } }
            5 => {
                var b: bool;
                if hand { b = ok_chain_hand(); } else { b = ok_chain_try(); }
                v = b as i64;
            }
            6 => {
                var p: *u8;
                if hand { p = ptr_chain_hand(); } else { p = ptr_chain_try(); }
                v = (p != null) as i64;
            }
            7 => {
                var res: Res;
                if hand { res = res_hand(); } else { res = res_try(); }
                v = res.code;
                log(res.text);
            }
        }
        r[pass] = v;
        if pass == 0 {
            mem_copy(&saved, &trace, trace_len);
            n1 = trace_len;
        }
    }
    compare(name, fa, r[0], r[1], &saved, n1, &trace, trace_len);
}

fn main() {
    let names: [7]*u8 = ["order", "loop", "nested", "fixed", "bool", "ptr", "struct"];
    for k in 1..=7 {
        for fa in -1..6 { run(names[k - 1], k, fa); }
    }
    printfln("mismatches: {}", mismatches);
}
