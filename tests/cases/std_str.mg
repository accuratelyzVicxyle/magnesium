// std/str: C-string helpers, number parsing and formatting, StrSplit, StrBuf.
import "std/str";

fn show_split(sp: *StrSplit) {
    var v: StrView;
    print("[");
    var first = true;
    while sp.next(&v) {
        if !first { print(","); }
        first = false;
        print("'");
        print_bytes(v.ptr, v.len);
        print("'");
    }
    println("]");
}

fn parse_u(s: *u8) {
    var v: u64 = 12345;
    let n = str_parse_u64(s, &v);
    println("u64 '", s, "' -> ", n, " ", v);
}

fn parse_i(s: *u8) {
    var v: i64 = 12345;
    let n = str_parse_i64(s, &v);
    println("i64 '", s, "' -> ", n, " ", v);
}

fn parse_h(s: *u8) {
    var v: u64 = 12345;
    let n = str_parse_hex(s, &v);
    println("hex '", s, "' -> ", n, " ", v);
}

fn parse_f(s: *u8) {
    var v = 12345.0;
    let n = str_parse_f64(s, &v);
    var b: [STR_FIXED_CAP]u8;
    let bp: *u8 = &b;
    str_fmt_hex(bp, str_f64_bits(v), 16);
    print("f64 '", s, "' -> ", n, " bits ", bp, " = ");
    str_fmt_float(bp, v);
    println(bp);
}

fn main() i64 {
    // copy / concat with truncation
    var small: [8]u8;
    let sp: *u8 = &small;
    println(str_copy(sp, 8, "hello"), " '", sp, "'");
    println(str_copy(sp, 8, "hello, world"), " '", sp, "'");
    str_copy(sp, 8, "ab");
    println(str_concat(sp, 8, "cd"), " '", sp, "'");
    println(str_concat(sp, 8, "efghij"), " '", sp, "'");
    println(str_copy(sp, 0, "xyz"), " '", sp, "'");
    let d = str_dup("duplicate");
    println(d, " ", strlen(d));
    free(d);
    let d2 = str_dup_n("abcdef", 3);
    println(d2);
    free(d2);

    // comparing
    println(str_cmp("abc", "abd"), " ", str_cmp("abd", "abc"), " ", str_cmp("abc", "abc"), " ",
            str_cmp("ab", "abc"), " ", str_cmp("abc", "ab"), " ", str_cmp("", ""), " ", str_cmp("\xff", "a"));
    println(str_cmp_n("abcX", "abcY", 3), " ", str_cmp_n("abcX", "abcY", 4), " ", str_cmp_n("a", "b", 0));
    println(str_eq_nocase("Hello", "hELLO"), " ", str_eq_nocase("Hello", "Hell"), " ", str_eq_nocase("", ""));
    println(str_starts_with("magnesium", "mag"), " ", str_starts_with("mag", "magnesium"), " ", str_starts_with("x", ""));
    println(str_ends_with("file.mg", ".mg"), " ", str_ends_with("mg", "file.mg"), " ", str_ends_with("abc", ""));

    // searching
    println(str_find_char("hello", 'l'), " ", str_rfind_char("hello", 'l'), " ", str_find_char("hello", 'z'), " ",
            str_rfind_char("", 'a'));
    println(str_find("the cat sat on the mat", "at"), " ", str_find("aaab", "aab"), " ", str_find("abc", ""), " ",
            str_find("abc", "abcd"), " ", str_find("", "a"), " ", str_find("mississippi", "issip"));
    println(str_count_char("mississippi", 's'), " ", str_count_char("", 's'));

    // case and trimming
    var word: [32]u8;
    let wp: *u8 = &word;
    str_copy(wp, 32, "Hello, World 42!");
    println(str_upper(wp), " ", str_lower(wp));
    println(char_upper('a'), " ", char_lower('Z'), " ", char_upper('1'), " ", char_is_digit('7'), " ", char_is_alpha('_'),
            " ", char_is_alnum('q'), " ", char_is_space('\t'), " ", char_is_space('x'), " ", char_is_upper('Q'), " ",
            char_is_lower('Q'));
    println(char_hex_value('0'), " ", char_hex_value('f'), " ", char_hex_value('C'), " ", char_hex_value('g'));
    str_copy(wp, 32, "  \t padded text \n ");
    println("'", str_trim(wp), "'");
    str_copy(wp, 32, "   ");
    println("'", str_trim(wp), "' '", str_trim_start("  x "), "'");
    str_copy(wp, 32, "x  ");
    println("'", str_trim_end(wp), "'");

    // splitting without allocation
    var s1 = StrSplit.new("a,b,,c", ',');
    show_split(&s1);
    var s2 = StrSplit.new("", ',');
    show_split(&s2);
    var s3 = StrSplit.new(",lead,trail,", ',');
    show_split(&s3);
    var s4 = StrSplit.words("  the quick\tbrown \n fox  ");
    show_split(&s4);
    var s5 = StrSplit.words("   ");
    show_split(&s5);
    var s6 = StrSplit.new("key=value", '=');
    var kv: StrView;
    s6.next(&kv);
    var kbuf: [4]u8;
    let kb: *u8 = &kbuf;
    println(kv.eq("key"), " ", kv.eq("ke"), " ", kv.eq("keys"), " ", kv.copy_to(kb, 4), " '", kb, "'");
    s6.next(&kv);
    let vd = kv.dup();
    println(vd, " ", StrView.of("four").len);
    free(vd);

    // integer parsing
    parse_u("0");
    parse_u("18446744073709551615");
    parse_u("18446744073709551616");
    parse_u("99999999999999999999");
    parse_u("000123abc");
    parse_u("abc");
    parse_u("");
    parse_i("-9223372036854775808");
    parse_i("9223372036854775807");
    parse_i("9223372036854775808");
    parse_i("-9223372036854775809");
    parse_i("+17 apples");
    parse_i("-0");
    parse_i("-");
    parse_h("ff");
    parse_h("0xDeadBeef");
    parse_h("0xffffffffffffffff");
    parse_h("0x10000000000000000");
    parse_h("0x");
    parse_h("0xg");
    parse_h("zz");

    // float parsing
    parse_f("0");
    parse_f("-0.0");
    parse_f("3.14159");
    parse_f("1e10");
    parse_f("-2.5E-3");
    parse_f(".5");
    parse_f("5.");
    parse_f("1e");
    parse_f("0.1");
    parse_f("123456789012345678901234567890");
    parse_f("1.7976931348623157e308");
    parse_f("1e309");
    parse_f("4.9406564584124654e-324");
    parse_f("2.2250738585072014e-308");
    parse_f("1e-400");
    parse_f("inf");
    parse_f("-Infinity");
    parse_f("nan");
    parse_f("x1");
    // exactly halfway between two doubles: ties go to the even one
    parse_f("9007199254740993");
    parse_f("9007199254740993.000000000000000000000000000001");
    parse_f("2.4703282292062327208828439643411068618252990130716238221279284125033775363510437593264991818081799618989828234772285886546332835517796989819938739800539093906315035659515570226392290858392449105184435931802849936536152500319370457678249219365623669863658480757001585769269903706311928279558551332927834338409351978015531246597263579574622766465272827220056374006485499977096599470454020828166226237857393450736339007967761930577506740176324673600968951340535537458516661134223766678604162159680461914467291840300530057530849048765391711386591646239524912623653881879636239373280423891018672348497668235089863388587925628302755995657524455507255189313690836254779186948667994968324049705821028513185451396213837722826145437693412532098591327667236328125e-324");
    parse_f("1.797693134862315807937289714053034150799341327100378269361737789804449682927647509466490179775872070963302864166928879109465555478519404026306574886715058206819089020007083836762738548458177115317644757302700698555713669596228429148198608349364752927190741684443655107043427115596995080930428801779041744977919999999999999999e308");

    // integer formatting
    var nb: [STR_FIXED_CAP]u8;
    let np: *u8 = &nb;
    let ivals: [7]i64 = [0, 1, -1, 1234567890, -9876543210, 9223372036854775807, -9223372036854775807 - 1];
    for i in 0..7 {
        let n = str_fmt_i64(np, ivals[i]);
        print(np, "(", n, ") ");
    }
    println("");
    str_fmt_u64(np, 18446744073709551615);
    print(np, " ");
    str_fmt_u64(np, 0);
    println(np);
    str_fmt_hex(np, 0, 0);
    print(np, " ");
    str_fmt_hex(np, 255, 0);
    print(np, " ");
    str_fmt_hex(np, 255, 8);
    print(np, " ");
    str_fmt_hex(np, 0xffffffffffffffff, 0);
    print(np, " ");
    str_fmt_hex(np, 0x123, 20);
    println(np);

    // float formatting: exact decimal value, rounded half to even
    let fvals: [12]f64 = [0.0, -0.0, 0.125, 0.375, 2.5, -1.005, 1e-7, 123456.789, 1e21, 5e-324,
                          1.7976931348623157e308, 0.1];
    let fdig: [12]i64 = [0, 2, 2, 2, 0, 2, 7, 3, 1, 3, 0, 30];
    for i in 0..12 {
        str_fmt_fixed(np, fvals[i], fdig[i]);
        println("fixed(", fdig[i], ") ", np);
    }
    let gvals: [8]f64 = [0.0, -0.0, 2.0, 0.5, 3.14159265, -12.25, -0.0000001, 1e20];
    for i in 0..8 {
        str_fmt_float(np, gvals[i]);
        print(np, " ");
    }
    println("");
    var inf = 0.0;
    str_parse_f64("inf", &inf);
    str_fmt_fixed(np, inf, 2);
    print(np, " ");
    str_fmt_fixed(np, -inf, 2);
    print(np, " ");
    str_fmt_fixed(np, inf - inf, 2);
    println(np);

    // StrBuf
    var b = StrBuf.new();
    println("empty: '", b.str(), "' ", b.len());
    b.append_str("n=");
    b.append_int(-42);
    b.append_char(' ');
    b.append_uint(18446744073709551615);
    b.append_str(" 0x");
    b.append_hex(48879, 8);
    b.append_char(' ');
    b.append_fixed(2.0 / 3.0, 4);
    b.append_char(' ');
    b.append_float(0.25);
    b.append_bytes("xyzzy", 2);
    println(b.str(), " ", b.len());
    b.truncate(4);
    println(b.str());
    b.clear();
    println("cleared: '", b.str(), "' ", b.len());
    // many appends: growth across many reallocations
    var total = 0;
    for i in 0..20000 {
        b.append_int(i);
        b.append_char(',');
    }
    let s = b.str();
    for i in 0..b.len() { total += s[i] as i64; }
    println("grown: ", b.len(), " ", strlen(s), " ", total, " cap>=len: ", b.cap > b.len());
    var split = StrSplit.new(s, ',');
    var piece: StrView;
    var pieces = 0;
    var sum = 0;
    while split.next(&piece) {
        var v: i64 = 0;
        var t: [24]u8;
        let tp: *u8 = &t;
        piece.copy_to(tp, 24);
        if str_parse_i64(tp, &v) > 0 { sum += v; }
        pieces += 1;
    }
    println("pieces ", pieces, " sum ", sum);
    let owned = b.take();
    println("taken: ", strlen(owned), " builder now ", b.len(), " '", b.str(), "'");
    free(owned);
    b.append_str("reuse");
    println(b.str());
    b.free();
    b.free();
    let empty = b.take();
    println("take of empty: '", empty, "'");
    free(empty);
    return 0;
}
