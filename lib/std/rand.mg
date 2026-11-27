// std/rand - a small, fast pseudo-random generator (xorshift64*).
// Deterministic: the same seed always gives the same sequence. Not for cryptography.

struct Rng { state: u64 }

fn Rng.new(seed: u64) Rng {
    // scramble the seed (splitmix64) so that small or zero seeds work too
    var z = seed + 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) * 0x94d049bb133111eb;
    z = z ^ (z >> 31);
    if z == 0 { z = 1; }
    return Rng { state: z };
}

// Next 64 random bits.
fn Rng.next(self: *Rng) u64 {
    var x = self.state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    self.state = x;
    return x * 0x2545f4914f6cdd1d;
}

// A number in 0..n (n not included).
fn Rng.below(self: *Rng, n: u64) u64 { return self.next() % n; }

// A float in 0.0..1.0 (1.0 not included).
fn Rng.float(self: *Rng) f64 { return (self.next() >> 11) as f64 / 9007199254740992.0; }
