// Array-of-structs and struct-of-arrays traversal: the same particle update written both ways.
const N = 4096;
const STEPS = 30_000;

struct Particle { x: f64, y: f64, vx: f64, vy: f64, mass: f64, hits: i64 }

var aos: [N]Particle;

var soa_x: [N]f64;
var soa_y: [N]f64;
var soa_vx: [N]f64;
var soa_vy: [N]f64;
var soa_mass: [N]f64;
var soa_hits: [N]i64;

fn init() {
    var seed: u64 = 42;
    for i in 0..N {
        seed = seed * 6364136223846793005 + 1442695040888963407;
        let x = ((seed >> 33) % 1000) as f64 / 10.0;
        seed = seed * 6364136223846793005 + 1442695040888963407;
        let y = ((seed >> 33) % 1000) as f64 / 10.0;
        seed = seed * 6364136223846793005 + 1442695040888963407;
        let vx = ((seed >> 33) % 200) as f64 / 10.0 - 10.0;
        seed = seed * 6364136223846793005 + 1442695040888963407;
        let vy = ((seed >> 33) % 200) as f64 / 10.0 - 10.0;
        let mass = 1.0 + (i % 7) as f64;
        aos[i] = Particle { x: x, y: y, vx: vx, vy: vy, mass: mass };
        soa_x[i] = x;
        soa_y[i] = y;
        soa_vx[i] = vx;
        soa_vy[i] = vy;
        soa_mass[i] = mass;
        soa_hits[i] = 0;
    }
}

fn step_aos(dt: f64) {
    for i in 0..N {
        let p = &aos[i];
        p.x += p.vx * dt;
        p.y += p.vy * dt;
        if p.x < 0.0 {
            p.x = -p.x;
            p.vx = -p.vx;
            p.hits += 1;
        } else if p.x > 100.0 {
            p.x = 200.0 - p.x;
            p.vx = -p.vx;
            p.hits += 1;
        }
        if p.y < 0.0 {
            p.y = -p.y;
            p.vy = -p.vy;
            p.hits += 1;
        } else if p.y > 100.0 {
            p.y = 200.0 - p.y;
            p.vy = -p.vy;
            p.hits += 1;
        }
    }
}

fn step_soa(dt: f64) {
    for i in 0..N {
        soa_x[i] += soa_vx[i] * dt;
        soa_y[i] += soa_vy[i] * dt;
        if soa_x[i] < 0.0 {
            soa_x[i] = -soa_x[i];
            soa_vx[i] = -soa_vx[i];
            soa_hits[i] += 1;
        } else if soa_x[i] > 100.0 {
            soa_x[i] = 200.0 - soa_x[i];
            soa_vx[i] = -soa_vx[i];
            soa_hits[i] += 1;
        }
        if soa_y[i] < 0.0 {
            soa_y[i] = -soa_y[i];
            soa_vy[i] = -soa_vy[i];
            soa_hits[i] += 1;
        } else if soa_y[i] > 100.0 {
            soa_y[i] = 200.0 - soa_y[i];
            soa_vy[i] = -soa_vy[i];
            soa_hits[i] += 1;
        }
    }
}

fn energy_aos() f64 {
    var e = 0.0;
    for i in 0..N { e += 0.5 * aos[i].mass * (aos[i].vx * aos[i].vx + aos[i].vy * aos[i].vy); }
    return e;
}

fn energy_soa() f64 {
    var e = 0.0;
    for i in 0..N { e += 0.5 * soa_mass[i] * (soa_vx[i] * soa_vx[i] + soa_vy[i] * soa_vy[i]); }
    return e;
}

fn main() {
    init();
    var ea = 0.0;
    var es = 0.0;
    for s in 0..STEPS {
        step_aos(0.01);
        step_soa(0.01);
        if s % 1000 == 0 {
            ea += energy_aos();
            es += energy_soa();
        }
    }
    var hits_a = 0;
    var hits_s = 0;
    var cx = 0.0;
    for i in 0..N {
        hits_a += aos[i].hits;
        hits_s += soa_hits[i];
        cx += aos[i].x - soa_x[i] + aos[i].y;
    }
    print_fixed(ea, 3);
    print(" ");
    print_fixed(es, 3);
    print(" ");
    print_fixed(cx, 6);
    println(" ", hits_a, " ", hits_s);
}
