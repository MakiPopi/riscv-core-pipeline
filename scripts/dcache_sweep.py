#!/usr/bin/env python3
"""Sweep the data cache over total size, for both write policies.

usage: dcache_sweep.py <data latency> <program> [<program> ...]     (slow: one SoC build per configuration)

SWEEP_SIZES (default "512 1024 2048 4096 8192") and SWEEP_LINE (log2 of the words per line, default 2) select what is swept.
For every size and policy it builds the SoC (instruction latency 0, no instruction cache), runs every program and requires
it to pass, and prints per program: total cycles, memory reads started and, for write-back, dirty words written back.
"""
import os
import re
import subprocess
import sys

SIZES = [int(x) for x in os.environ.get("SWEEP_SIZES", "512 1024 2048 4096 8192").split()]     # bytes
LINE = int(os.environ.get("SWEEP_LINE", "2"))
WAYS = int(os.environ.get("SWEEP_WAYS", "1"))     # associativity of the write-back cache (the write-through cache is direct-mapped)
EXPECT = {"first_loop": 15}
PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*dcache: misses=(\d+) writebacks=(\d+)")


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def measure(programs, lat, cache, wb=False, sets=6):
    r = sh(["make", "-s", "soc", "IMEM_LATENCY=0", "ICACHE=0", f"DMEM_LATENCY={lat}", f"DCACHE={int(cache)}",
            f"DCACHE_WB={int(wb)}", f"DCACHE_SETS={sets}", f"DCACHE_LINE={LINE}", f"DCACHE_WAYS={WAYS if wb else 1}"])
    if r.returncode != 0:
        sys.exit("SoC build failed:\n" + r.stdout + r.stderr)
    out = {}
    for p in programs:
        o = sh(["build/soc_top/soc_top_tb", f"+hex=build/prog/{p}.mem", "+notrace", f"+expect={EXPECT.get(p, 0)}"]).stdout
        m = PERF.search(o)
        if not m or "PASS" not in o:
            sys.exit(f"{p} did not pass (cache={cache}, write-back={wb}, sets log2={sets}):\n{o[-600:]}")
        cycles, _instr, reads, wbs = map(int, m.groups())
        out[p] = (cycles, reads, wbs)
    return out


def main():
    lat, programs = int(sys.argv[1]), sys.argv[2:]
    for p in programs:
        r = sh(["make", "-s", f"build/prog/{p}.mem"])
        if r.returncode != 0:
            sys.exit(f"cannot build {p}:\n{r.stdout}{r.stderr}")
    zero, nocache = measure(programs, 0, False), measure(programs, lat, False)
    grid = {}
    for size in SIZES:
        sets = (size // (4 << LINE)).bit_length() - 1
        sets_wb = (size // ((4 << LINE) * WAYS)).bit_length() - 1          # sets per way
        grid[(size, False)] = measure(programs, lat, True, False, sets)
        grid[(size, True)] = measure(programs, lat, True, True, sets_wb)
    for p in programs:
        print(f"\n{p}: cycles (reads started / dirty words written back).  latency 0: {zero[p][0]}   "
              f"data latency {lat}, no cache: {nocache[p][0]}")
        print(f"{'cache size':>12s}{'write-through':>22s}{f'write-back, {WAYS}-way':>30s}")
        for size in SIZES:
            c1, r1, _ = grid[(size, False)][p]
            c2, r2, w2 = grid[(size, True)][p]
            print(f"{size:>10d} B{c1:>14d} ({r1:5d}){c2:>16d} ({r2:5d}/{w2:5d})")


main()
