#!/usr/bin/env python3
"""Check the memory-wait accounting of programs. The SoC must have been built with the same MEM_LATENCY.

usage: check_wait.py <latency> <program> [<program> ...]
Exact identities: data-wait = latency x (retired loads and stores); unaccounted = 0; fill = 4.
"""
import re
import subprocess
import sys

PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*data-wait=(\d+), fill=(\d+), unaccounted=(\d+)")
MEMLINE = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x")


def main():
    lat = int(sys.argv[1])
    bad = 0
    for name in sys.argv[2:]:
        r = subprocess.run(["build/soc_top/soc_top_tb", f"+hex=build/prog/{name}.mem"],
                           capture_output=True, text=True, timeout=900)
        mem_ops = sum(1 for line in r.stdout.splitlines() if MEMLINE.match(line))
        m = PERF.search(r.stdout)
        if not m:
            print(f"FAIL {name}: no PERF line")
            bad += 1
            continue
        cycles, instr, dwait, fill, unacc = map(int, m.groups())
        ok = dwait == lat * mem_ops and unacc == 0 and fill == 4
        print(f"{'ok  ' if ok else 'FAIL'} {name:18s} cycles={cycles:8d} IPC={instr / cycles:.3f} "
              f"memory ops={mem_ops:6d} data-wait={dwait:7d} (expected {lat * mem_ops}) fill={fill} unaccounted={unacc}")
        bad += not ok
    sys.exit(1 if bad else 0)


main()
