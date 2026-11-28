// std/hash: FNV-1a, CRC-32, SHA-256 and MD5 against published test vectors and
// padding-boundary lengths, one-shot versus streamed in uneven pieces.
import "std/hash";
import "std/encode";
import "std/rand";

fn show(label: *u8, d: *u8, n: i64) {
    var hx: [65]u8;
    let hp: *u8 = &hx;
    hex_encode(d, n, hp);
    println(label, " ", hp);
}

fn sha_hex(label: *u8, s: *u8) {
    var d: [32]u8;
    hash_sha256(s, strlen(s), &d);
    show(label, &d, 32);
}

fn md5_hex(label: *u8, s: *u8) {
    var d: [16]u8;
    hash_md5(s, strlen(s), &d);
    show(label, &d, 16);
}

fn main() i64 {
    // FNV-1a 64 and CRC-32 check values
    print("fnv1a64: ");
    print_hex(hash_fnv1a64_str(""));
    print(" ");
    print_hex(hash_fnv1a64_str("a"));
    print(" ");
    print_hex(hash_fnv1a64_str("foobar"));
    println("");
    print("crc32: ");
    print_hex(hash_crc32("", 0) as u64);
    print(" ");
    print_hex(hash_crc32("123456789", 9) as u64);
    print(" ");
    print_hex(hash_crc32("The quick brown fox jumps over the lazy dog", 43) as u64);
    println("");
    var c: u32 = 0;
    c = hash_crc32_update(c, "1234", 4);
    c = hash_crc32_update(c, "", 0);
    c = hash_crc32_update(c, "56789", 5);
    print("crc32 in pieces: ");
    print_hex(c as u64);
    println("");

    // SHA-256 (FIPS 180-4 examples) and MD5 (RFC 1321 test suite)
    sha_hex("sha256('')", "");
    sha_hex("sha256('abc')", "abc");
    sha_hex("sha256(448 bits)", "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq");
    sha_hex("sha256(896 bits)", "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu");
    md5_hex("md5('')", "");
    md5_hex("md5('a')", "a");
    md5_hex("md5('abc')", "abc");
    md5_hex("md5('message digest')", "message digest");
    md5_hex("md5(a-z)", "abcdefghijklmnopqrstuvwxyz");
    md5_hex("md5(A-Za-z0-9)", "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789");
    md5_hex("md5(8x1234567890)", "12345678901234567890123456789012345678901234567890123456789012345678901234567890");

    // one million 'a', fed 1000 bytes at a time
    var block: [1000]u8;
    mem_fill(&block, 'a', 1000);
    var s = Sha256.new();
    var m = Md5.new();
    for i in 0..1000 {
        s.update(&block, 1000);
        m.update(&block, 1000);
    }
    var d: [32]u8;
    s.final(&d);
    show("sha256(1M x 'a')", &d, 32);
    m.final(&d);
    show("md5(1M x 'a')", &d, 16);

    // every length around the padding boundaries; one-shot and streamed must agree
    let data: *u8 = alloc(300);
    defer free(data);
    for i in 0..300 { data[i] = (i * 31 + 7) as u8; }
    let lens: [12]i64 = [1, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129];
    var rng = Rng.new(5);
    var agree = true;
    for li in 0..12 {
        let n = lens[li];
        var one: [32]u8;
        hash_sha256(data, n, &one);
        print("len ", n, ": ");
        show("sha256", &one, 32);
        var m1: [16]u8;
        hash_md5(data, n, &m1);
        print("len ", n, ": ");
        show("md5", &m1, 16);
        for trial in 0..20 {
            var h = Sha256.new();
            var g = Md5.new();
            var off = 0;
            var crc: u32 = 0;
            while off < n {
                var k = rng.below(70) as i64;
                if k > n - off { k = n - off; }
                h.update(data + off, k);
                g.update(data + off, k);
                crc = hash_crc32_update(crc, data + off, k);
                off += k;
            }
            var two: [32]u8;
            h.final(&two);
            if !mem_eq(&one, &two, 32) { agree = false; }
            g.final(&two);
            if !mem_eq(&m1, &two, 16) { agree = false; }
            if crc != hash_crc32(data, n) { agree = false; }
        }
    }
    println("streamed equals one-shot: ", agree);
    print("crc32(300 bytes) ");
    print_hex(hash_crc32(data, 300) as u64);
    print(" fnv1a64(300 bytes) ");
    print_hex(hash_fnv1a64(data, 300));
    println("");

    // reusing a state after init
    s.init();
    s.update("abc", 3);
    s.final(&d);
    show("reused sha256('abc')", &d, 32);
    return 0;
}
