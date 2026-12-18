# Summary

A cycle-accurate SystemVerilog model of an in-order RV32IM core, built step by step. It is checked against Spike and against
independent C++ models, and it is used to measure what each microarchitectural feature is worth. Every number here comes from a script in
this repository (`make regress` checks the functional results and the default cycle counts; the sweep scripts regenerate the
tables); the details, every table and every mistake are in
[design-notes.md](design-notes.md).

## What was built
- Two cores: a single-cycle baseline, and a 5-stage pipeline (forwarding, one-cycle load-use stall, two-cycle redirect) with a
  BTB, a bimodal or gshare direction predictor, a return-address stack and an iterative multiply/divide unit.
- A memory system with separate instruction and data latency and a burst mode; an instruction cache (direct-mapped, whole-line
  or word-granular fill); a data cache (write-through without allocate, or write-back with allocate; 1, 2 or 4 ways, LRU).
- Cycle accounting: every lost cycle carries its cause (pipeline fill, load-use, flush, multiply/divide, instruction wait, data
  wait), so `cycles = instructions + bubbles` holds by construction, and the memory costs obey exact identities that are
  checked on all programs in many configurations.

## How it was verified
- About 122 million unit-level checks (`make test`): every module against an independent model, with directed and random tests.
- 12 programs identical to Spike instruction by instruction (230,706 instructions), and two seeded random-program fuzzers (200
  programs each: 90,843 and 90,805 instructions, the second with M instructions), repeated at many memory latencies and cache
  configurations. Two generated kernels (`bench_bigloop`, `bench_conflict`) are also identical to Spike.
- 53 distinct planted faults, each caught by a test. A mutation that the lint rejects tests nothing, so every one keeps all
  signals in use and the helper (`scripts/mutate.py`) refuses to run one that did not apply.

## Main findings
Cycles are measured on the programs in `sw/`; a latency is extra cycles per memory access.
1. **Branch handling.** On the five branchy programs (four kernels and `bench_ras_stress`), predict-not-taken reaches IPC 0.60 to 0.80 and gshare with a return stack
   0.86 to 0.98. A bimodal predictor is slower than no prediction on the call-heavy kernel (0.796 against 0.802, `bench_calls`);
   gshare gets 0.845 and the return stack lifts it to 0.976 (+15%).
2. **Multiply/divide.** Divides dominate: on `bench_mix_m` 81.5% of the multiply/divide stall cycles are divides at 4 and 2
   result bits per cycle. IPC rises from 0.176 (1 bit per cycle) to 0.323 (4/2) and 0.621 (32/8); the stall formula matched
   the measured cycles exactly.
3. **Memory latency.** `bench_sort` has IPC 0.860, 0.495, 0.215 and 0.151 at latency 0, 1, 3 and 5. With latency 3 on one port
   only, the instruction side costs 3.0, 3.3 and 9.2 times the cycles of the data side (`bench_sort`, `bench_calls`,
   `bench_mix_m`), so the instruction cache came first. With instruction fetch at 0, data latency L adds exactly L cycles per
   access (36 program/latency pairs).
4. **Instruction cache.** A 1 KiB cache at latency 3 brings `bench_sort` from 108,500 to 31,662 cycles (3.4 times) and
   `bench_calls` from 437,234 to 111,859. But a whole-line fill makes code that runs once 61% to 75% slower than no cache
   (`test_alu` 702 to 1,153). A word-granular fill is never slower than no cache. With a burst-capable memory the line fill wins
   (with 4-word lines `test_alu` takes 622 cycles against 702 without a cache; with 8-word lines a loop takes 38,255 against 64,186), but the best line size shrinks as the burst latency approaches the access
   latency (`test_alu`: 32, 16 and 2 words at burst latency 0, 1 and 2), and at burst latency 2 a line fill is slower than no
   cache on code that is not reused (a loop larger than the cache).
5. **Data cache.** Write-through removes only the loads' share of the data wait: `bench_sort` 56,866 cycles (no cache), 44,152
   (write-through), 31,411 (write-back, 3 cycles above a memory without latency); `bench_calls` 209,336, 160,067 and 111,430.
   Write-back with allocate can lose when the working set exceeds the cache: `bench_sieve` at 512 B takes 27,398 cycles against
   25,243 with no cache.
6. **Conflicts and associativity.** Two 256 B arrays (512 B in all) one cache size apart give a 1 KiB direct-mapped cache no benefit
   (`bench_conflict`: 15,634 cycles with write-back, 15,506 with write-through, the no-cache figure); a 2-way write-back cache
   of only 512 B needs 8,978, with no memory reads. Associativity does not help
   once the working set exceeds the cache: `bench_sieve` at 512 B is 1.9% slower with two ways.
7. **Cost models.** The fill-cost model (cycles = latency-0 cycles + missing words x fill / line words) predicts the
   loop kernel within 0.2% when the cache holds the loop and within 1.7% when it does not (the error grows with line size, unexplained).

## Where my predictions were wrong
- Whole-line fill on straight-line code: I predicted about a quarter more waiting; it was 61% to 75% more cycles (lines are used
  only partly).
- I predicted no line-size optimum with fully used lines; at burst latency 2 the 1 KiB loop turns up at 32 words.
- I expected `bench_mix_m` to keep a small conflict at 2 KiB; it has none.
- My cycle prediction for `bench_sort` under the instruction cache (31,680, measured 31,662) was right for the wrong reasons: 17
  predicted misses against 23 measured.
- A mutation of the pipeline's operand re-capture passed at equal instruction and data latency; it needed a fast fetch with a slow
  data access to be reachable.
- The first data cache was incoherent for addresses outside the memory; only an unmapped address in the random test exposed it.
- Process: the lint rejected several of my mutation designs, and bash history expansion silently skipped two mutations; both are now
  guarded.

## Limits
- The workloads are small kernels (and two generated ones); there is no CoreMark and no operating-system code. Conclusions are about
  these programs, and the cost models were validated mostly at latency 3.
- Single-issue and in-order, no CSRs, exceptions or interrupts, no FPGA synthesis (no area or Fmax), cycle-level only.
- The memory is a fixed-latency model with one port per side, no bandwidth limits, no real DRAM; the caches have no coherence
  (no `fence.i`, no self-modifying code); the instruction cache and the write-through data cache are direct-mapped.
- Unexplained: the model error that grows with line size below the knee, and the `test_branch` zigzag at burst latency 1.

## Next
CSRs and exceptions, with the official `riscv-tests` suite; CoreMark with a minimal C runtime; synthesis for area and Fmax;
replacement policies other than LRU; a wider core.
