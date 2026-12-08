#!/usr/bin/env python3
"""What does the instruction cache save? Runs every program (data latency 0) with no latency, with an instruction
latency and no cache, and with the same latency and the cache, and relates the extra cycles to the misses.

usage: icache_report.py <instruction latency> <log2 sets> <log2 words per line>     (slow: three builds)

A miss keeps the core waiting words-per-line x (latency + 1) cycles ("fill"), so the extra cycles over the run
without latency should be close to misses x fill (a little less where the wait overlaps another stall).
"""
import os
import re
import subprocess
import sys

ROW = re.compile(r"^(\S+)\s+cycles=(\d+) instructions=(\d+) .*icache: fetches=(\d+) misses=(\d+)")


def measure(*args):
    r = subprocess.run(["make", "-s", "perf", "DMEM_LATENCY=0", *args], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("make perf failed:\n" + r.stdout + r.stderr)
    return {m.group(1): tuple(map(int, m.groups()[1:])) for m in map(ROW.match, r.stdout.splitlines()) if m}


def main():
    lat, sets, line = map(int, sys.argv[1:4])
    word = os.environ.get("ICACHE_FILL") == "1"          # word-granular fill: a miss costs L cycles, not a whole line
    burst = int(os.environ.get("IMEM_BURST", lat))        # latency of a word that continues a burst
    fill = lat if word else (lat + 1) + ((1 << line) - 1) * (burst + 1)
    zero = measure("IMEM_LATENCY=0", "ICACHE=0")
    nocache = measure(f"IMEM_LATENCY={lat}", "ICACHE=0")
    cached = measure(f"IMEM_LATENCY={lat}", "ICACHE=1", f"ICACHE_SETS={sets}", f"ICACHE_LINE={line}")
    size = (1 << sets) * (1 << line) * 4
    print(f"instruction latency {lat}; cache {1 << sets} sets x {1 << line} words = {size} bytes; "
          f"a miss costs {fill} cycles\n")
    print(f"{'program':18s} {'latency 0':>10s} {'no cache':>10s} {'cache':>10s} {'fetches':>9s} {'misses':>7s} "
          f"{'miss %':>7s} {'extra/(misses*fill)':>20s}")
    for name in zero:
        c0 = zero[name][0]
        cc, _instr, fetches, misses = cached[name]
        ratio = (cc - c0) / (misses * fill) if misses else 0.0
        print(f"{name:18s} {c0:10d} {nocache[name][0]:10d} {cc:10d} {fetches:9d} {misses:7d} "
              f"{100.0 * misses / fetches:7.2f} {ratio:20.2f}")


main()
