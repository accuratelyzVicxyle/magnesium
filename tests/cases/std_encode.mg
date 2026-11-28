// std/encode: hex and Base64 (RFC 4648 test vectors), round trips, and error reporting.
import "std/encode";

fn b64(s: *u8) {
    var out: [64]u8;
    let o: *u8 = &out;
    let n = base64_encode(s, strlen(s), o);
    print("'", o, "'(", n, ") ");
}

fn b64url(p: *u8, n: i64) {
    var out: [64]u8;
    let o: *u8 = &out;
    base64_url_encode(p, n, o);
    print("'", o, "' ");
}

fn dec(kind: u8, s: *u8) {
    var out: [64]u8;
    var err = -1;
    var r = 0;
    if kind == 'b' { r = base64_decode(s, strlen(s), &out, &err); }
    else if kind == 'u' { r = base64_url_decode(s, strlen(s), &out, &err); }
    else { r = hex_decode(s, strlen(s), &out, &err); }
    print_char(kind);
    print(" '", s, "' -> ");
    if r < 0 {
        println("error at ", err);
    } else {
        var hx: [130]u8;
        let hp: *u8 = &hx;
        hex_encode(&out, r, hp);
        println(r, " bytes ", hp);
    }
}

fn main() i64 {
    // RFC 4648 section 10
    b64("");
    b64("f");
    b64("fo");
    b64("foo");
    b64("foob");
    b64("fooba");
    b64("foobar");
    println("");
    let raw: [6]u8 = [0xfb, 0xff, 0xfe, 0x3e, 0x3f, 0x00];
    b64url(&raw, 0);
    b64url(&raw, 1);
    b64url(&raw, 2);
    b64url(&raw, 3);
    b64url(&raw, 6);
    var std: [16]u8;
    let sp: *u8 = &std;
    base64_encode(&raw, 6, sp);
    println("std: ", sp);
    println("lengths: ", base64_encoded_len(0), " ", base64_encoded_len(1), " ", base64_encoded_len(3), " ",
            base64_encoded_len(4), " max decoded ", base64_decoded_max(8), " ", base64_decoded_max(6));

    // hex
    var hx: [16]u8;
    let hp: *u8 = &hx;
    println(hex_encode(&raw, 6, hp), " ", hp);
    hex_encode_upper(&raw, 6, hp);
    println(hp, " empty '", hex_encoded_len(0), "'");
    hex_encode(&raw, 0, hp);
    println("'", hp, "'");

    // decoding, valid and invalid
    dec('b', "Zm9vYmFy");
    dec('b', "Zm9vYg==");
    dec('b', "Zm9vYmE=");
    dec('b', "");
    dec('b', "Zm9vYg");     // missing padding
    dec('b', "Zm9vYg=");    // short padding
    dec('b', "Zm9v=Zm9");   // padding in the middle
    dec('b', "Zm9vYmFy=");  // too much padding
    dec('b', "Z===");       // a single data character
    dec('b', "Zm9 vYg==");  // whitespace is not allowed
    dec('b', "Zm9v-_8=");   // URL alphabet in standard Base64
    dec('b', "QR==");       // unused bits that are not zero are accepted
    dec('u', "-_8");
    dec('u', "-_8=");
    dec('u', "Zm9vYg");
    dec('u', "Zm9vYg==");
    dec('u', "Zm9vY");      // a single trailing character
    dec('u', "+/8=");       // standard alphabet in URL-safe Base64
    dec('h', "00ff7Fa0");
    dec('h', "");
    dec('h', "abc");
    dec('h', "0g");
    dec('h', "12 34");

    // round trips for every length up to 300 and every byte value
    let data: *u8 = alloc(300);
    let text: *u8 = alloc(hex_encoded_len(300) + 1); // the longer of the two encodings
    let back: *u8 = alloc(base64_decoded_max(base64_encoded_len(300)));
    defer free(data);
    defer free(text);
    defer free(back);
    for i in 0..300 { data[i] = (i * 167 + 13) as u8; }
    var ok = true;
    for n in 0..301 {
        var err = -1;
        let tl = base64_encode(data, n, text);
        if tl != base64_encoded_len(n) || strlen(text) != tl { ok = false; }
        if base64_decode(text, tl, back, &err) != n || !mem_eq(back, data, n) { ok = false; }
        let ul = base64_url_encode(data, n, text);
        if base64_url_decode(text, ul, back, &err) != n || !mem_eq(back, data, n) { ok = false; }
        let hl = hex_encode(data, n, text);
        if hex_decode(text, hl, back, &err) != n || !mem_eq(back, data, n) { ok = false; }
        if err != -1 { ok = false; }
    }
    println("round trips ok: ", ok);
    return 0;
}
