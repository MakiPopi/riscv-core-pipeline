#!/usr/bin/env python3
"""Run `make perf` for several branch-handling configurations and print markdown tables.

usage: perf_table.py     (slow: every configuration rebuilds the SoC simulation)
"""
import re
import subprocess
import sys

CONFIGS = [
    ("predict not taken", ["PRED=none", "RAS=0"]),
    ("bimodal", ["PRED=bimodal", "RAS=0"]),
    ("gshare", ["PRED=gshare", "RAS=0"]),
    ("bimodal + RAS", ["PRED=bimodal", "RAS=1"]),
    ("gshare + RAS", ["PRED=gshare", "RAS=1"]),
]
ROW = re.compile(r"^(bench_\w+)\s+cycles=(\d+) instructions=(\d+) IPC=([\d.]+) \| lost cycles: "
                 r"load-use=(\d+), flush=(\d+) \(redirects=(\d+)\), mul/div=(\d+), ifetch-wait=(\d+), "
                 r"data-wait=(\d+), fill=(\d+), unaccounted=(\d+), crosscheck=(\S+)")


def measure(args):
    r = subprocess.run(["make", "-s", "perf"] + args, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("make perf failed for " + " ".join(args) + ":\n" + r.stdout + r.stderr)
    rows = {}
    for line in r.stdout.splitlines():
        m = ROW.match(line)
        if m:
            name, cycles, instr, _, stalls, _fl, redirects, _md, _iw, _dw, fill, unacc, cross = m.groups()
            if int(unacc) != 0 or int(fill) != 4 or cross == "MISMATCH":
                print(f"WARNING: unaccounted={unacc}, fill={fill}, crosscheck={cross} for {name} with {' '.join(args)}",
                      file=sys.stderr)
            rows[name] = (int(cycles), int(instr), int(stalls), int(redirects))
    return rows


def main():
    results = [(label, measure(args)) for label, args in CONFIGS]
    kernels = list(results[0][1])
    head = "| Kernel | " + " | ".join(label for label, _ in results) + " |\n|---|" + "---|" * len(results)

    print("IPC (total cycles in brackets):\n")
    print(head)
    for k in kernels:
        cells = [f"{rows[k][1] / rows[k][0]:.3f} ({rows[k][0]:,})" for _, rows in results]
        print(f"| {k} | " + " | ".join(cells) + " |")

    print("\nRedirects (each costs 2 cycles):\n")
    print(head)
    for k in kernels:
        print(f"| {k} | " + " | ".join(f"{rows[k][3]:,}" for _, rows in results) + " |")


main()
