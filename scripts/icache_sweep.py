#!/usr/bin/env python3
"""Sweep the instruction cache over total size and line size.

usage: icache_sweep.py <instruction latency> <program> [<program> ...]     (slow: one SoC build per configuration)

For every configuration it builds the SoC (data latency 0), runs every program and requires it to pass, then prints a
table per program: total cycles and, in brackets, the line fills started per 100 accepted fetches. The runs without a
cache (latency 0 and the given latency) are printed for reference.
"""
import os
import re
import subprocess
import sys

SIZES = [int(x) for x in os.environ.get("SWEEP_SIZES", "512 1024 2048 4096 8192").split()]     # bytes
LINES = [int(x) for x in os.environ.get("SWEEP_LINES", "1 2 3").split()]      # log2 of the words per line
PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*icache: fetches=(\d+) misses=(\d+)")


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def measure(programs, lat, cache, sets=6, line=2):
    r = sh(["make", "-s", "soc", f"IMEM_LATENCY={lat}", "DMEM_LATENCY=0", f"ICACHE={int(cache)}",
            f"ICACHE_SETS={sets}", f"ICACHE_LINE={line}"])
    if r.returncode != 0:
        sys.exit("SoC build failed:\n" + r.stdout + r.stderr)
    out = {}
    for p in programs:
        o = sh(["build/soc_top/soc_top_tb", f"+hex=build/prog/{p}.mem", "+notrace", "+expect=0"]).stdout
        m = PERF.search(o)
        if not m or "PASS" not in o:
            sys.exit(f"{p} did not pass (cache={cache}, sets log2={sets}, line log2={line}):\n{o}")
        out[p] = tuple(map(int, m.groups()))      # cycles, instructions, fetches, misses
    return out


def main():
    lat, programs = int(sys.argv[1]), sys.argv[2:]
    for p in programs:
        r = sh(["make", "-s", f"build/prog/{p}.mem"])
        if r.returncode != 0:
            sys.exit(f"cannot build {p}:\n{r.stdout}{r.stderr}")
    zero = measure(programs, 0, False)
    nocache = measure(programs, lat, False)
    grid = {}
    for size in SIZES:
        for line in LINES:
            sets_log2 = (size // (4 << line)).bit_length() - 1
            grid[(size, line)] = measure(programs, lat, True, sets_log2, line)
    for p in programs:
        print(f"\n{p}: cycles (fills per 100 fetches).  latency 0: {zero[p][0]}   "
              f"instruction latency {lat}, no cache: {nocache[p][0]}")
        print(f"{'cache size':>12s}" + "".join(f"{1 << l:>3d}-word lines".rjust(22) for l in LINES))
        for size in SIZES:
            cells = []
            for line in LINES:
                cycles, _instr, fetches, misses = grid[(size, line)][p]
                cells.append(f"{cycles:9d} ({100.0 * misses / fetches:5.2f})".rjust(22))
            print(f"{size:>10d} B" + "".join(cells))

    if os.environ.get("ICACHE_FILL") == "1":      # a word-granular cache must never be (noticeably) slower than none
        slower = [(p, size, 1 << line, grid[(size, line)][p][0], nocache[p][0])
                  for p in programs for size in SIZES for line in LINES
                  if grid[(size, line)][p][0] > nocache[p][0] * 1.002]
        print("\nword-fill cells more than 0.2% slower than no cache (program, bytes, words, cycles, no cache):",
              slower or "none")


main()
