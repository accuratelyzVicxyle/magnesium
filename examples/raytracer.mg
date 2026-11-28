// A small ray tracer:   magnesium run examples/raytracer.mg [FILE|-] [WIDTH [HEIGHT]]
//
// Renders spheres on a checkered floor with diffuse (Lambert) and specular (Blinn-Phong)
// shading, hard shadows from two point lights and mirror reflections, four rays per pixel,
// and writes a binary PPM image (P6) to FILE, or to standard output when FILE is "-" or
// missing. Default size 640 x 480. The output is identical on every machine: there is no
// randomness, and all the math (sqrt, pow, tan) is Magnesium code with exact IEEE rules.
//
//   magnesium run examples/raytracer.mg scene.ppm 800 600
//   magnesium run examples/raytracer.mg | convert - scene.png     (ImageMagick)
import "std/math";
import "std/fs";

struct Vec3 { x: f64, y: f64, z: f64 }

fn v3(x: f64, y: f64, z: f64) Vec3 { return Vec3 { x: x, y: y, z: z }; }
fn Vec3.add(self: *Vec3, o: Vec3) Vec3 { return v3(self.x + o.x, self.y + o.y, self.z + o.z); }
fn Vec3.sub(self: *Vec3, o: Vec3) Vec3 { return v3(self.x - o.x, self.y - o.y, self.z - o.z); }
fn Vec3.scale(self: *Vec3, s: f64) Vec3 { return v3(self.x * s, self.y * s, self.z * s); }
fn Vec3.mul(self: *Vec3, o: Vec3) Vec3 { return v3(self.x * o.x, self.y * o.y, self.z * o.z); }
fn Vec3.dot(self: *Vec3, o: Vec3) f64 { return self.x * o.x + self.y * o.y + self.z * o.z; }
fn Vec3.cross(self: *Vec3, o: Vec3) Vec3 {
    return v3(self.y * o.z - self.z * o.y, self.z * o.x - self.x * o.z, self.x * o.y - self.y * o.x);
}
fn Vec3.unit(self: *Vec3) Vec3 { return self.scale(1.0 / sqrt(self.dot(*self))); }

struct Material {
    color: Vec3,
    diffuse: f64,      // share of light scattered diffusely
    specular: f64,     // strength of the highlight
    shininess: f64,    // Blinn-Phong exponent: larger is a tighter highlight
    reflect: f64,      // share of light mirrored
    checker: bool,     // alternate color and color2 in 1-unit squares (floor)
    color2: Vec3,
}

struct Sphere { center: Vec3, radius: f64, mat: Material }
struct Light { pos: Vec3, color: Vec3 }

const NSPHERES = 5;
const NLIGHTS = 2;
const MAX_DEPTH = 4;
const EPS = 1.0e-6;

var spheres: [NSPHERES]Sphere;
var lights: [NLIGHTS]Light;
var floor_mat: Material;

fn mat(r: f64, g: f64, b: f64, diffuse: f64, specular: f64, shininess: f64, reflect: f64) Material {
    return Material { color: v3(r, g, b), diffuse: diffuse, specular: specular, shininess: shininess, reflect: reflect };
}

fn build_scene() {
    spheres[0] = Sphere { center: v3(0.0, 1.0, 0.0), radius: 1.0, mat: mat(0.9, 0.9, 0.95, 0.15, 1.0, 200.0, 0.75) };
    spheres[1] = Sphere { center: v3(-2.2, 0.7, 0.9), radius: 0.7, mat: mat(0.85, 0.2, 0.15, 0.85, 0.6, 60.0, 0.1) };
    spheres[2] = Sphere { center: v3(2.1, 0.8, -0.4), radius: 0.8, mat: mat(0.2, 0.45, 0.9, 0.8, 0.8, 120.0, 0.25) };
    spheres[3] = Sphere { center: v3(0.9, 0.35, 1.9), radius: 0.35, mat: mat(0.95, 0.75, 0.2, 0.8, 0.9, 300.0, 0.2) };
    spheres[4] = Sphere { center: v3(-0.9, 0.3, 2.3), radius: 0.3, mat: mat(0.3, 0.8, 0.35, 0.9, 0.4, 40.0, 0.05) };
    lights[0] = Light { pos: v3(-6.0, 8.0, 6.0), color: v3(0.85, 0.82, 0.75) };
    lights[1] = Light { pos: v3(5.0, 5.0, 4.0), color: v3(0.35, 0.38, 0.45) };
    floor_mat = mat(0.9, 0.9, 0.9, 0.9, 0.2, 30.0, 0.2);
    floor_mat.checker = true;
    floor_mat.color2 = v3(0.12, 0.12, 0.14);
}

// Distance along the ray (origin o, unit direction d) to the sphere, or -1 if it misses.
fn hit_sphere(s: *Sphere, o: Vec3, d: Vec3) f64 {
    let oc = o.sub(s.center);
    let b = oc.dot(d);
    let c = oc.dot(oc) - s.radius * s.radius;
    let disc = b * b - c;
    if disc < 0.0 { return -1.0; }
    let root = sqrt(disc);
    var t = -b - root;
    if t > EPS { return t; }
    t = -b + root;
    if t > EPS { return t; }
    return -1.0;
}

// Nearest hit: returns the distance (or -1) and stores what was hit in *which
// (a sphere index, or NSPHERES for the floor plane y = 0).
fn nearest(o: Vec3, d: Vec3, which: *i64) f64 {
    var best = -1.0;
    for i in 0..NSPHERES {
        let t = hit_sphere(&spheres[i], o, d);
        if t > 0.0 && (best < 0.0 || t < best) {
            best = t;
            *which = i;
        }
    }
    if d.y < -EPS {
        let t = -o.y / d.y;
        if t > EPS && (best < 0.0 || t < best) {
            best = t;
            *which = NSPHERES;
        }
    }
    return best;
}

fn sky(d: Vec3) Vec3 {
    // a gradient from the horizon to the zenith
    let t = fclamp(d.y, 0.0, 1.0);
    let k = 1.0 - exp(-4.0 * t);
    return v3(0.75 - 0.45 * k, 0.82 - 0.35 * k, 0.95 - 0.15 * k);
}

fn trace(o: Vec3, d: Vec3, depth: i64) Vec3 {
    var which = -1;
    let t = nearest(o, d, &which);
    if t < 0.0 { return sky(d); }
    let p = o.add(d.scale(t));
    var n = v3(0.0, 1.0, 0.0);
    var m = floor_mat;
    if which < NSPHERES {
        let s = &spheres[which];
        let pc = p.sub(s.center);
        n = pc.scale(1.0 / s.radius);
        m = s.mat;
    }
    var base = m.color;
    if m.checker {
        let cx = floor(p.x) as i64;
        let cz = floor(p.z) as i64;
        if (cx + cz) & 1 != 0 { base = m.color2; }
    }
    var col = base.scale(0.08);                    // ambient
    for i in 0..NLIGHTS {
        let lp = lights[i].pos;
        let tl = lp.sub(p);
        let dist = sqrt(tl.dot(tl));
        let l = tl.scale(1.0 / dist);
        let ndl = n.dot(l);
        if ndl <= 0.0 { continue; }
        // shadow ray
        var blocker = -1;
        let ts = nearest(p.add(n.scale(1.0e-4)), l, &blocker);
        if ts > 0.0 && ts < dist { continue; }
        let lc = lights[i].color;
        let diff = base.mul(lc);
        col = col.add(diff.scale(m.diffuse * ndl));
        let back = d.scale(-1.0);
        let hsum = l.add(back);
        let h = hsum.unit();
        let ndh = n.dot(h);
        if ndh > 0.0 { col = col.add(lc.scale(m.specular * pow(ndh, m.shininess))); }
    }
    if m.reflect > 0.0 && depth < MAX_DEPTH {
        let r = d.sub(n.scale(2.0 * d.dot(n)));
        let rc = trace(p.add(n.scale(1.0e-4)), r, depth + 1);
        col = col.scale(1.0 - m.reflect).add(rc.scale(m.reflect));
    }
    if which == NSPHERES {
        // fog toward the horizon so the checkerboard does not alias into noise
        let fog = 1.0 - exp(-t * 0.035);
        let skyc = sky(d);
        col = col.scale(1.0 - fog).add(skyc.scale(fog));
    }
    return col;
}

fn to_byte(c: f64) u8 {
    let g = pow(fclamp(c, 0.0, 1.0), 1.0 / 2.2);    // gamma correction
    return round(g * 255.0) as u8;
}

fn write_header(buf: *u8, w: i64, h: i64) i64 {
    // "P6\n<w> <h>\n255\n"
    var n = 0;
    buf[0] = 'P';
    buf[1] = '6';
    buf[2] = '\n';
    n = 3;
    n += put_int(buf + n, w);
    buf[n] = ' ';
    n += 1;
    n += put_int(buf + n, h);
    buf[n] = '\n';
    buf[n + 1] = '2';
    buf[n + 2] = '5';
    buf[n + 3] = '5';
    buf[n + 4] = '\n';
    return n + 5;
}

fn put_int(buf: *u8, v: i64) i64 {
    var tmp: [20]u8 = undefined;
    var k = 0;
    var x = v;
    loop {
        tmp[k] = (x % 10) as u8 + '0';
        x /= 10;
        k += 1;
        if x == 0 { break; }
    }
    for i in 0..k { buf[i] = tmp[k - 1 - i]; }
    return k;
}

fn main(argc: i64, argv: **u8) i64 {
    var path: *u8 = "-";
    var w = 640;
    var h = 480;
    if argc > 1 { path = argv[1]; }
    if argc > 2 { w = parse_int(argv[2]); h = w * 3 / 4; }
    if argc > 3 { h = parse_int(argv[3]); }
    if w < 1 || h < 1 || w > 20000 || h > 20000 {
        eprint("usage: raytracer [FILE|-] [WIDTH [HEIGHT]]\n");
        return 1;
    }
    build_scene();

    // camera looking at the big sphere from the front, 45 degree vertical field of view
    let eye = v3(0.4, 2.1, 7.5);
    let target = v3(0.0, 0.8, 0.0);
    let ahead = target.sub(eye);
    let fwd = ahead.unit();
    let up0 = v3(0.0, 1.0, 0.0);
    let rc = fwd.cross(up0);
    let right = rc.unit();
    let up = right.cross(fwd);
    let half_h = tan(45.0 * PI / 180.0 / 2.0);
    let half_w = half_h * w as f64 / h as f64;

    let size = 32 + w * h * 3;
    let img: *u8 = alloc(size);
    defer free(img);
    var n = write_header(img, w, h);
    for y in 0..h {
        for x in 0..w {
            var sum = v3(0.0, 0.0, 0.0);
            // 2 x 2 samples per pixel
            for sy in 0..2 {
                for sx in 0..2 {
                    let u = (2.0 * (x as f64 + 0.25 + 0.5 * sx as f64) / w as f64 - 1.0) * half_w;
                    let v = (1.0 - 2.0 * (y as f64 + 0.25 + 0.5 * sy as f64) / h as f64) * half_h;
                    let dir0 = fwd.add(right.scale(u));
                    let dir1 = dir0.add(up.scale(v));
                    let dir = dir1.unit();
                    sum = sum.add(trace(eye, dir, 0));
                }
            }
            img[n] = to_byte(sum.x * 0.25);
            img[n + 1] = to_byte(sum.y * 0.25);
            img[n + 2] = to_byte(sum.z * 0.25);
            n += 3;
        }
    }
    if str_eq(path, "-") {
        print_bytes(img, n);
        return 0;
    }
    if !write_file(path, img, n) {
        eprint("raytracer: cannot write the output file\n");
        return 1;
    }
    return 0;
}
