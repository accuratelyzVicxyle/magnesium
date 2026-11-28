// mgdis - output helpers.
//
// Everything mgdis prints goes through these, so the current column is always
// known and tables and disassembly listings can be aligned without a format
// string facility.

var dout_col: i64;

fn dout_c(c: u8) {
    print_char(c);
    if c == '\n' { dout_col = 0; } else { dout_col += 1; }
}

fn dout_s(s: *u8) {
    var i = 0;
    while s[i] != 0 {
        dout_c(s[i]);
        i += 1;
    }
}

fn dout_nl() { dout_c('\n'); }

// Spaces up to column `col`; always at least `min` of them.
fn dout_pad(col: i64, min: i64) {
    var n = min;
    if col - dout_col > n { n = col - dout_col; }
    for i in 0..n { dout_c(' '); }
}

fn dout_hexdigit(d: u64) u8 {
    if d < 10 { return d as u8 + '0'; }
    return (d - 10) as u8 + 'a';
}

// Hexadecimal without a prefix, at least `width` digits.
fn dout_hexw(v: u64, width: i64) {
    var buf: [16]u8 = undefined;
    var n = 0;
    var x = v;
    loop {
        buf[n] = dout_hexdigit(x & 15);
        n += 1;
        x >>= 4;
        if x == 0 { break; }
    }
    for i in n..width { dout_c('0'); }
    while n > 0 {
        n -= 1;
        dout_c(buf[n]);
    }
}

fn dout_hex(v: u64) { dout_hexw(v, 1); }

fn dout_0x(v: u64) {
    dout_s("0x");
    dout_hexw(v, 1);
}

// Signed hexadecimal: -0x10, 0x7f.
fn dout_shex(v: i64) {
    if v < 0 {
        dout_c('-');
        dout_0x(0 - v as u64);
    } else {
        dout_0x(v as u64);
    }
}

fn dout_udec(v: u64) {
    var buf: [24]u8 = undefined;
    var n = 0;
    var x = v;
    loop {
        let q = x / 10;
        buf[n] = (x - q * 10) as u8 + '0';
        n += 1;
        x = q;
        if x == 0 { break; }
    }
    while n > 0 {
        n -= 1;
        dout_c(buf[n]);
    }
}

fn dout_dec(v: i64) {
    if v < 0 {
        dout_c('-');
        dout_udec(0 - v as u64);
    } else {
        dout_udec(v as u64);
    }
}

// A string, then spaces up to `width` columns in total (at least one space).
fn dout_cell(s: *u8, width: i64) {
    let start = dout_col;
    dout_s(s);
    dout_pad(start + width, 1);
}

fn dout_cell_0x(v: u64, width: i64) {
    let start = dout_col;
    dout_0x(v);
    dout_pad(start + width, 1);
}

fn dout_cell_dec(v: i64, width: i64) {
    let start = dout_col;
    dout_dec(v);
    dout_pad(start + width, 1);
}

// Decimal, right-aligned in `width` columns.
fn dout_rdec(v: i64, width: i64) {
    var digits = 1;
    var x = v;
    if x < 0 {
        digits += 1;
        x = 0 - x;
    }
    while x >= 10 {
        digits += 1;
        x /= 10;
    }
    for i in digits..width { dout_c(' '); }
    dout_dec(v);
}
