#include <stdint.h>
#include <stdio.h>

#define N 4096
#define STEPS 30000

typedef struct { double x, y, vx, vy, mass; int64_t hits; } Particle;

static Particle aos[N];
static double soa_x[N], soa_y[N], soa_vx[N], soa_vy[N], soa_mass[N];
static int64_t soa_hits[N];

static void init(void) {
    uint64_t seed = 42;
    for (int64_t i = 0; i < N; i++) {
        seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
        double x = (double)((seed >> 33) % 1000) / 10.0;
        seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
        double y = (double)((seed >> 33) % 1000) / 10.0;
        seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
        double vx = (double)((seed >> 33) % 200) / 10.0 - 10.0;
        seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
        double vy = (double)((seed >> 33) % 200) / 10.0 - 10.0;
        double mass = 1.0 + (double)(i % 7);
        aos[i] = (Particle){x, y, vx, vy, mass, 0};
        soa_x[i] = x;
        soa_y[i] = y;
        soa_vx[i] = vx;
        soa_vy[i] = vy;
        soa_mass[i] = mass;
        soa_hits[i] = 0;
    }
}

static void step_aos(double dt) {
    for (int64_t i = 0; i < N; i++) {
        Particle *p = &aos[i];
        p->x += p->vx * dt;
        p->y += p->vy * dt;
        if (p->x < 0.0) {
            p->x = -p->x;
            p->vx = -p->vx;
            p->hits++;
        } else if (p->x > 100.0) {
            p->x = 200.0 - p->x;
            p->vx = -p->vx;
            p->hits++;
        }
        if (p->y < 0.0) {
            p->y = -p->y;
            p->vy = -p->vy;
            p->hits++;
        } else if (p->y > 100.0) {
            p->y = 200.0 - p->y;
            p->vy = -p->vy;
            p->hits++;
        }
    }
}

static void step_soa(double dt) {
    for (int64_t i = 0; i < N; i++) {
        soa_x[i] += soa_vx[i] * dt;
        soa_y[i] += soa_vy[i] * dt;
        if (soa_x[i] < 0.0) {
            soa_x[i] = -soa_x[i];
            soa_vx[i] = -soa_vx[i];
            soa_hits[i]++;
        } else if (soa_x[i] > 100.0) {
            soa_x[i] = 200.0 - soa_x[i];
            soa_vx[i] = -soa_vx[i];
            soa_hits[i]++;
        }
        if (soa_y[i] < 0.0) {
            soa_y[i] = -soa_y[i];
            soa_vy[i] = -soa_vy[i];
            soa_hits[i]++;
        } else if (soa_y[i] > 100.0) {
            soa_y[i] = 200.0 - soa_y[i];
            soa_vy[i] = -soa_vy[i];
            soa_hits[i]++;
        }
    }
}

static double energy_aos(void) {
    double e = 0.0;
    for (int64_t i = 0; i < N; i++) e += 0.5 * aos[i].mass * (aos[i].vx * aos[i].vx + aos[i].vy * aos[i].vy);
    return e;
}

static double energy_soa(void) {
    double e = 0.0;
    for (int64_t i = 0; i < N; i++) e += 0.5 * soa_mass[i] * (soa_vx[i] * soa_vx[i] + soa_vy[i] * soa_vy[i]);
    return e;
}

int main(void) {
    init();
    double ea = 0.0, es = 0.0;
    for (int64_t s = 0; s < STEPS; s++) {
        step_aos(0.01);
        step_soa(0.01);
        if (s % 1000 == 0) {
            ea += energy_aos();
            es += energy_soa();
        }
    }
    int64_t hits_a = 0, hits_s = 0;
    double cx = 0.0;
    for (int64_t i = 0; i < N; i++) {
        hits_a += aos[i].hits;
        hits_s += soa_hits[i];
        cx += aos[i].x - soa_x[i] + aos[i].y;
    }
    printf("%.3f %.3f %.6f %lld %lld\n", ea, es, cx, (long long)hits_a, (long long)hits_s);
    return 0;
}
