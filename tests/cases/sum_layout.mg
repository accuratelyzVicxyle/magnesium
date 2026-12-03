// Layout of enums with payloads: tag first, then the payload area aligned for the most
// aligned payload field; each variant's payload laid out like a C struct. The expected numbers
// were checked against the C equivalents, e.g.
//   struct Shape { uint8_t tag; union { double Circle; struct { double w, h; } Rect; } p; };
import "std/option";

enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }
enum Mixed { A(u8, i16), B { x: i32, y: u8 }, C(u8) }
struct Holder { name: *u8, s: Shape, n: i64 }
enum Big { V0(i32), V1, V2, V3, V4, V5, V6, V7, V8, V9, V10, V11, V12, V13, V14, V15, V16, V17, V18, V19, V20, V21, V22,
           V23, V24, V25, V26, V27, V28, V29, V30, V31, V32, V33, V34, V35, V36, V37, V38, V39, V40, V41, V42, V43, V44,
           V45, V46, V47, V48, V49, V50, V51, V52, V53, V54, V55, V56, V57, V58, V59, V60, V61, V62, V63, V64, V65, V66,
           V67, V68, V69, V70, V71, V72, V73, V74, V75, V76, V77, V78, V79, V80, V81, V82, V83, V84, V85, V86, V87, V88,
           V89, V90, V91, V92, V93, V94, V95, V96, V97, V98, V99, V100, V101, V102, V103, V104, V105, V106, V107, V108,
           V109, V110, V111, V112, V113, V114, V115, V116, V117, V118, V119, V120, V121, V122, V123, V124, V125, V126,
           V127, V128, V129, V130, V131, V132, V133, V134, V135, V136, V137, V138, V139, V140, V141, V142, V143, V144,
           V145, V146, V147, V148, V149, V150, V151, V152, V153, V154, V155, V156, V157, V158, V159, V160, V161, V162,
           V163, V164, V165, V166, V167, V168, V169, V170, V171, V172, V173, V174, V175, V176, V177, V178, V179, V180,
           V181, V182, V183, V184, V185, V186, V187, V188, V189, V190, V191, V192, V193, V194, V195, V196, V197, V198,
           V199, V200, V201, V202, V203, V204, V205, V206, V207, V208, V209, V210, V211, V212, V213, V214, V215, V216,
           V217, V218, V219, V220, V221, V222, V223, V224, V225, V226, V227, V228, V229, V230, V231, V232, V233, V234,
           V235, V236, V237, V238, V239, V240, V241, V242, V243, V244, V245, V246, V247, V248, V249, V250, V251, V252,
           V253, V254, V255, V256, V257, V258, V259, V260, V261, V262, V263, V264, V265, V266, V267, V268, V269, V270,
           V271, V272, V273, V274, V275, V276, V277, V278, V279, V280, V281, V282, V283, V284, V285, V286, V287, V288,
           V289, V290, V291, V292, V293, V294, V295, V296, V297, V298, V299 }

fn off(base: *void, field: *void) i64 { return field as i64 - base as i64; }

fn main() {
    println("Shape ", sizeof(Shape));
    var s = Shape.Rect { w: 1.0, h: 2.0 };
    match &s {
        Shape.Rect { w, h } => { println(" w@", off(&s, w), " h@", off(&s, h)); }
        _ => { }
    }
    println("Option[u8] ", sizeof(Option[u8]), " Option[i64] ", sizeof(Option[i64]), " Result[u8, i32] ",
            sizeof(Result[u8, i32]));
    println("Mixed ", sizeof(Mixed));
    var a = Mixed.A(1, 2);
    var b = Mixed.B { x: 3, y: 4 };
    var c = Mixed.C(5);
    match &a {
        Mixed.A(_, q) => { println(" A.b@", off(&a, q)); }
        _ => { }
    }
    match &b {
        Mixed.B { x, y } => { println(" B.x@", off(&b, x), " B.y@", off(&b, y)); }
        _ => { }
    }
    match &c {
        Mixed.C(p) => { println(" C@", off(&c, p)); }
        _ => { }
    }
    println("Option[Holder] ", sizeof(Option[Holder]), " Option[[3]u8] ", sizeof(Option[[3]u8]), " Big ", sizeof(Big));
    // the tag is the variant's index, a u8 (a u16 with more than 256 variants)
    let t = &b as *u8;
    println("tag of B: ", *t, ", of C: ", *(&c as *u8));
    var big = Big.V299;
    println("tag of V299: ", *(&big as *u16));
    // the zero value is the first variant with a zeroed payload
    var z: Option[i64];
    var zs: Shape;
    println(z.is_none(), " ", zs is Shape.Circle(_));
    if zs is Shape.Circle(r) { println(r); }
}
