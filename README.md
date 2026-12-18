# riscv-core-pipeline

Start with [docs/summary.md](docs/summary.md) (one page); the details are in [docs/design-notes.md](docs/design-notes.md).

An RV32IM in-order core in SystemVerilog, built as a platform for microarchitecture exploration. It comes in two
versions, a single-cycle baseline and a 5-stage pipeline with a branch target buffer, bimodal/gshare prediction, a
return-address stack and an iterative multiply/divide unit, and with a verification setup that every change has to
pass: unit testbenches, self-checking programs, Spike co-simulation and a random-program fuzzer. Performance is
measured with cycle accounting that attributes every lost cycle to a cause.

## Status
- [x] Datapath modules (ALU, register file, decoder, branch comparator, load/store unit), each with a testbench
- [x] Single-cycle core, memory model, SoC wrapper, simulation harness, retirement trace
- [x] Assembly and C toolchain flow, 12 self-checking programs
- [x] Co-simulation against Spike (`make cosim`) and seeded random programs (`make fuzz`)
- [x] 5-stage pipeline: forwarding, load-use stall, flush on misprediction
- [x] Cycle accounting (`make perf`) and five benchmark kernels
- [x] Branch prediction: BTB, bimodal/gshare, return-address stack, checked against an offline model (`make bp`)
- [x] M extension: iterative multiply/divide unit with configurable speed; fuzzed and benchmarked
- [x] Memory latency model (instruction and data separately); the pipeline waits for memory
- [x] Instruction cache: direct-mapped, configurable size and line, miss counters
- [x] Word-granular fill policy (never slower than no cache); cache size and line size sweeps
- [x] Burst-mode memory: the whole-line fill with bursts beats both no cache and the word fill
- [x] Line-size optimum: it shrinks as the burst latency approaches the access latency
- [x] Data cache: write-through, no write-allocate; exact wait identity (`make dcachecheck`)
- [x] Write-back data cache (write-allocate, per-word dirty bits), compared with write-through, with exact cost identities
- [x] Data cache size sweeps and a conflict kernel (`bench_conflict`)
- [x] Set-associative write-back data cache (1, 2 and 4 ways, true LRU), tested with a conflict kernel
- [x] Final summary (`docs/summary.md`) and a one-command regression (`make regress`)
- [ ] riscv-tests, CoreMark/Dhrystone
- [ ] CSRs and exceptions
- [ ] Stretch: superscalar / out-of-order, FPGA synthesis

## Results
IPC of the pipeline (the single-cycle core has IPC 1.000 everywhere):

| Kernel | Predict not taken | gshare + BTB | + return stack |
|---|---|---|---|
| bench_sort | 0.676 | 0.860 | 0.860 |
| bench_sieve | 0.686 | 0.898 | 0.898 |
| bench_calls | 0.802 | 0.845 | 0.976 |
| bench_collatz | 0.725 | 0.895 | 0.895 |

Multiply/divide unit speed on `bench_mix_m` (matrix multiply, gcds, signed division; 40,867 instructions):

| Result bits per cycle (mul / div) | 1 / 1 | 2 / 2 | 4 / 2 | 8 / 4 | 32 / 8 |
|---|---|---|---|---|---|
| IPC | 0.176 | 0.291 | 0.323 | 0.469 | 0.621 |

Memory latency (extra cycles per access, instruction and data), pipeline IPC:

| Latency | 0 | 1 | 3 | 5 |
|---|---|---|---|---|
| bench_sort | 0.860 | 0.495 | 0.215 | 0.151 |
| bench_calls | 0.976 | 0.465 | 0.216 | 0.151 |
| bench_mix_m | 0.323 | 0.242 | 0.166 | 0.129 |

- Every cycle either retires an instruction or leaves a bubble in write-back that carries the reason it was created
  (fill, load-use, flush, multiply/divide, instruction wait, data wait), so `cycles = instructions + bubbles` holds by
  construction; the older event counters are kept as an independent check.
- At latency 3, a slow instruction fetch costs 3 to 9 times the cycles of a slow data access on these kernels, so the
  instruction cache came first. With a 1 KiB cache (total cycles, instruction latency 3):

| | no cache | cache |
|---|---|---|
| bench_sort | 108,500 | 31,662 |
| bench_calls | 437,234 | 111,859 |
| bench_mix_m | 237,452 | 126,902 |
| test_alu (straight-line code) | 702 | 1,153 |

  Loops get within 0.4% to 1.3% of their zero-latency time, but code that runs once gets slower, because a whole line is
  filled before its first word is used. A 4 KB loop in a 1 KiB cache is 25% slower than no cache (80,356 against 64,186
  cycles) and 3.2x faster once the cache holds it (20,116); line size does not help with this memory, because every word
  costs the same to fetch. The word-granular fill (`ICACHE_FILL=1`) removes the penalty: the loop costs 64,186 cycles in a
  small cache (the same as no cache) and 19,096 in a big one, and the straight-line `test_alu` 702 (the same as no cache). With a burst-mode memory (latency 3, burst latency 0) the
  whole-line fill (with lines of 4 words or more) wins everywhere: the loop costs 38,255 cycles in a small cache with 8-word lines (40% fewer than no
  cache) and 17,465 in a big one, and `test_alu` 552 (21% fewer). The best line size depends on the burst latency B: for
  `test_alu` it is 32 words at B = 0, 16 at B = 1 and 2 at B = 2, and from B = 1 on, run-once branchy code is slower with
  a line fill than without a cache. A write-through data cache (1 KiB, data latency 3) hits 97% to 99% of the loads of
  `bench_sort` and `bench_calls` and removes half of their data wait; the other half is stores, which write-through cannot hide.
  A write-back cache removes it: `bench_sort` takes 31,411 cycles, 3 more than with no memory latency at all (write-through
  44,152, no cache 56,866), and `bench_calls` 111,430 against 160,067 and 209,336. Write-back loses when the working set
  exceeds the cache (`bench_sieve`, 512 B: 27,398 cycles against 25,243 with no cache), and a direct-mapped cache fails on two
  arrays of 256 B (512 B in all) that sit one cache size apart (`bench_conflict`: at 1 KiB it takes 15,506 cycles with write-through,
  the no-cache figure, and 15,634 with write-back; at 2 KiB 9,746 and 8,978). A 2-way or 4-way
  cache of 512 B removes that conflict entirely (8,978 cycles, no memory reads), but associativity does not help when the
  working set exceeds the cache: `bench_sieve` at 512 B is 1.9% slower with two ways.
- An offline model fed with the programs' branch traces predicted the hardware's redirect counts (the trace-derived
  count equals the hardware's exactly; for bimodal the model's mispredictions plus calls and returns, to within 1 or 2).
  It also predicted that bimodal is slower than no prediction on recursive code (0.796 vs 0.802) while gshare is 5%
  faster; the return stack then removes 8,655 of the remaining redirects on `bench_calls`.
- On the loop kernels the remaining loss is load-use stalls (91% on `bench_sort`), which a predictor cannot remove.
- Divides are 81.5% of the multiply/divide stall cycles on `bench_mix_m` at the default speed.

Details, caveats and the guesses that turned out wrong: `docs/design-notes.md`.

## Verification
- **Unit testbenches** for every module (about 122 million checks): hand-derived directed cases plus random cases
  against an independent C++ model (`make test`).
- **Spike co-simulation:** every retired instruction (PC, word, register and memory effects) of the 12 programs,
  230,706 instructions, is identical to Spike (`make cosim`).
- **Fuzzing:** seeded random programs compared with Spike, with and without M instructions; 411,006 and 411,536
  instructions identical in the 500-program runs (`make fuzz`, `make fuzz FUZZ_M=m`).
- **Mutation checks:** 53 distinct faults planted (61 counting the eight write-back faults re-run on the associative module) in the RTL, among them a wrong shift, a signed/unsigned compare, a hazard check
  missing a source register, an unrestored predictor history, a BTB hit that ignores its tag, a broken return-stack
  repair and a multiplier held wrongly, were each caught by the intended test (table in the design notes).

## Layout
    rtl/       SystemVerilog: alu, regfile, decoder, branch_cmp, lsu, mem, core (single-cycle), core_pipe,
               bpred, btb, ras, muldiv, icache, dcache, dcache_wb, soc_top, packages
    tb/        Verilator C++ testbenches (one per module, plus the SoC harness)
    sw/        test programs and benchmark kernels, startup code, linker script
    scripts/   bin2mem.py, cosim.py, fuzz.py, gen_random.py, gen_muldiv_test.py, bp_sim.py, perf_table.py,
               unit.sh, check_wait.py, check_additive.py, cachecheck.sh, icache_report.py, icache_sweep.py,
               gen_bigloop.py, dcachecheck.sh, dcache_report.py, mutate.py, dcache_sweep.py, gen_conflict.py, regress.sh
    docs/      summary.md (one page), design-notes.md (details, tables, mistakes)

## Requirements
Verilator 5.x, a C++ compiler, Python 3, the RISC-V binutils and gcc (on Ubuntu: `binutils-riscv64-unknown-elf`,
`gcc-riscv64-unknown-elf`), and Spike built from riscv-software-src/riscv-isa-sim (run
`git submodule update --init --recursive` in the Spike clone before building it). `spike` and the `riscv64-unknown-elf-*` tools must be on the `PATH` (`scripts/cosim.py` runs
`spike` by name; here Spike is installed in `~/riscv/bin`, so `export PATH=$HOME/riscv/bin:$PATH`).

## Usage
    make test            # unit testbenches for every module
    make lint            # lint the single-cycle core (make lint-pipe for the pipeline)
    make programs        # run the 12 self-checking programs
    make cosim           # compare every program with Spike, instruction by instruction
    make fuzz            # random programs vs Spike (FUZZ_M=m adds M instructions; FUZZ_FIRST, FUZZ_COUNT, FUZZ_ITEMS)
    make perf            # cycles, IPC and where the lost cycles went
    make perf-table      # markdown tables for all branch-handling configurations (slow)
    make bp              # offline branch predictor study on the benchmark kernels
    make waitcheck       # programs at several memory latencies, wait accounting checked exactly
    make additive        # with instruction fetch at 0, data latency adds exactly L cycles per access
    make cachecheck      # programs, Spike and fuzzers with the instruction cache in ten configurations
    make icache-report   # what the cache saves, against its miss counts
    python3 scripts/icache_sweep.py 3 bench_bigloop test_alu   # cache size x line size sweep (slow)
    # SWEEP_SIZES, SWEEP_LINES, IMEM_BURST and ICACHE_FILL select what is swept
    make dcachecheck     # programs, Spike, fuzzers and the exact wait identity with the data cache in fourteen configurations (both write policies, 1 to 4 ways)
    python3 scripts/dcache_report.py 3 6 2   # what the data cache saves, with exact checks (slow)
    python3 scripts/dcache_sweep.py 3 bench_mix_m bench_conflict   # data cache size sweep (slow)
    # SWEEP_WAYS=2 sweeps the associativity of the write-back cache
    make regress         # the whole regression with the expected numbers (quick); regress-full adds the cache sweeps (slow)
    make help            # targets and variables
    make run PROG=test_alu                     # one program with a full trace
    make run PROG=first_loop ARGS=+expect=15   # check an exit code

Variables, usable with any of the above: `CORE=single|pipe`, `PRED=gshare|bimodal|none`, `RAS=0|1`,
`RAS_DEPTH=<log2 entries>`, `BTB_BITS=<log2 entries>`, `MUL_BITS=<n> DIV_BITS=<n>` (result bits per cycle),
`MEM_LATENCY=<n>` (or `IMEM_LATENCY` and `DMEM_LATENCY` separately), `ICACHE=1` with `ICACHE_SETS` and `ICACHE_LINE`
(log2 of the sets and of the words per line), `ICACHE_FILL=1` for the word-granular fill, `IMEM_BURST=<n>` for the
burst latency of the memory's instruction port, `DCACHE=1` with `DCACHE_SETS` and `DCACHE_LINE` for the data cache (`DCACHE_WB=1` for write-back, `DCACHE_WAYS=2|4` for
associativity).
A program ends by storing its exit code to 0x20000000 (Spike has a built-in device at 0x10000000); 0 means pass.
