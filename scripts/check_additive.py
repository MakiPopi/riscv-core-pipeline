#!/usr/bin/env python3
"""With instruction fetch at latency 0, a data latency of L must add exactly L cycles per memory access:
    cycles(0, L) - data-wait(0, L) == cycles(0, 0)
because every access waits L cycles in a frozen MEM (all counted as data-wait) and nothing else changes.

usage: check_additive.py <L> [<L> ...]     (slow: every configuration rebuilds the SoC simulation)
"""
import re
import subprocess
import sys

ROW = re.compile(r"^(\S+)\s+cycles=(\d+) instructions=\d+ .*data-wait=(\d+),")


def measure(imem, dmem):
    r = subprocess.run(["make", "-s", "perf", f"IMEM_LATENCY={imem}", f"DMEM_LATENCY={dmem}"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"make perf failed for IMEM_LATENCY={imem} DMEM_LATENCY={dmem}:\n{r.stdout}{r.stderr}")
    rows = {}
    for line in r.stdout.splitlines():
        m = ROW.match(line)
        if m:
            rows[m.group(1)] = (int(m.group(2)), int(m.group(3)))
    return rows


def main():
    base = measure(0, 0)
    bad = 0
    for lat in map(int, sys.argv[1:]):
        print(f"== IMEM_LATENCY=0 DMEM_LATENCY={lat} ==")
        for name, (cycles, dwait) in measure(0, lat).items():
            expected = base[name][0] + dwait
            ok = cycles == expected
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:18s} cycles={cycles:8d} = {base[name][0]:8d} (latency 0) "
                  f"+ {dwait:7d} (data-wait)" + ("" if ok else f"   expected {expected}"))
    sys.exit(1 if bad else 0)


main()
