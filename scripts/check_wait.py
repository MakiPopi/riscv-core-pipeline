#!/usr/bin/env python3
"""Check the memory-wait accounting of programs. The SoC must have been built with the same configuration.

usage: check_wait.py <data latency> [--dcache] <program> [<program> ...]
Exact identities: data-wait = latency x (retired loads and stores); with --dcache (the data cache is on)
data-wait = latency x (retired stores + load misses); unaccounted = 0; fill = 4.
"""
import re
import subprocess
import sys

PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*data-wait=(\d+), fill=(\d+), unaccounted=(\d+).*dcache: misses=(\d+)")
STORE = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x[0-9a-f]{8} 0x[0-9a-f]+\s*$")
LOAD = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x[0-9a-f]{8}\s*$")


def main():
    args = sys.argv[1:]
    lat = int(args.pop(0))
    dcache = "--dcache" in args
    programs = [a for a in args if a != "--dcache"]
    bad = 0
    for name in programs:
        r = subprocess.run(["build/soc_top/soc_top_tb", f"+hex=build/prog/{name}.mem"],
                           capture_output=True, text=True, timeout=900)
        lines = r.stdout.splitlines()
        stores = sum(1 for line in lines if STORE.match(line))
        loads = sum(1 for line in lines if LOAD.match(line))
        m = PERF.search(r.stdout)
        if not m:
            print(f"FAIL {name}: no PERF line")
            bad += 1
            continue
        cycles, instr, dwait, fill, unacc, misses = map(int, m.groups())
        expected = lat * (stores + misses) if dcache else lat * (loads + stores)
        ok = dwait == expected and unacc == 0 and fill == 4
        print(f"{'ok  ' if ok else 'FAIL'} {name:18s} cycles={cycles:8d} IPC={instr / cycles:.3f} loads={loads:6d} "
              f"stores={stores:6d} load misses={misses:6d} data-wait={dwait:7d} (expected {expected}) "
              f"fill={fill} unaccounted={unacc}")
        bad += not ok
    sys.exit(1 if bad else 0)


main()
