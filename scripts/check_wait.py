#!/usr/bin/env python3
"""Check the memory-wait accounting of programs. The SoC must have been built with the same configuration.

usage: check_wait.py <data latency L> [--dcache | --wb] <program> [<program> ...]
Exact identities (every one also needs unaccounted = 0 and fill = 4):
  no data cache:        data-wait = L x (retired loads and stores)
  --dcache (write-through): data-wait = L x (retired stores + load misses)
  --wb (write-back):    data-wait = (L + 1) x write-backs + L x memory reads started + L x accesses outside the memory
"""
import re
import subprocess
import sys

PERF = re.compile(r"PERF: cycles=(\d+) instructions=(\d+) .*data-wait=(\d+), fill=(\d+), unaccounted=(\d+).*"
                  r"dcache: misses=(\d+) writebacks=(\d+)")
MEMOP = re.compile(r"^0x[0-9a-f]{8} \(0x[0-9a-f]{8}\).* mem 0x([0-9a-f]{8})( 0x[0-9a-f]+)?\s*$")
LO, HI = 0x80000000, 0x80010000          # the memory


def main():
    args = sys.argv[1:]
    lat = int(args.pop(0))
    mode = "none"
    for flag, name in (("--dcache", "wt"), ("--wb", "wb")):
        if flag in args:
            mode = name
            args.remove(flag)
    bad = 0
    for name in args:
        r = subprocess.run(["build/soc_top/soc_top_tb", f"+hex=build/prog/{name}.mem"],
                           capture_output=True, text=True, timeout=900)
        loads = stores = unmapped = 0
        for line in r.stdout.splitlines():
            m = MEMOP.match(line)
            if m:
                if m.group(2):
                    stores += 1
                else:
                    loads += 1
                if not (LO <= int(m.group(1), 16) < HI):
                    unmapped += 1
        m = PERF.search(r.stdout)
        if not m:
            print(f"FAIL {name}: no PERF line")
            bad += 1
            continue
        cycles, instr, dwait, fill, unacc, misses, wbs = map(int, m.groups())
        if mode == "wb":
            expected = (lat + 1) * wbs + lat * misses + lat * unmapped
        elif mode == "wt":
            expected = lat * (stores + misses)
        else:
            expected = lat * (loads + stores)
        ok = dwait == expected and unacc == 0 and fill == 4
        print(f"{'ok  ' if ok else 'FAIL'} {name:18s} cycles={cycles:8d} IPC={instr / cycles:.3f} loads={loads:6d} "
              f"stores={stores:6d} reads={misses:6d} write-backs={wbs:6d} data-wait={dwait:7d} "
              f"(expected {expected}) fill={fill} unaccounted={unacc}")
        bad += not ok
    sys.exit(1 if bad else 0)


main()
