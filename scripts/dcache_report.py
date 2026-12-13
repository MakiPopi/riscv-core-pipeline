#!/usr/bin/env python3
"""What does the data cache save? Runs every program at instruction latency 0 with no data latency, with a data latency
and no cache, with the write-through cache and with the write-back cache.

usage: dcache_report.py <data latency L> <log2 sets> <log2 words per line>     (slow: four SoC builds)

Exact checks (cycles - cycles at latency 0): no cache L x (loads + stores); write-through L x (stores + reads);
write-back (L + 1) x write-backs + L x reads + L x accesses outside the memory.
"""
import re
import subprocess
import sys

PROGRAMS = ["first_loop", "test_alu", "test_branch", "test_jump", "test_mem", "bench_sort", "bench_sieve",
            "bench_calls", "bench_collatz", "bench_ras_stress", "test_muldiv", "bench_mix_m"]
EXPECT = {"first_loop": 15}
PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*dcache: misses=(\d+) writebacks=(\d+)")
MEMOP = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x([0-9a-f]{8})( 0x[0-9a-f]+)?\s*$")
LO, HI = 0x80000000, 0x80010000


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def measure(lat, cache, wb=False, sets=6, line=2):
    r = sh(["make", "-s", "soc", "IMEM_LATENCY=0", "ICACHE=0", f"DMEM_LATENCY={lat}", f"DCACHE={int(cache)}",
            f"DCACHE_WB={int(wb)}", f"DCACHE_SETS={sets}", f"DCACHE_LINE={line}"])
    if r.returncode != 0:
        sys.exit("SoC build failed:\n" + r.stdout + r.stderr)
    out = {}
    for p in PROGRAMS:
        o = sh(["build/soc_top/soc_top_tb", f"+hex=build/prog/{p}.mem", f"+expect={EXPECT.get(p, 0)}"]).stdout
        m = PERF.search(o)
        if not m or "PASS" not in o:
            sys.exit(f"{p} did not pass (cache={cache}, write-back={wb}):\n{o[-600:]}")
        loads = stores = unmapped = 0
        for x in o.splitlines():
            mm = MEMOP.match(x)
            if mm:
                if mm.group(2):
                    stores += 1
                else:
                    loads += 1
                if not (LO <= int(mm.group(1), 16) < HI):
                    unmapped += 1
        cycles, _instr, reads, wbs = map(int, m.groups())
        out[p] = (cycles, reads, wbs, loads, stores, unmapped)
    return out


def main():
    lat, sets, line = map(int, sys.argv[1:4])
    for p in PROGRAMS:
        r = sh(["make", "-s", f"build/prog/{p}.mem"])
        if r.returncode != 0:
            sys.exit(f"cannot build {p}:\n{r.stdout}{r.stderr}")
    zero, nocache = measure(0, False), measure(lat, False)
    wt, wb = measure(lat, True, False, sets, line), measure(lat, True, True, sets, line)
    size = (1 << sets) * (1 << line) * 4
    print(f"data latency {lat}; cache {1 << sets} sets x {1 << line} words = {size} bytes\n")
    print(f"{'program':18s} {'latency 0':>10s} {'no cache':>10s} {'write-thru':>11s} {'write-back':>11s} "
          f"{'wb reads':>9s} {'wb wr-backs':>12s} {'wb vs wt %':>11s}  exact")
    for p in PROGRAMS:
        z = zero[p][0]
        n, _r, _w, loads, stores, _u = nocache[p]
        c_wt, r_wt, _w1, _l1, _s1, _u1 = wt[p]
        c_wb, r_wb, w_wb, _l2, _s2, u_wb = wb[p]
        ok = (n - z == lat * (loads + stores)) and (c_wt - z == lat * (stores + r_wt)) \
             and (c_wb - z == (lat + 1) * w_wb + lat * r_wb + lat * u_wb)
        print(f"{p:18s} {z:10d} {n:10d} {c_wt:11d} {c_wb:11d} {r_wb:9d} {w_wb:12d} "
              f"{100.0 * (c_wb - c_wt) / c_wt:11.1f}  {'ok' if ok else 'MISMATCH'}")


main()
