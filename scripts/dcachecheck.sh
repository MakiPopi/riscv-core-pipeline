#!/bin/bash
# Run every program, Spike and the fuzzers with the data cache in several configurations (sets log2 per way, line log2,
# instruction latency, data latency, instruction cache 0/1, write policy 0 = write-through / 1 = write-back, ways), and check
# the exact identity for the policy. A cache changes timing and never results, so every check must pass, and the fuzz totals
# (retired instructions) must equal those without a cache: 45405 and 45409.
cd "$(dirname "$0")/.." || exit 1
PROGS="first_loop test_alu test_branch test_jump test_mem bench_sort bench_sieve bench_calls bench_collatz bench_ras_stress test_muldiv bench_mix_m"
status=0
for cfg in "1 1 0 1 0 0 1" "2 2 0 3 0 0 1" "4 2 3 3 1 0 1" "6 3 1 2 1 0 1" "5 1 0 5 0 0 1" \
           "1 1 0 1 0 1 1" "2 2 0 3 0 1 1" "4 2 3 3 1 1 1" "6 3 1 2 1 1 1" "5 1 0 5 0 1 1" \
           "5 2 0 3 0 1 2" "4 2 3 3 1 1 4" "3 1 0 5 0 1 2" "2 3 1 2 1 1 4"; do
  set -- $cfg
  args="DCACHE=1 DCACHE_SETS=$1 DCACHE_LINE=$2 IMEM_LATENCY=$3 DMEM_LATENCY=$4 ICACHE=$5 DCACHE_WB=$6 DCACHE_WAYS=$7"
  mode="--dcache"; [ "$6" = 1 ] && mode="--wb"
  echo "== $args =="
  make -s programs $args > /tmp/dc_programs.txt 2>&1
  make -s cosim $args > /tmp/dc_cosim.txt 2>&1
  f1=$(make fuzz $args FUZZ_COUNT=100 2>&1 | grep '^FUZZ' | tail -1)
  f2=$(make fuzz $args FUZZ_COUNT=100 FUZZ_M=m 2>&1 | grep '^FUZZ' | tail -1)
  w=$(python3 scripts/check_wait.py "$4" $mode $PROGS 2>&1)       # the last build had this configuration
  p=$(grep -c '^PASS' /tmp/dc_programs.txt)
  c=$(grep -c '^COSIM PASS' /tmp/dc_cosim.txt)
  wk=$(echo "$w" | grep -c '^ok')
  echo "   programs $p/12, cosim $c/12, wait identity $wk/12"
  echo "   $f1"
  echo "   $f2"
  ok=1
  [ "$p" = 12 ] || ok=0
  [ "$c" = 12 ] || ok=0
  [ "$wk" = 12 ] || ok=0
  case "$f1" in "FUZZ PASS: 100 programs, 45405 instructions"*) ;; *) ok=0 ;; esac
  case "$f2" in "FUZZ PASS: 100 programs, 45409 instructions"*) ;; *) ok=0 ;; esac
  if [ $ok = 0 ]; then
    status=1
    grep -E 'FAIL|TRAP|TIMEOUT' /tmp/dc_programs.txt | head -5
    grep -A4 'COSIM FAIL' /tmp/dc_cosim.txt | head -12
    echo "$w" | grep FAIL | head -5
  fi
done
exit $status
