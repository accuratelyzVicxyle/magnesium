#!/usr/bin/env python3
"""Magnesium vs. C benchmark runner.

Builds every bench/<name>.mg with the Magnesium compiler and bench/<name>.c with
clang at -O0, -O1 and -O2, checks that all of them print the same output, and
reports the best CPU time (user + system) of several runs, which stays
meaningful even when the machine is busy; the builds of one benchmark are run
in turn, so that a busy moment slows all of them alike. MGFLAGS adds compiler options
(MGFLAGS=--no-vectorize), MGCOMPARE="--no-vectorize" times a second build with
those options next to the first, ONLY="a b" runs just those.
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
MGFLAGS = os.environ.get("MGFLAGS", "").split()  # extra compiler options, e.g. MGFLAGS=--no-vectorize
ONLY = os.environ.get("ONLY", "").split()        # just these benchmarks
# MGCOMPARE="--no-vectorize": also build each program with these options and time both builds
# in alternation (same conditions), adding a column for the second build
MGCOMPARE = os.environ.get("MGCOMPARE")
LEVELS = ("-O0", "-O1", "-O2")


def run_once(exe):
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    out = subprocess.run([exe], check=True, capture_output=True).stdout
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (after.ru_utime - before.ru_utime) + (after.ru_stime - before.ru_stime), out


def best_times(exes):
    """Best time of each executable, running them in turn (so that a busy moment hits all)."""
    best, outs = [float("inf")] * len(exes), [None] * len(exes)
    for _ in range(RUNS):
        for i, exe in enumerate(exes):
            t, outs[i] = run_once(exe)
            best[i] = min(best[i], t)
    return best, outs


def main():
    os.makedirs(BIN, exist_ok=True)
    names = sorted(f[:-3] for f in os.listdir(BENCH) if f.endswith(".mg"))
    if ONLY:
        names = [n for n in names if n in ONLY]
    extra = f" {MGCOMPARE:>14}" if MGCOMPARE else ""
    print(f"{'benchmark':<12} {'magnesium':>9}{extra} " + " ".join(f"{'c ' + l:>7}" for l in LEVELS) + f" {'vs c -O2':>9}")
    ok = True
    for name in names:
        # build everything first, then time all the builds of this benchmark in turn, so that a
        # busy moment of the machine hits every column alike
        mg = os.path.join(ROOT, "magnesium")
        exes = [os.path.join(BIN, name + "-magnesium")]
        subprocess.run([mg, "build", os.path.join(BENCH, name + ".mg"), "-o", exes[0]] + MGFLAGS, check=True)
        if MGCOMPARE:
            exes.append(os.path.join(BIN, name + "-magnesium-2"))
            subprocess.run([mg, "build", os.path.join(BENCH, name + ".mg"), "-o", exes[1]] + MGFLAGS + MGCOMPARE.split(),
                           check=True)
        for level in LEVELS:
            exes.append(os.path.join(BIN, name + "-c" + level))
            subprocess.run([CC, level, os.path.join(BENCH, name + ".c"), "-o", exes[-1], "-lm"], check=True)
        best, outs = best_times(exes)
        note = "" if all(o == outs[0] for o in outs) else "  OUTPUT MISMATCH"
        ok = ok and not note
        t_magnesium, times = best[0], best[-len(LEVELS):]
        extra = f" {best[1]:>14.2f}" if MGCOMPARE else ""
        print(f"{name:<12} {t_magnesium:>9.2f}{extra} " + " ".join(f"{t:>7.2f}" for t in times) +
              f" {t_magnesium / times[-1]:>8.2f}x{note}", flush=True)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
