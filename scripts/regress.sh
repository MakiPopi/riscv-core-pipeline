#!/bin/bash
# The whole regression with the expected numbers of release v1.0.
# usage: scripts/regress.sh [quick|full]
#   quick (default): lint, unit tests, programs, Spike co-simulation, both fuzzers, wait accounting, additivity and the
#                    default cycle counts
#   full:            also the instruction-cache and data-cache configuration sweeps (cachecheck, dcachecheck; slow)
cd "$(dirname "$0")/.." || exit 1
mode=${1:-quick}
fail=0

check() {   # name, value, expected
  if [ "$2" = "$3" ]; then
    printf 'ok    %-30s %s\n' "$1" "$2"
  else
    printf 'FAIL  %-30s got "%s", expected "%s"\n' "$1" "$2" "$3"
    fail=1
  fi
}

make -s lint > /dev/null 2>&1;      check "lint (single-cycle core)" $? 0
make -s lint-pipe > /dev/null 2>&1; check "lint (pipeline)" $? 0
check "unit-test checks"            "$(make test 2>&1 | awk '/PASSED/ {s += $2} END {print s+0}')" 122335039
check "programs passing"            "$(make programs 2>&1 | grep -c '^PASS')" 12
check "co-simulation vs Spike"      "$(make cosim 2>&1 | grep -c '^COSIM PASS')" 12
check "fuzz instructions (200)"     "$(make fuzz 2>&1 | grep '^FUZZ' | tail -1 | sed -n 's/.*programs, \([0-9]*\) instructions.*/\1/p')" 90843
check "fuzz+M instructions (200)"   "$(make fuzz FUZZ_M=m 2>&1 | grep '^FUZZ' | tail -1 | sed -n 's/.*programs, \([0-9]*\) instructions.*/\1/p')" 90805
check "wait accounting rows"        "$(make waitcheck 2>&1 | grep -c '^ok')" 72
check "additivity rows"             "$(make additive 2>&1 | grep -c '^ok')" 36

# default configuration (gshare, return stack, no caches, latency 0)
perf=$(make -s perf 2>&1)
for row in "bench_sort 31408" "bench_sieve 16378" "bench_calls 111395" "bench_collatz 19792" \
           "bench_ras_stress 14666" "test_muldiv 36403" "bench_mix_m 126391"; do
  set -- $row
  check "cycles $1" "$(echo "$perf" | sed -n "s/^$1  *cycles=\([0-9]*\) .*/\1/p")" "$2"
done

if [ "$mode" = full ]; then
  scripts/cachecheck.sh > /tmp/regress_cachecheck.txt 2>&1;  check "cachecheck exit status" $? 0
  scripts/dcachecheck.sh > /tmp/regress_dcachecheck.txt 2>&1; check "dcachecheck exit status" $? 0
fi

if [ $fail = 0 ]; then echo "REGRESSION PASS ($mode)"; else echo "REGRESSION FAIL ($mode)"; fi
exit $fail
