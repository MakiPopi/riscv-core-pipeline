#!/usr/bin/env python3
"""What does the data cache save? Runs every program at instruction latency 0 with no data latency, with a data
latency and no cache, and with the same latency and the cache.

usage: dcache_report.py <data latency> <log2 sets> <log2 words per line>     (slow: three SoC builds)

Exact checks: without a cache, cycles - cycles(latency 0) = latency x (loads + stores); with it,
cycles - cycles(latency 0) = latency x (stores + load misses).
"""
import re
import subprocess
import sys

PROGRAMS = ["first_loop", "test_alu", "test_branch", "test_jump", "test_mem", "bench_sort", "bench_sieve",
            "bench_calls", "bench_collatz", "bench_ras_stress", "test_muldiv", "bench_mix_m"]
EXPECT = {"first_loop": 15}
PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*dcache: misses=(\d+)")
STORE = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x[0-9a-f]{8} 0x[0-9a-f]+\s*$")
LOAD = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x[0-9a-f]{8}\s*$")


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def measure(lat, cache, sets=6, line=2):
    r = sh(["make", "-s", "soc", "IMEM_LATENCY=0", "ICACHE=0", f"DMEM_LATENCY={lat}", f"DCACHE={int(cache)}",
            f"DCACHE_SETS={sets}", f"DCACHE_LINE={line}"])
    if r.returncode != 0:
        sys.exit("SoC build failed:\n" + r.stdout + r.stderr)
    out = {}
    for p in PROGRAMS:
        o = sh(["build/soc_top/soc_top_tb", f"+hex=build/prog/{p}.mem", f"+expect={EXPECT.get(p, 0)}"]).stdout
        m = PERF.search(o)
        if not m or "PASS" not in o:
            sys.exit(f"{p} did not pass (cache={cache}):\n{o[-600:]}")
        lines = o.splitlines()
        cycles, _instr, misses = map(int, m.groups())
        out[p] = (cycles, misses, sum(1 for x in lines if LOAD.match(x)), sum(1 for x in lines if STORE.match(x)))
    return out


def main():
    lat, sets, line = map(int, sys.argv[1:4])
    for p in PROGRAMS:
        r = sh(["make", "-s", f"build/prog/{p}.mem"])
        if r.returncode != 0:
            sys.exit(f"cannot build {p}:\n{r.stdout}{r.stderr}")
    zero, nocache, cached = measure(0, False), measure(lat, False), measure(lat, True, sets, line)
    size = (1 << sets) * (1 << line) * 4
    print(f"data latency {lat}; write-through cache {1 << sets} sets x {1 << line} words = {size} bytes\n")
    print(f"{'program':18s} {'latency 0':>10s} {'no cache':>10s} {'cache':>10s} {'loads':>7s} {'stores':>7s} "
          f"{'ld miss':>8s} {'hit %':>6s} {'saved %':>8s}  exact")
    for p in PROGRAMS:
        z, n, (c, misses, loads, stores) = zero[p][0], nocache[p][0], cached[p]
        ok = (n - z == lat * (loads + stores)) and (c - z == lat * (stores + misses))
        hit = 100.0 * (loads - misses) / loads if loads else 0.0
        print(f"{p:18s} {z:10d} {n:10d} {c:10d} {loads:7d} {stores:7d} {misses:8d} {hit:6.1f} "
              f"{100.0 * (n - c) / n:8.1f}  {'ok' if ok else 'MISMATCH'}")


main()
