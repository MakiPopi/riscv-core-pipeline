#!/bin/bash
# Run every program, Spike and the fuzzers with the instruction cache in several configurations
# (sets log2, line log2, instruction latency, data latency, fill policy 0 = whole line / 1 = word, instruction burst latency
# or - for the default, the same as the latency). A cache changes timing and never results, so every check must pass, and the
# fuzz totals (retired instructions) must equal those without a cache: 45405 and 45409.
cd "$(dirname "$0")/.." || exit 1
status=0
for cfg in "1 1 1 0 0 -" "2 2 3 3 0 -" "4 2 0 3 0 -" "6 3 2 1 0 -" "1 1 1 2 1 -" "2 2 3 3 1 -" "4 3 0 3 1 -" \
           "2 2 3 3 0 0" "4 3 3 0 0 1" "6 2 2 1 0 0"; do
  set -- $cfg
  args="ICACHE=1 ICACHE_SETS=$1 ICACHE_LINE=$2 IMEM_LATENCY=$3 DMEM_LATENCY=$4 ICACHE_FILL=$5"
  [ "$6" != "-" ] && args="$args IMEM_BURST=$6"
  echo "== $args =="
  make -s programs $args > /tmp/cc_programs.txt 2>&1
  make -s cosim $args > /tmp/cc_cosim.txt 2>&1
  f1=$(make fuzz $args FUZZ_COUNT=100 2>&1 | grep '^FUZZ' | tail -1)
  f2=$(make fuzz $args FUZZ_COUNT=100 FUZZ_M=m 2>&1 | grep '^FUZZ' | tail -1)
  p=$(grep -c '^PASS' /tmp/cc_programs.txt)
  c=$(grep -c '^COSIM PASS' /tmp/cc_cosim.txt)
  echo "   programs $p/12, cosim $c/12"
  echo "   $f1"
  echo "   $f2"
  ok=1
  [ "$p" = 12 ] || ok=0
  [ "$c" = 12 ] || ok=0
  case "$f1" in "FUZZ PASS: 100 programs, 45405 instructions"*) ;; *) ok=0 ;; esac
  case "$f2" in "FUZZ PASS: 100 programs, 45409 instructions"*) ;; *) ok=0 ;; esac
  if [ $ok = 0 ]; then
    status=1
    grep -E 'FAIL|TRAP|TIMEOUT' /tmp/cc_programs.txt | head -5
    grep -A4 'COSIM FAIL' /tmp/cc_cosim.txt | head -12
  fi
done
exit $status
