#!/usr/bin/env python3
"""Magnesium vs. C benchmark runner.

Builds every bench/<name>.mg with the Magnesium compiler and bench/<name>.c with
clang at -O0, -O1 and -O2, checks that all of them print the same output, and
reports the best CPU time (user + system) of several runs, which stays
meaningful even when the machine is busy.
"""
import os
import resource
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BENCH = os.path.join(ROOT, "bench")
BIN = os.path.join(BENCH, "bin")
CC = os.environ.get("CC") or "clang"
RUNS = int(os.environ.get("RUNS", "5"))
LEVELS = ("-O0", "-O1", "-O2")


def best_time(exe):
    best, out = float("inf"), None
    for _ in range(RUNS):
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        out = subprocess.run([exe], check=True, capture_output=True).stdout
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        best = min(best, (after.ru_utime - before.ru_utime) + (after.ru_stime - before.ru_stime))
    return best, out


def main():
    os.makedirs(BIN, exist_ok=True)
    names = sorted(f[:-4] for f in os.listdir(BENCH) if f.endswith(".mg"))
    print(f"{'benchmark':<12} {'magnesium':>7} " + " ".join(f"{'c ' + l:>7}" for l in LEVELS) + f" {'magnesium / c -O2':>15}")
    ok = True
    for name in names:
        exe = os.path.join(BIN, name + "-magnesium")
        subprocess.run([os.path.join(ROOT, "magnesium"), "build", os.path.join(BENCH, name + ".mg"), "-o", exe], check=True)
        t_magnesium, out_magnesium = best_time(exe)
        times = []
        note = ""
        for level in LEVELS:
            cexe = os.path.join(BIN, name + "-c" + level)
            subprocess.run([CC, level, os.path.join(BENCH, name + ".c"), "-o", cexe, "-lm"], check=True)
            t, out = best_time(cexe)
            times.append(t)
            if out != out_magnesium:
                note = "  OUTPUT MISMATCH"
        ok = ok and not note
        print(f"{name:<12} {t_magnesium:>7.2f} " + " ".join(f"{t:>7.2f}" for t in times) +
              f" {t_magnesium / times[-1]:>14.2f}x{note}", flush=True)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
