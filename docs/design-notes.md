# Design notes

State of the project: an RV32IM core in two versions (a single-cycle baseline, and a 5-stage pipeline with branch
prediction, a return-address stack and an iterative multiply/divide unit), checked against Spike with directed programs
and a fuzzer, with cycle accounting and measurements on five benchmark kernels. Memory latency is configurable (instruction and data separately), with direct-mapped instruction caches and write-through or write-back data caches (1, 2 or 4 ways).
Tags: v0.1 single-cycle, v0.2 pipeline, v0.3 predictor, v0.4 return stack, v0.5 M extension, v0.6 memory
latency, v0.7 instruction cache, v0.8 word-granular fill, v0.9 burst-mode memory, v0.10 line-size sweep, v0.11 data cache, v0.12 write-back data cache, v0.13 data cache sweeps, v0.14 associativity, v1.0 final, v1.0.1 and v1.0.2 documentation corrections.

## 1. Architecture

**Basics**
- RV32IM, no compressed instructions, no CSRs. ecall, ebreak and CSR instructions decode as illegal; fence is a no-op.
- Memory: 64 KiB at 0x80000000 (Spike's base), combinational reads, byte-enable writes, a configurable latency per port (default 0). Out-of-range reads
  return 0 and out-of-range writes are ignored (no wraparound).
- Exit: a store to 0x20000000 ends a run; the stored value is the exit code (0 = pass). Spike has a built-in device at
  0x10000000, so that address could not be used.
- Traps: an illegal instruction, a misaligned jump target or a misaligned load/store stops the core with no side
  effects. Real exceptions need CSRs.
- Retirement trace: for each completed instruction, the PC, the instruction word, the register write and the memory
  access. This is the interface to Spike.

**Datapath decisions**
- The ALU does all address and target arithmetic (load/store addresses, branch and jal targets, lui, auipc are ADDs); the
  decoder selects the ALU inputs. Whether a branch is taken is decided by a separate comparator.
- Register file: two read ports, one write port, x0 has no storage. The same-cycle bypass (a read of the register being
  written returns the new value) is the parameter `BYPASS`: on in the pipeline, off in the single-cycle core, where it
  would create a combinational loop (`addi x1,x1,1`).
- Decoder outputs `uses_rs1/rs2` (so lui and jal create no fake hazards), `illegal` (no side effects) and `is_muldiv`.
- Load/store unit: word interface with four byte enables; store data is replicated across lanes; misaligned accesses are
  flagged and never written.

**Pipeline (`core_pipe.sv`, `CORE=pipe`)**: IF, ID, EX, MEM, WB, with packed-struct registers (`pipe_pkg.sv`); a bubble is
the all-zeros value. Traps travel with the instruction and are reported in WB.
- Data hazards: forwarding from MEM and WB into the ALU inputs, the branch comparator and the store data; a load whose
  result is needed by the next instruction stalls ID for one cycle (the data then arrives by forwarding from WB).
- Control hazards: IF looks up a BTB (direct-mapped, full tags), a direction predictor (2-bit counters, bimodal or
  gshare) and a return-address stack. Each instruction carries what was predicted; EX recomputes the next PC and redirects
  (2-cycle flush) when it differs, which covers a wrong direction, a wrong target and a prediction on a non-branch. The
  BTB is trained on every conditional branch, jal and jalr, taken or not, with call and return flags (a call writes x1 or
  x5; a return is a jalr that reads one and writes none). The global history is shifted at fetch with the predicted
  outcome (once per instruction, never while a stall or hold repeats the fetch) and restored in EX on every redirect;
  training uses the history that the prediction used.
- Return stack: two copies. IF pushes and pops a speculative copy; EX applies the calls and returns that really execute
  to a committed copy (EX only sees correct-path instructions); every redirect overwrites the speculative copy with the
  committed one, undoing all wrong-path pushes and pops exactly.
- Multiply/divide: an iterative unit (`muldiv.sv`) producing `MUL_BITS` or `DIV_BITS` result bits per cycle. An M
  instruction holds EX for `32/bits + 2` cycles (`32/bits + 1` stall cycles): PC, IF/ID and ID/EX freeze, a bubble goes
  into MEM, the operands are latched in the first EX cycle (when forwarding is correct), and the result joins the normal
  result path. Signed operations work on magnitudes. Division by zero gives all ones (rem: the dividend); INT_MIN / -1
  gives INT_MIN (rem: 0); neither traps.
- The single-cycle core executes M combinationally with the language's own operators, a second independent
  implementation; the two agree through Spike.
- Memory waits: IF waits until the instruction has arrived (a bubble enters IF/ID meanwhile). A load or store in MEM
  holds its request (`dmem_req`) until `dmem_ready`; meanwhile IF, ID, EX and MEM are frozen and WB receives bubbles.
  A frozen EX has no effects (no redirect, no predictor, BTB or return-stack training, which would repeat every frozen
  cycle) and the multiply/divide unit is frozen through its `en` input. A frozen ID/EX re-captures the forwarded
  operands every cycle, because the producer they came from (the instruction in WB) retires while MEM waits.
- The memory (`mem.sv`) has a separate `ILATENCY` and `DLATENCY` (0 is the old same-cycle behaviour). The instruction
  port is sticky: ready once the same address has been presented for ILATENCY cycles, and ready while the address stays
  the same. The data port serves one access at a time: ready DLATENCY cycles after the request rises (or after the
  previous access completed); the read data is valid in the ready cycle and a write lands at its end.
- Instruction cache (`icache.sv`, `ICACHE=1`, off by default): direct-mapped, `ICACHE_SETS` sets of `2^ICACHE_LINE` words,
  between the core's fetch port and the memory's instruction port; the core's interface does not change. A hit is ready in
  the same cycle. A miss fills the whole line from memory, one word at a time starting with the first, so with memory
  latency L it costs words x (L + 1) cycles, after which the first word is accepted in its own cycle. A fill belongs to
  the line it started for: if the core moves to another line meanwhile it is abandoned and restarts from the first
  word, and a set that is only partly filled is invalid. No coherence with stores and no fence.i (programs must not
  modify their code). The cache reports line fills started (`perf_imiss`), the core reports accepted fetches
  (`perf_fetch`); the harness prints `icache: fetches=N misses=M`. The single-cycle core never uses the cache.
- Word-granular fill (`ICACHE_FILL=1`, `WORD_FILL=1`): one valid bit per word; a miss fetches only the word that was asked
  for and passes it to the core in the cycle it arrives, so a miss costs L cycles (what an access without a cache costs)
  and a hit costs nothing; a miss in another line of the same set replaces the tag and clears the other words. The
  whole-line fill stays the default. `perf_imiss` then counts word requests started, including wrong-path ones that a
  redirect abandons, so misses per fetch can exceed 100%.
- Burst mode (`IBURST`, input `iseq` of the memory's instruction port): a word whose address follows the previous word,
  when the requester asks for it (`iseq`) and the previous word was delivered, costs `IBURST` extra cycles instead of
  `ILATENCY`; the latency of a word is fixed when it starts. The default `IBURST = ILATENCY` means no burst advantage.
  Only the whole-line cache asks for bursts (words 1 to N-1 of a fill, `mem_seq`), so a fill costs (L + 1) + (N - 1)(B + 1)
  not-ready cycles, and the core's direct fetch and the word-fill cache are unchanged. This models a memory with a burst
  interface for cache fills, not one that makes all sequential fetches cheap.
- Data cache (`dcache.sv`, `DCACHE=1`, off by default): between the core's data port and the memory's data port;
  direct-mapped, write-through, no write-allocate, one valid bit per word, `DCACHE_SETS` sets of `2^DCACHE_LINE` words (the
  line size only decides which words share a tag, since a miss fetches only its word). A store (nonzero byte enable) always
  goes to memory and completes with it; if the word is cached, its copy is updated at the same edge (byte lanes merged). A
  load hit is ready at once and does not touch the memory; a load miss fetches its word and passes it on in the cycle it
  arrives. Memory is always current, so the cache never holds dirty data, and Spike, the trace and the exit store need
  nothing special. Only addresses inside the memory are cached: the memory ignores stores outside it, so a cached copy
  updated by such a store would disagree with it. `perf_dmiss` counts load misses (`dcache: misses=N` in the PERF line).
  The single-cycle core never uses the cache.
- Write-back data cache (`dcache_wb.sv`, `DCACHE_WB=1`): `DCACHE_WAYS` ways (1, 2 or 4; default direct-mapped), write-allocate,
  one valid and one dirty bit per word,
  one tag per set. The only state is in the arrays, so an abandoned request leaves a consistent cache. A hit (load or store)
  is ready at once, and a store hit sets the dirty bit. A request that finds another line in its set with dirty words first
  writes them back, one word per memory write, lowest index first (each completed write clears its dirty bit). Then a
  full-word store allocates without fetching, and a load or a partial store fetches its word (a partial store merges its
  bytes into it). A fetch that takes over a set replaces the tag and invalidates the set's other words. Addresses outside
  the memory go straight to it. Dirty words stay in the cache at the end of a run, so the memory differs from that of a
  write-through run; the trace and Spike compare retired values and are unaffected. `perf_dmiss` counts memory reads
  started and `perf_dwb` dirty words written back (`dcache: misses=N writebacks=M`).
- Associativity (`DCACHE_WAYS` = 2 or 4): per-way tags, valid and dirty bits and a true LRU rank per way and set (0 = most
  recently used); a hit, an allocation or a completed fetch makes its way rank 0 and ages the ways that were more recent. A
  line that is in no way takes over a victim: the lowest-numbered way with no valid word if there is one, else the least
  recently used; its dirty words are written back first, as in the direct-mapped cache. `DCACHE_SETS` is then the log2 of the
  sets per way, so the size in bytes is ways x sets x line x 4. The cost identities do not change. `WAYS = 1` reproduces the
  direct-mapped cache exactly (the four direct-mapped unit-test counts are unchanged).

**Configuration (Makefile variables)**

| Variable | Values | Meaning |
|---|---|---|
| `CORE` | `pipe` (default), `single` | which core the SoC simulation uses |
| `PRED` | `gshare` (default), `bimodal`, `none` | gshare: 1024 counters + 10 history bits; bimodal: 256 counters; none: predict not taken (BTB and stack off) |
| `RAS`, `RAS_DEPTH` | `1`, `3` | return stack and jalr targets in the BTB; log2 of the stack entries |
| `BTB_BITS` | `6` | log2 of the BTB entries |
| `MEM_LATENCY`, `IMEM_LATENCY`, `DMEM_LATENCY` | `0` | extra cycles per memory access, for both ports or each separately; the single-cycle core always uses 0 |
| `ICACHE`, `ICACHE_SETS`, `ICACHE_LINE` | `0`, `6`, `2` | instruction cache on/off, log2 of the sets, log2 of the words per line |
| `ICACHE_FILL` | `0` | cache fill policy: 0 = a miss fills the whole line, 1 = a miss fetches only the word asked for |
| `IMEM_BURST` | `IMEM_LATENCY` | extra cycles of an instruction fetch that continues a burst (at most `IMEM_LATENCY`); only the whole-line cache asks for bursts |
| `DCACHE`, `DCACHE_SETS`, `DCACHE_LINE` | `0`, `6`, `2` | data cache on/off (write-through, no write-allocate), log2 of the sets, log2 of the words per line |
| `DCACHE_WB` | `0` | data cache write policy: 0 = write-through, no write-allocate; 1 = write-back, write-allocate |
| `DCACHE_WAYS` | `1` | associativity of the write-back data cache (1, 2 or 4); `DCACHE_SETS` is then the log2 of the sets per way |
| `MUL_BITS`, `DIV_BITS` | `4`, `2` | result bits per cycle; must divide 32 |

## 2. Verification

- **Unit testbenches** for every module (`make test`, about 122 million checks): hand-derived directed cases plus random
  cases against an independent C++ model; the decoder is also swept over every opcode/funct3/funct7 combination.
- **Programs** (`make programs`): 12 self-checking programs, whose exit code names the first failing check.
- **Spike co-simulation** (`make cosim`): every retired instruction (PC, word, register and memory effects) of the 12
  programs, 230,706 instructions, is identical to Spike. Reference: Spike 1.1.1-dev (riscv-isa-sim 020edce6).
- **Fuzzing** (`make fuzz`): seeded random programs compared with Spike (forward-only control flow, a protected base
  register, dependency chains, store/load collisions, odd-offset jalr). Seeds 1-200 (300 items): 90,843 instructions;
  seeds 1000-1499 (600 items): 411,006. With M instructions (`FUZZ_M=m`; the old seeds still give the old programs):
  90,805 and 411,536 instructions, and 100 programs at each of the unit speeds 1/1 and 32/8.
- **Memory latency:** all programs, cosim and fuzz are repeated at latencies 1/1, 3/3, 5/5, 0/3, 3/0 and 2/5
  (instruction/data; `make waitcheck`), the wait accounting is checked exactly (data-wait = latency x memory
  accesses), and with instruction fetch at 0 a data latency L must add exactly L cycles per access (`make additive`).
- **Instruction cache:** `make cachecheck` runs all programs, Spike and both fuzzers with the cache in ten configurations (both fill policies, with and without a burst-mode memory)
  (tiny to 2 KiB, latencies 0 to 3); the results must not change and the fuzz totals must equal those without a cache.
  `make icache-report` checks the cost of the fills against their formula, which no functional test can.
- **Data cache:** `make dcachecheck` runs all programs, Spike, both fuzzers and the exact wait identity of the policy (write-through: data-wait = latency x
  (stores + load misses); write-back: see the next bullet) in fourteen configurations (both write policies, 1, 2 and 4 ways, with and without the instruction cache, data latencies 1 to
  5), and
  `make additive DCACHE=1` checks that, with instruction fetch at 0, a data latency L adds exactly L cycles per store and
  load miss (36 rows).
- **Write-back cache:** besides a cycle-by-cycle model, its unit test checks that every load returns the last value stored (a
  reference memory independent of the cache) and that for every touched address the cache or the memory holds that value, a
  clean cached word equals the memory and dirty implies valid. `make waitcheck DCACHE=1 DCACHE_WB=1` checks the identity
  data-wait = (L + 1) x write-backs + L x reads + L x accesses outside the memory.
- **Associativity:** `make dcache_ways` runs four 2-way and 4-way configurations with a model that implements LRU. Besides
  the checks of the direct-mapped test it verifies that the LRU ranks of every set are a permutation, that no line is in two
  ways, and directed sequences: free ways are filled first, a hit makes a line the most recently used, and a dirty LRU line
  is written back when it is replaced. The random address pool grows with the ways (more lines per set than ways), or the
  cache never replaces anything.
- **Regression:** `make regress` (quick) runs lint, the unit tests, programs, Spike co-simulation, both fuzzers, wait accounting,
  additivity and the seven default cycle counts against the expected values of the release; `make regress-full` adds
  `cachecheck` and `dcachecheck`. The v1.0 tag was verified with the full run and with a quick run in a fresh clone.
- **External checks:** the decoder's opcode/funct tables against the Cornell CS 3410 reference; the hand-assembled
  `first_loop.mem` (since deleted; `first_loop.S` replaced it) and the M encodings against the assembler. The other hand-written words in `decoder_tb.cpp` were not
  individually cross-checked (programs and Spike cover them indirectly).
- **Mutation checks.** A fault planted in the RTL must make the intended test fail:

| Fault planted | Caught by | Result |
|---|---|---|
| ALU arithmetic shift made logical | test_alu; cosim | code 21; cosim names the `srai` (instruction 70) |
| `blt` compared unsigned | test_branch | code 15 |
| `jalr` bit-0 clearing removed | test_jump | TRAP at the first odd target |
| `sb` byte enable always lane 0 | test_mem | code 43 |
| halfword select uses address bit 0 | test_mem | code 13 |
| `sltu` compared signed | fuzz | 20 of 20 seeds |
| load-use stall ignores rs2 | fuzz | 15 of 20 seeds (store data from a load) |
| predictor history restore without the shift | bpred unit test | 94,747 of 600,017 checks fail (bimodal unaffected) |
| BTB hit ignores the tag | btb unit test | 500,213 of 800,486 checks fail |
| return stack: entry copy missing on restore | ras unit test | 295,156 of 802,229 checks fail |
| return stack repair disabled in the core | bench_ras_stress | redirects 562 -> 1,081; no other test notices |
| mulhsu treats b as signed | muldiv unit test | 5,805 of 4,801,372 checks fail |
| mul decoded as illegal | decoder test | 80,165 of 4,239,056 checks fail |
| IF/ID not held during a multiply | test_muldiv; cosim | the instruction behind the mul vanishes (cosim mismatch at instruction 9) |
| held EX sends no bubble to MEM | fuzz with M | 20 of 20 seeds; first mismatch is the M instruction itself (result 0) |
| memory ready one cycle early | memlat unit test | 41,948 of 800,038 checks fail (latency 1) |
| memory write at the request's first edge | memlat unit test | 35,736 of 800,038 checks fail |
| multiplier done state advances while frozen | muldiv unit test | 316,821 of 6,268,070 checks fail |
| flush bubble tagged as load-use | accounting cross-check | `bench_sort`: load-use 4,181, flush 198, crosscheck MISMATCH |
| instruction-wait bubble tagged as data-wait | waitcheck | `bench_sort`: data-wait 98,246, expected 25,458 |
| frozen ID/EX does not re-capture operands | fuzz, instruction 0 / data 3 | 20 of 20 seeds (passes when the two latencies are equal) |
| cache tag array read at the wrong index | icache unit test | first failure `ready (hit)` |
| partly filled set stays valid | icache unit test | `old line is invalid after the abandoned fill`, wrong data |
| fill not abandoned when the core hits another line | icache unit test | `mem_addr`: the fill resumes at word 1 |
| cache ignores the memory's ready | icache report | all functional tests pass; extra/(misses x fill) falls from 0.67 / 0.95 to 0.17 / 0.21 (`first_loop`, `test_alu`) |
| word fill: a word hits when only the tag matches | icache unit test | `miss_start` and `rdata`: the neighbour word wrongly hits |
| word fill: a miss is not passed on when it arrives | icache unit test | `ready` fails at the first cold miss, at every latency |
| word fill: a word stored before the memory delivers it | icache unit test | passes at latency 0, fails from latency 1 (`ready` one cycle early) |
| word fill: a conflict keeps the old line's other words | icache unit test | `miss_start` and wrong `rdata` |
| burst granted after a word that was not delivered | membrst unit test | `after a word that was not ready: the full latency` (got 0, expected 3) |
| any new address counts as the next word | membrst unit test | `asked for but not sequential: the full latency` (got 0, expected 3) |
| burst latency forgotten after the first cycle | membrst unit test | `a burst continues after a pause on a ready word` (got 3, expected 0), in the directed part |
| cache asks for a burst on the first word too | icache unit test | `mem_seq` (got 1, expected 0) from latency 1 |
| cache never asks for a burst | icache unit test | `mem_seq` (got 0, expected 1) at latency 0 |
| data cache: a partial store leaves a stale cached word | dcache unit test | `a byte store changes only its lane` (got 0x11223344, expected 0x1122ab44) |
| data cache: byte lane 1 merges the wrong byte | dcache unit test | `and sees the new value` (got 0x11224444, expected 0x11223344) |
| data cache: a load miss does not fill the cache | dcache unit test | `mem_req` (got 1, expected 0), even at latency 0 |
| data cache: a store miss overwrites the resident word | dcache unit test | `with its own data` (got 0x77, expected 0x7722ab44) |
| data cache: a store hit completes before the memory does | dcache unit test | `ready` from latency 1; the store is lost (a functional failure, not only timing) |
| data cache: the memory's range is ignored (found by the first test run) | dcache unit test | `mem_req` (got 0, expected 1) on the second out-of-range load; the unfixed cache failed 234 checks with `rdata matches the memory` |
| write-back: no write-back on eviction | dcache_wb unit test | `mem_addr`, `mem_be`, `mem_wdata` |
| write-back: a store hit does not set the dirty bit | dcache_wb unit test | `mem_addr`: the wrong word is written back first |
| write-back: a partial store does not fetch its word | dcache_wb unit test | `mem_req` (got 0, expected 1) |
| write-back: the write-back carries the wrong word's data | dcache_wb unit test | `mem_wdata`; the second dirty word never reaches the memory |
| write-back: the dirty bit is not cleared after the write | dcache_wb unit test | `mem_addr`: the same word is written back again |
| write-back: the write goes to the new line's address | dcache_wb unit test | `mem_addr` and `rdata is the last value stored` (an update is lost) |
| write-back: the memory's range is ignored | dcache_wb unit test | `miss_start` (got 1, expected 0) |
| write-back: a takeover keeps the old valid bits | dcache_wb unit test | `mem_req` and `miss_start`: a stale word hits and the read never starts |
| associative: the LRU order is never updated | dcache_ways unit test | `mem_req` (got 1, expected 0) in the first 2-way configuration; the direct-mapped tests pass |
| associative: the victim is the most recently used way | dcache_ways unit test | `mem_req` and `miss_start` (got 1, expected 0), first 2-way configuration |
| associative: an empty way is not preferred as the victim | dcache_ways unit test | `mem_addr` and `mem_be`: a valid dirty line is evicted although a way is empty |
| associative: the ranks age the wrong ways | dcache_ways unit test | `mem_req` and `miss_start` (got 1, expected 0) |
| associative: a hit is served from the victim's way | dcache_ways unit test | `mem_req` (got 1, expected 0) |
| the eight write-back faults above, re-applied to the associative module | dcache_wb unit test (1-way part) | all caught as before; the lint rejected the first versions of "write-back to the new line's address" and "hit served from the victim's way" (`sel_tag` and `hit_way` unused), variants that keep them in use were caught |

## 3. Cycle accounting and workloads

Every cycle either retires an instruction or leaves a bubble in write-back, and every bubble carries the reason it was
created: fill, load-use, flush, multiply/divide hold, instruction wait, data wait. A bubble that is killed again keeps its
original cause, so `cycles = instructions + sum of bubbles` holds by construction (the harness prints `unaccounted`, which
must be 0, and `fill`, which must be 4). As an independent check the event counters (`perf_stall`, `perf_flush`,
`perf_mdstall`) are compared with the bubble counts: while nothing waits for memory, load-use = stalls, flush = 2 x
redirects and mul/div = holds (`crosscheck=OK`); with waits it prints `n/a`, since a flush that finds an empty slot loses
less than two cycles. With memory waits and no data cache, data-wait = latency x retired loads and stores, exactly (the cache identities are in 4.11 and 4.12). The single-cycle core
has IPC 1.000 everywhere.

- The hand-written tests are mostly taken branches (IPC 0.5-0.7) and are not representative.
- Benchmark kernels (all self-checking): `bench_sort` (insertion sort, 128 values), `bench_sieve` (primes below 1000),
  `bench_calls` (recursive fib(18) plus 400 indirect calls), `bench_collatz` (3n+1: a data-dependent branch),
  `bench_mix_m` (12x12 matrix multiply, 300 gcds, 300 signed divisions; built for rv32im, the others for rv32i).
- Verification programs, not benchmarks: `bench_ras_stress`, `test_muldiv` (generated by `scripts/gen_muldiv_test.py`).

## 4. Results

### 4.1 Branch handling (IPC, total cycles in brackets; `make perf-table`)

| Kernel | predict not taken | bimodal | gshare | bimodal + stack | gshare + stack |
|---|---|---|---|---|---|
| bench_sort | 0.676 (39,984) | 0.864 (31,296) | 0.860 (31,408) | 0.864 (31,296) | 0.860 (31,408) |
| bench_sieve | 0.686 (21,432) | 0.908 (16,194) | 0.898 (16,378) | 0.908 (16,194) | 0.898 (16,378) |
| bench_calls | 0.802 (135,529) | 0.796 (136,517) | 0.845 (128,705) | 0.912 (119,207) | 0.976 (111,395) |
| bench_collatz | 0.725 (24,436) | 0.893 (19,846) | 0.895 (19,792) | 0.893 (19,846) | 0.895 (19,792) |

Redirects (2 cycles each):

| Kernel | predict not taken | bimodal | gshare | bimodal + stack | gshare + stack |
|---|---|---|---|---|---|
| bench_sort | 4,486 | 142 | 198 | 142 | 198 |
| bench_sieve | 2,863 | 244 | 336 | 244 | 336 |
| bench_calls | 13,256 | 13,750 | 9,844 | 5,095 | 1,189 |
| bench_collatz | 3,359 | 1,064 | 1,037 | 1,064 | 1,037 |

Where the remaining lost cycles go (gshare + stack): `bench_sort` 91% load-use stalls (3,983), 9% redirects;
`bench_sieve` 60% stalls (998), 40% redirects; `bench_calls` 89% redirects (1,189); `bench_collatz` 99.8% redirects
(near-random branch). The load-use stall is already one cycle; only compiler scheduling can remove it.

### 4.2 Offline predictor study (`make bp`)
The retirement trace gives each conditional branch's outcome (next PC != PC+4), replayed through predictors. Cross-check:
taken branches + jal + jalr from the trace equal the hardware flush counts exactly.

| Direction accuracy | bench_sort | bench_sieve | bench_calls | bench_collatz |
|---|---|---|---|---|
| conditional branches | 8,485 | 4,028 | 9,562 | 4,574 |
| always not taken | 47.2% | 31.4% | 59.3% | 26.6% |
| backward taken | 98.5% | 91.1% | 51.0% | 71.1% |
| bimodal, 16 / 256 counters | 98.4% | 94.0% | 53.1% / 52.1% | 76.8% |
| gshare, 256 counters | 97.9% | 92.5% | 92.7% | 73.5% |
| gshare, 1024 counters | 97.7% | 92.0% | 93.0% | 77.4% |

- `bench_collatz` has a real data-dependent branch (1.46 conditional branches per step); no predictor passes 77.4%.
- On the recursive `bench_calls`, bimodal is worse than no prediction (0.796 vs 0.802) and gshare reaches 93%: the
  `n < 2` branch follows the recursion pattern, so history helps. (Not yet confirmed by varying the history length.)
- The kernels have few static branches, so table size has no effect; capacity questions need a larger workload.
- The model's projection for bimodal (0.864 / 0.898 / 0.794 / 0.893) is matched by the hardware (0.864 / 0.908 / 0.796 /
  0.893); the +0.010 on `bench_sieve` is the 96 `jal` that the model charged 2 cycles and the BTB predicts. Bimodal
  flush counts equal the model's mispredictions + jalr + 1 or 2; gshare differs by -1, +11, +8, +3 flushes (my
  explanation, unverified: the hardware history is speculative and only includes branches the BTB knows).
- A wrong predictor or history never breaks correctness, only the redirect count, so cosim and fuzz cannot see it.

### 4.3 Return stack
- `bench_calls` with gshare: 128,705 -> 111,395 cycles (IPC 0.845 -> 0.976). The stack removes exactly 8,655 redirects
  with either direction predictor (13,750 -> 5,095 and 9,844 -> 1,189). 509 `jalr` redirects remain (9,164 - 8,655):
  about 400 are the indirect calls through a pointer table (the BTB keeps only the last target), about 109 I have not
  attributed. About 680 conditional-branch mispredictions remain.
- Stack depth 2, 4, 8 and 16 entries all give 1,189 redirects (32 entries: 1,188). My explanation, unverified: fib
  returns to the same address at every depth, so an overflowed stack still holds the right value. This kernel cannot
  measure stack size.
- `bench_calls` gives identical results with the repair disabled, so no kernel exercises it. `bench_ras_stress` does: a
  coin-flip branch (bit 0 of xorshift32, which changes 505 times in 1,000 iterations) whose wrong path contains a call
  or a return.

| Configuration | Redirects | Cycles | IPC |
|---|---|---|---|
| stack off | 2,070 | 17,682 | 0.766 |
| stack on, repair on | 562 | 14,666 | 0.923 |
| stack on, repair off (mutation) | 1,081 | 15,704 | 0.862 |

### 4.4 M extension
- `test_muldiv`: every operation on 16 x 16 interesting values (2,048 checks; expected values from a Python model whose
  identities were checked), 7,431 instructions identical to Spike on both cores. Stalls = 256 x (4 x (32/m + 1) + 4 x
  (32/d + 1)) exactly: 67,584 / 26,624 / 7,168 at unit speeds 1/1, 4/2, 32/8.
- `bench_mix_m` (40,867 instructions, 627 redirects, 0 load-use stalls): gcc emitted 1,728 multiply-type and 4,042
  divide-type instructions (3,442 remu from the gcds, 300 div, 300 rem) and no library calls. Stalls =
  `muls x (32/m + 1) + divs x (32/d + 1)`, matched exactly at every speed:

| MUL_BITS / DIV_BITS | mul/div stalls | cycles | IPC |
|---|---|---|---|
| 1 / 1 | 190,410 | 232,535 | 0.176 |
| 2 / 2 | 98,090 | 140,215 | 0.291 |
| 4 / 2 (default) | 84,266 | 126,391 | 0.323 |
| 8 / 4 | 45,018 | 87,143 | 0.469 |
| 32 / 8 | 23,666 | 65,791 | 0.621 |

- Divides are 81.5% of the stalls at the default speed. Estimates from the formula (not measured): the divider from 2
  to 4 bits per cycle would save about 32,336 cycles, the multiplier from 4 to 8 about 6,912. 2/2 -> 4/2 changes only
  the multiplier and saved exactly 13,824 (1,728 x 8). There are no area or clock numbers, so only the cycle half of the
  speed/area trade-off is known.

### 4.5 Memory latency
Pipeline IPC with both ports at the same latency (extra cycles per access):

| Latency | 0 | 1 | 3 | 5 |
|---|---|---|---|---|
| bench_sort | 0.860 | 0.495 | 0.215 | 0.151 |
| bench_calls | 0.976 | 0.465 | 0.216 | 0.151 |
| bench_mix_m | 0.323 | 0.242 | 0.166 | 0.129 |

Latency 3 on one port only (total cycles):

| Kernel | both 0 | instruction side 3 | data side 3 | both 3 |
|---|---|---|---|---|
| bench_sort | 31,408 | 108,500 | 56,866 | 125,473 |
| bench_calls | 111,395 | 437,234 | 209,336 | 502,529 |
| bench_mix_m | 126,391 | 237,452 | 138,490 | 245,519 |

- The extra cycles on the instruction side are 3.0x, 3.3x and 9.2x those on the data side, so the instruction cache
  comes first.
- With instruction fetch at 0, data latency L adds exactly L cycles per memory access (`make additive`, 36 rows).
- The two are not additive: with both at 3, the cost is 8,485 (sort), 32,646 (calls) and 4,032 (mix) cycles below the sum
  of the separate extras, exactly memory accesses minus one. My guess, unverified: the sticky instruction port keeps
  counting while a data access freezes the front end.
- Flush and load-use bubbles disappear from the totals at latency 3 and above (the redirect count is unchanged). My
  explanation, unverified: with a slow fetch the instructions arrive spaced apart, so a consumer never directly follows
  its load, and a flush finds empty slots whose cost is already counted as instruction wait.

### 4.6 Instruction cache
Cache of 64 sets x 4 words (1 KiB), instruction latency 3, data latency 0, so a miss costs 16 cycles. Total cycles;
misses are line fills started, as a percentage of the accepted fetches (`make icache-report`):

| Program | latency 0 | no cache | cache | misses | miss % |
|---|---|---|---|---|---|
| first_loop | 31 | 88 | 63 | 3 | 12.50 |
| test_alu | 240 | 702 | 1,153 | 60 | 32.61 |
| test_branch | 348 | 984 | 1,671 | 90 | 35.02 |
| test_jump | 152 | 392 | 686 | 39 | 35.45 |
| test_mem | 369 | 1,116 | 1,799 | 92 | 31.19 |
| bench_sort | 31,408 | 108,500 | 31,662 | 23 | 0.08 |
| bench_sieve | 16,378 | 59,492 | 16,584 | 14 | 0.09 |
| bench_calls | 111,395 | 437,234 | 111,859 | 37 | 0.03 |
| bench_collatz | 19,792 | 72,934 | 19,997 | 18 | 0.10 |
| bench_ras_stress | 14,666 | 55,280 | 14,775 | 9 | 0.06 |
| test_muldiv | 36,403 | 52,296 | 36,582 | 16 | 0.21 |
| bench_mix_m | 126,391 | 237,452 | 126,902 | 82 | 0.20 |

- Loops: the cache brings the kernels to within 0.4% to 1.3% of their zero-latency times (`bench_sieve` +1.26%, `bench_collatz` +1.04%) (`bench_sort` 3.4x faster than
  without a cache, `bench_calls` 3.9x).
- Straight-line code is slower with the cache than without: the four test programs take 61% to 75% more cycles
  (`test_alu` 702 -> 1,153). A fill of N words costs N x (L + 1) cycles and the words are then accepted one per cycle,
  so N x (L + 2) per N instructions: 5 instead of 4 cycles per instruction at latency 3 when every word is used, and
  worse when lines are used only partly (`test_alu`: 60 fills for 184 fetched instructions, since taken branches skip
  words). The whole-line fill is the cost to remove.
- The extra cycles over latency 0 are 0.86 to 0.97 of (misses x fill) for the straight-line programs, 0.69 to 0.78 for
  most loop kernels and 0.39 for `bench_mix_m`. My explanation, unverified: fills cut short by a redirect, and fills hidden
  behind other stalls (the multiply/divide holds). `bench_sort` has 23 misses for about 16 lines of code (unverified:
  wrong-path lines and fills restarted after a redirect).
- A cache that ignores the memory's ready signal passes every functional test (the data is still right); only this
  report shows it (the ratio of `test_alu` falls from 0.95 to 0.21).

### 4.7 Cache size and line size (`scripts/icache_sweep.py`, `bench_bigloop`)
`bench_bigloop` (generated by `scripts/gen_bigloop.py`, not in `PROGRAMS`; `make run PROG=bench_bigloop`): a loop of 1,000
instructions (4,056 bytes of code) run 16 times, 16,039 instructions, identical to Spike. Latency 0: 16,069 cycles with 13
redirects (my explanation, unverified: gshare needs about ten iterations for its history to saturate). Instruction latency
3, data latency 0, no cache: 64,186 cycles. With the cache, cycles (line fills per 100 fetches):

| Cache size | 2-word lines | 4-word lines | 8-word lines |
|---|---|---|---|
| 512 B and 1 KiB | 80,236 (50.08) | 80,356 (25.13) | 80,612 (12.57) |
| 2 KiB | 78,916 (49.06) | 79,156 (24.66) | 79,652 (12.38) |
| 4 KiB and 8 KiB | 20,116 (3.23) | 20,116 (1.65) | 20,132 (0.79) |

- A sharp knee at the size of the loop: below it every line misses on every pass, 5 cycles per instruction, which is 25%
  slower than no cache; above it only the cold misses remain (4 cycles per code word) and the loop runs 3.2x faster than
  without a cache. The fill-formula predictions (64,156 / 20,105 / 80,195 cycles) were within 0.05% to 0.5%. The small dip
  at 2 KiB is explained exactly in 4.8: the tail of the loop survives the second half's pass.
- `test_alu` (code that runs once): the cache size makes no difference from 512 B to 8 KiB; the line size does: 1,010 /
  1,153 / 1,182 cycles for 2, 4 and 8-word lines against 702 without a cache (latency 0: 240). The fill cost is about 4
  cycles per word of code span (fills x words x 4 is roughly 995, 960 and 928 cycles), including the words that taken
  branches skip and a no-cache fetch never pays for.
- `bench_mix_m`: 126,882 / 126,902 / 126,935 cycles for 2, 4 and 8-word lines from 1 KiB up; only 512 B with 8-word lines
  differs (126,967), so its code is under 512 bytes.
- With this memory (every word costs L + 1 cycles, no bursts) a whole-line fill cannot beat fetching the words one at a
  time on first touch; it only wins through reuse, so line size cannot help until the memory has a burst mode.

### 4.8 Word-granular fill (`ICACHE_FILL=1`)
Instruction latency 3, data latency 0, `ICACHE_FILL=1 python3 scripts/icache_sweep.py 3 bench_bigloop test_alu bench_mix_m`.
Cycles (word requests started per 100 fetches):

| bench_bigloop (no cache 64,186) | 2-word lines | 4-word lines | 8-word lines |
|---|---|---|---|
| 512 B and 1 KiB | 64,186 (100.09) | 64,186 (100.09) | 64,186 (100.09) |
| 2 KiB | 63,196 (98.03) | 63,286 (98.22) | 63,466 (98.59) |
| 4 KiB and 8 KiB | 19,096 (6.37) | 19,096 (6.37) | 19,096 (6.37) |

`test_alu`: 702 cycles (127.27) at every size and line size; `bench_mix_m`: 126,770 (0.46) at every size and line size.
Against the whole-line fill (4-word lines) and no cache:

| | whole line | word fill | no cache |
|---|---|---|---|
| bench_bigloop, cache holds the loop | 20,116 | 19,096 | 64,186 |
| bench_bigloop, 1 KiB cache | 80,356 | 64,186 | 64,186 |
| test_alu | 1,153 | 702 | 702 |
| bench_mix_m | 126,902 | 126,770 | 237,452 |

- The word fill is never slower than no cache (the sweep checks every cell: none is more than 0.2% slower) and keeps the
  whole gain from reuse: a miss costs L = 3 cycles instead of L + 1, so cold code costs 3 cycles per word instead of 4.
  Predicted 19,159 after a correction (see lessons), measured 19,096.
- Cache size and line size matter only through conflicts: identical results for every line size above the knee, and
  below it. The dip at 2 KiB is exact: the loop is 1,002 words, the cache holds 512, so the second half of a pass
  overwrites everything except cache offsets 490-511; the whole lines inside that region survive and hit on the next
  15 passes: 22, 20 and 16 words, a saving of 3 cycles per hit (word fill) or 4 (line fill), which gives 990 / 900 / 720
  and 1,320 / 1,200 / 960 cycles, the six measured savings to the cycle.
All programs, 1 KiB cache with 4-word lines, instruction latency 3 (`ICACHE_FILL=1 make icache-report`):

| Program | latency 0 | no cache | word fill | word requests per 100 fetches |
|---|---|---|---|---|
| first_loop | 31 | 88 | 52 | 63.16 |
| test_alu | 240 | 702 | 702 | 127.27 |
| test_branch | 348 | 984 | 984 | 131.60 |
| test_jump | 152 | 392 | 392 | 134.94 |
| test_mem | 369 | 1,116 | 1,116 | 123.69 |
| bench_sort | 31,408 | 108,500 | 31,587 | 0.38 |
| bench_sieve | 16,378 | 59,492 | 16,527 | 0.45 |
| bench_calls | 111,395 | 437,234 | 111,736 | 0.12 |
| bench_collatz | 19,792 | 72,934 | 19,936 | 0.30 |
| bench_ras_stress | 14,666 | 55,280 | 14,735 | 0.46 |
| test_muldiv | 36,403 | 52,296 | 36,486 | 0.75 |
| bench_mix_m | 126,391 | 237,452 | 126,770 | 0.46 |

The straight-line programs equal their no-cache numbers exactly, and the loop kernels are within 0.2% to 0.9% of their
zero-latency times.

- This policy gives up spatial locality, and with a memory where every word costs the same there was none to gain. A
  burst-capable memory is the subject of 4.9.

### 4.9 Burst-mode memory and the line fill
Instruction latency 3, burst latency 0 (`IMEM_BURST=0`), so a line fill of N words costs 3 + 1 + (N - 1) = N + 3 cycles. All
programs, 1 KiB cache with 4-word lines (`make icache-report`), total cycles:

| Program | latency 0 | no cache | line fill, no burst | word fill | line fill, burst 0 |
|---|---|---|---|---|---|
| first_loop | 31 | 88 | 63 | 52 | 45 |
| test_alu | 240 | 702 | 1,153 | 702 | 622 |
| test_branch | 348 | 984 | 1,671 | 984 | 897 |
| test_jump | 152 | 392 | 686 | 392 | 380 |
| test_mem | 369 | 1,116 | 1,799 | 1,116 | 971 |
| bench_sort | 31,408 | 108,500 | 31,662 | 31,587 | 31,518 |
| bench_sieve | 16,378 | 59,492 | 16,584 | 16,527 | 16,467 |
| bench_calls | 111,395 | 437,234 | 111,859 | 111,736 | 111,598 |
| bench_collatz | 19,792 | 72,934 | 19,997 | 19,936 | 19,880 |
| bench_ras_stress | 14,666 | 55,280 | 14,775 | 14,735 | 14,712 |
| test_muldiv | 36,403 | 52,296 | 36,582 | 36,486 | 36,472 |
| bench_mix_m | 126,391 | 237,452 | 126,902 | 126,770 | 126,614 |

The burst line fill beats the word fill and no cache on every program (`test_alu` 11% faster than no cache, `test_mem` 13%,
`test_branch` 9%, `test_jump` 3%). The sweep (`IMEM_BURST=0 python3 scripts/icache_sweep.py 3 bench_bigloop test_alu
bench_mix_m`), cycles (fills per 100 fetches):

| bench_bigloop (no cache 64,186) | 2-word lines | 4-word lines | 8-word lines |
|---|---|---|---|
| 512 B and 1 KiB | 56,173 (50.08) | 44,194 (25.13) | 38,255 (12.57) |
| 2 KiB | 55,348 (49.06) | 43,669 (24.66) | 37,925 (12.38) |
| 4 KiB and 8 KiB | 18,598 (3.23) | 17,839 (1.65) | 17,465 (0.79) |

`test_alu`: 713 / 622 / 552 cycles at every size (no cache 702); `bench_mix_m`: 126,699 / 126,614 / 126,578 from 1 KiB up.

- Cost model: cycles = (latency-0 cycles) + (words that miss) x fill / N, with fill = (L + 1) + (N - 1)(B + 1). Above the knee
  (1,014 cold words) it predicts 18,604 / 17,844 / 17,463 against 18,598 / 17,839 / 17,465 measured (within 0.03%); below it
  (16,032 words) 56,149 / 44,125 / 38,113 against 56,173 / 44,194 / 38,255 (0.04% to 0.37%, the error grows with the line size;
  unexplained).
- Break-even: a line fill beats fetching word by word (L cycles per word) on fully used lines only when (N - 1)(L - B - 1) >= 2.
  For L = 3: all N >= 2 at B = 0, N >= 4 at B = 1 (N = 2 ties), never at B = 2. Derived from the model; confirmed at B = 0, 1 and 2 in 4.10.
- Within 2 to 8 words, longer lines won everywhere at B = 0: a word that a taken branch skips costs one cycle. A line-size
  optimum needs a larger burst latency and longer lines.

### 4.10 Line size and burst latency
`SWEEP_SIZES="1024 4096" SWEEP_LINES="1 2 3 4 5" IMEM_BURST=<b> python3 scripts/icache_sweep.py 3 bench_bigloop test_alu
test_branch`: instruction latency 3, data latency 0, lines of 2, 4, 8, 16 and 32 words, B = burst latency. No cache:
`bench_bigloop` 64,186, `test_alu` 702, `test_branch` 984; word fill: `bench_bigloop` 64,186 (1 KiB) and 19,096 (4 KiB). Cycles:

| bench_bigloop, 1 KiB (below the knee) | 2 | 4 | 8 | 16 | 32 |
|---|---|---|---|---|---|
| B = 0 | 56,173 | 44,194 | 38,255 | 35,239 | 33,989 |
| B = 1 | 64,194 | 56,248 | 52,374 | 50,374 | 49,861 |
| B = 2 | 72,215 | 68,302 | 66,493 | 65,509 | 65,733 |

| bench_bigloop, 4 KiB (holds the loop) | 2 | 4 | 8 | 16 | 32 |
|---|---|---|---|---|---|
| B = 0 | 18,598 | 17,839 | 17,465 | 17,284 | 17,189 |
| B = 1 | 19,104 | 18,598 | 18,354 | 18,244 | 18,181 |
| B = 2 | 19,610 | 19,357 | 19,243 | 19,204 | 19,173 |

| test_alu (any cache size; no cache 702) | 2 | 4 | 8 | 16 | 32 |
|---|---|---|---|---|---|
| B = 0 | 713 | 622 | 552 | 519 | 516 |
| B = 1 | 812 | 799 | 762 | 744 | 764 |
| B = 2 | 911 | 976 | 972 | 969 | 1,012 |

| test_branch (any cache size; no cache 984) | 2 | 4 | 8 | 16 | 32 |
|---|---|---|---|---|---|
| B = 0 | 988 | 897 | 808 | 791 | 796 |
| B = 1 | 1,121 | 1,155 | 1,116 | 1,151 | 1,199 |
| B = 2 | 1,254 | 1,413 | 1,424 | 1,511 | 1,602 |

- The fill-cost model (4.9) holds above the knee within -0.04% to +0.16% for every B. Below the knee its error grows with the
  line size: +0.04% (2 words) to +1.15% (32 words) at B = 0, up to +1.65% at B = 2; unexplained.
- Break-even regimes confirmed on fully used lines below the knee: B = 0 every line size wins (32 words: 47% fewer cycles
  than no cache); B = 1 two-word lines tie (+8 cycles) and four words or more win by 12% to 22%; B = 2 every line size loses
  (best 65,509, +2.1%). At B = 2 the 1 KiB loop turns up at 32 words (65,509 -> 65,733), which the model does not predict.
- The line-size optimum shrinks as B approaches the access latency: `test_alu` 32 words (flat from 16), 16, 2; `test_branch`
  16, 8, 2 for B = 0, 1, 2. `test_branch` zigzags at B = 1 (guess, unverified: where the branch targets land inside lines).
- Run-once branchy code (where the word fill equals no cache): the line fill wins only at B = 0 (`test_alu` -26.5% at 32 words,
  `test_branch` -19.6% at 16); at B = 1 the best is +6.0% and +13.4%, at B = 2 +29.8% and +27.4%. For code with reuse
  (4 KiB loop against the word fill's 19,096): B = 0 wins by 2.6% to 10.0%, B = 1 wins from four words (2.6% to 4.8%, two
  words tie), B = 2 loses (+0.4% to +2.7%).
- Rule of thumb from L = 3 only: a line fill pays on code with reuse when B <= 1, on run-once branchy code only when B = 0, and
  with B = 2 the word fill is the right policy. L was not varied.

### 4.11 Data cache (write-through, no write-allocate)
Data latency 3, instruction latency 0, a 1 KiB cache with 4-word lines (`python3 scripts/dcache_report.py 3 6 2`); total cycles,
loads and stores retired, load misses, and the share of the cycles saved against no cache:

| Program | latency 0 | no cache | cache | loads | stores | load misses | hit % | saved % |
|---|---|---|---|---|---|---|---|---|
| first_loop | 31 | 34 | 34 | 0 | 1 | 0 | 0.0 | 0.0 |
| test_alu | 240 | 243 | 243 | 0 | 1 | 0 | 0.0 | 0.0 |
| test_branch | 348 | 351 | 351 | 0 | 1 | 0 | 0.0 | 0.0 |
| test_jump | 152 | 155 | 155 | 0 | 1 | 0 | 0.0 | 0.0 |
| test_mem | 369 | 582 | 444 | 55 | 16 | 9 | 83.6 | 23.7 |
| bench_sort | 31,408 | 56,866 | 44,152 | 4,366 | 4,120 | 128 | 97.1 | 22.4 |
| bench_sieve | 16,378 | 25,243 | 22,999 | 998 | 1,957 | 250 | 74.9 | 8.9 |
| bench_calls | 111,395 | 209,336 | 160,067 | 16,523 | 16,124 | 100 | 99.4 | 23.5 |
| bench_collatz | 19,792 | 19,795 | 19,795 | 0 | 1 | 0 | 0.0 | 0.0 |
| bench_ras_stress | 14,666 | 14,669 | 14,669 | 0 | 1 | 0 | 0.0 | 0.0 |
| test_muldiv | 36,403 | 44,086 | 44,086 | 2,560 | 1 | 2,560 | 0.0 | 0.0 |
| bench_mix_m | 126,391 | 138,490 | 129,511 | 3,600 | 433 | 607 | 83.1 | 6.5 |

- Exact identities, all 12 rows: without a cache, cycles - cycles(latency 0) = L x (loads + stores); with it, = L x (stores + load
  misses) (`bench_sort`: 56,866 - 31,408 = 25,458 = 3 x 8,486; 44,152 - 31,408 = 12,744 = 3 x (4,120 + 128)).
- Predictions made before running: hit rate above 95% (97.1%) and about 20% saved (22.4%) for `bench_sort`; above 99% (99.4%)
  and 20% to 25% (23.5%) for `bench_calls`; about 75% (74.9%) for `bench_sieve`; 70% to 95% (83.1%) for `bench_mix_m`; nothing saved
  for the two programs without data accesses.
- Write-through leaves the stores' share of the data wait in place, so only the loads' share can be removed:

| | data wait, no cache -> cache | removed | stores' share of the memory operations |
|---|---|---|---|
| bench_sort | 25,458 -> 12,744 | 49.9% | 48.6% |
| bench_calls | 97,941 -> 48,672 | 50.3% | 49.4% |
| bench_sieve | 8,865 -> 6,621 | 25.3% | 66.2% |
| bench_mix_m | 12,099 -> 3,120 | 74.2% | 10.7% |
| test_mem | 213 -> 75 | 64.8% | 22.5% |

- `test_muldiv` reads a 10 KB table once (2,560 loads, all misses): a word-granular cache cannot help streaming reads, and costs
  nothing either.

### 4.12 Write-back data cache
Data latency 3, instruction latency 0, 1 KiB cache with 4-word lines (`python3 scripts/dcache_report.py 3 6 2`); total cycles:

| Program | latency 0 | no cache | write-through | write-back | reads | write-backs | write-back vs write-through |
|---|---|---|---|---|---|---|---|
| test_mem | 369 | 582 | 444 | 390 | 6 | 0 | -12.2% |
| bench_sort | 31,408 | 56,866 | 44,152 | 31,411 | 0 | 0 | -28.9% |
| bench_sieve | 16,378 | 25,243 | 22,999 | 17,131 | 250 | 0 | -25.5% |
| bench_calls | 111,395 | 209,336 | 160,067 | 111,430 | 4 | 5 | -30.4% |
| bench_mix_m | 126,391 | 138,490 | 129,511 | 129,099 | 467 | 326 | -0.3% |
| test_muldiv | 36,403 | 44,086 | 44,086 | 44,086 | 2,560 | 0 | 0.0% |

`first_loop`, `test_alu`, `test_branch`, `test_jump`, `bench_collatz` and `bench_ras_stress` access data only with the exit
store and take 34 / 243 / 351 / 155 / 19,795 / 14,669 cycles in all three configurations.

- Exact identity, all 12 rows: cycles - cycles(latency 0) = (L + 1) x write-backs + L x reads + L x accesses outside the memory
  (the exit store). `bench_mix_m`: 129,099 - 126,391 = 2,708 = 4 x 326 + 3 x 467 + 3; `bench_calls`: 35 = 4 x 5 + 3 x 4 + 3;
  `bench_sieve`: 753 = 3 x 250 + 3; `test_mem`: 21 = 3 x 6 + 3.
- `bench_sort` has no reads and no write-backs: each array word is first written in full, so it is allocated without a fetch, and
  the 512 B array fits. Its data wait falls from 12,744 cycles (write-through) to the 3 of the exit store; `bench_calls`
  from 48,672 to 35 (99.9%). `bench_sieve`: byte stores are partial, so the first touch of each word fetches (250 reads).
- `bench_mix_m` is the exception: its arrays (3 x 576 B = 1,728 B) exceed the cache, so 467 reads and 326 write-backs
  remain and write-back gains only 0.3%.
- Predictions made before running: `bench_sort` 31,411 to 31,560 (31,411), `bench_calls` 111,400 to 111,700 (111,430),
  `bench_sieve` 16,400 to 17,600 (17,131), `bench_mix_m` 126,391 to 129,511 (129,099); savings of about 29% and 30% over
  write-through (28.9% and 30.4%).

### 4.13 Data cache size sweep and the conflict kernel
`python3 scripts/dcache_sweep.py 3 <programs>` (data latency 3, instruction latency 0, 4-word lines): cycles (memory reads started
/ dirty words written back). Sizes of 2 KiB to 8 KiB are identical, so only the distinct columns are shown.

| bench_mix_m (no cache 138,490) | 512 B | 1 KiB | 2 KiB and up |
|---|---|---|---|
| write-through | 132,676 (1,662) | 129,511 (607) | 128,986 (432) |
| write-back | 133,033 (1,637 / 432) | 129,099 (467 / 326) | 126,394 (0 / 0) |

| bench_sieve (no cache 25,243) | 512 B | 1 KiB and up |
|---|---|---|
| write-through | 22,999 (250) | 22,999 (250) |
| write-back | 27,398 (1,719 / 1,465) | 17,131 (250 / 0) |

| bench_sort (no cache 56,866) | 512 B | 1 KiB and up |
|---|---|---|
| write-through | 44,176 (136) | 44,152 (128) |
| write-back | 31,479 (12 / 8) | 31,411 (0 / 0) |

`bench_conflict` (`scripts/gen_conflict.py`, not in `PROGRAMS`): two arrays of 64 words, 1,024 bytes apart, read alternately 16
times, 8,863 instructions, 2,048 loads and 129 stores, a 512 B footprint; latency 0: 8,975 cycles.

| bench_conflict (no cache 15,506) | 512 B and 1 KiB | 2 KiB and up |
|---|---|---|
| write-through | 15,506 (2,048) | 9,746 (128) |
| write-back | 15,634 (2,048 / 128) | 8,978 (0 / 0) |

- Exact identities hold in all 14 distinct rows of the first three tables and all rows of the last (write-through:
  cycles - cycles(latency 0) = L x (stores + reads); write-back: (L + 1) x write-backs + L x reads + L x unmapped accesses).
- `bench_mix_m`: from 2 KiB the write-back data wait is only the exit store (126,394), so its loss at 1 KiB is capacity
  (1,728 B of arrays in 1,024 B). Predicted exactly: 126,394 and 128,986 from 4 KiB.
- Write-allocate can lose: `bench_sieve` at 512 B takes 27,398 cycles with write-back, against 22,999 with write-through and
  25,243 with no cache. A partial store that misses costs a fetch and later a write-back (two accesses instead of one). Write-back
  wins when the working set fits (`bench_sort` at 512 B still gains 28.7% over write-through) and loses when it does not
  (`bench_mix_m` at 512 B: +0.3%).
- `bench_conflict`, predicted exactly from the access counts: with the arrays one cache size apart, every load misses in a
  1 KiB direct-mapped cache although the data fit twice over: write-through gains nothing (+6,531 equals no cache) and write-back
  loses 2% (+6,659: 128 write-backs, 64 when B's initialisation evicts A and 64 when the first pass evicts B's dirty lines). At
  2 KiB the arrays map to different sets and the data wait nearly vanishes (+3 for write-back).

### 4.14 Associativity (write-back data cache)
`SWEEP_WAYS=<n> python3 scripts/dcache_sweep.py 3 <programs>`: data latency 3, instruction latency 0, 4-word lines; sizes are in
bytes, so the sets per way shrink as the ways grow. Cycles (memory reads started / dirty words written back):

| bench_conflict (no cache 15,506) | 1-way | 2-way | 4-way |
|---|---|---|---|
| 512 B and 1 KiB | 15,634 (2,048 / 128) | 8,978 (0 / 0) | 8,978 (0 / 0) |
| 2 KiB and up | 8,978 (0 / 0) | 8,978 (0 / 0) | 8,978 (0 / 0) |

| bench_mix_m (no cache 138,490) | 1-way | 2-way | 4-way |
|---|---|---|---|
| 512 B | 133,033 (1,637 / 432) | 132,682 (1,520 / 432) | 134,032 (1,970 / 432) |
| 1 KiB | 129,099 (467 / 326) | 129,234 (448 / 374) | 128,806 (340 / 348) |
| 2 KiB and up | 126,394 (0 / 0) | 126,394 (0 / 0) | 126,394 (0 / 0) |

| bench_sieve (no cache 25,243) | 1-way | 2-way |
|---|---|---|
| 512 B | 27,398 (1,719 / 1,465) | 27,928 (1,793 / 1,542) |
| 1 KiB and up | 17,131 (250 / 0) | 17,131 (250 / 0) |

- The conflict kernel confirms the prediction exactly: a 512 B 2-way or 4-way cache gives what the direct-mapped cache needed 2 KiB
  for (8,978 cycles, no reads, no write-backs), a factor of four in capacity.
- Associativity does not help when the working set exceeds the cache, and can hurt: `bench_mix_m` moves between -0.26% and
  +0.75% against direct mapping at 512 B and between +0.10% and -0.23% at 1 KiB, not monotonically with the ways, and
  `bench_sieve` at 512 B is 1.9% slower with two ways. My guess, unverified: LRU evicts exactly the line a loop needs next when
  it sweeps an array a little larger than the cache, and direct mapping by luck keeps part of it. I did not predict these
  numbers (I said I could not).
- The cost identities hold in all rows checked (for example `bench_mix_m`, 4-way, 512 B: 134,032 - 126,391 = 7,641 =
  4 x 432 + 3 x 1,970 + 3). All other predictions held: `bench_sieve` and `bench_mix_m` are unchanged from 1 KiB and 2 KiB up.

## 5. Mistakes and lessons
- The `BYPASS` loop in the single-cycle core was found while designing it, not by a test.
- Forwarding a load took its address: the directed programs passed, the fuzzer failed 199 of 200 seeds.
- A syntax error in the shared linker script broke every program build at once.
- `crt0` ending in `j .` made the flush count off by 2 (the jump redirected one cycle before the exit store); it now ends
  in `ebreak`.
- Spike has a device at 0x10000000: giving it RAM there failed with an overlap error; the exit address moved.
- Wrong guess: that gcc had made the Collatz branch branch-free (the predictor study showed it did not).
- Wrong guess: that return-stack depth would matter on fib (it does not); and disabling the stack repair changed
  nothing on any kernel, which showed that none of them tested it, hence `bench_ras_stress`.
- Mutations that left a signal unread were rejected by the lint and tested nothing; they were redone with mutations
  that keep every signal in use.
- Equal retired-instruction totals at two unit speeds say nothing about whether the speed parameters reached the
  build; the stall counter does.

- The memory test was a separate block that was skipped, so the new memory module went untested for one step; the only
  sign was `No rule to make target 'memlat'`.
- A mutation that left a constant unused was rejected by the lint, so the accounting cross-check had not yet been shown to
  fail; a mutation that keeps every constant in use did it.
- The operand re-capture in a frozen ID/EX is unreachable with equal instruction and data latency (its mutation passed 20
  fuzz programs there); it needs a fast instruction fetch with a slow data access, which is also the situation caches
  create.
- The Makefile rewrite stopped creating `build/mem/`, which the memory testbench writes into; `make test` after
  `make clean` caught it.

- My prediction for straight-line code under the cache was too optimistic: about a quarter more waiting, against 61% to
  75% more cycles measured, because lines are used only partly.
- My cycle prediction for `bench_sort` under the cache (31,680, measured 31,662) was right for the wrong reasons: 17
  predicted misses at 16 cycles, against 23 measured at 11 cycles each.

- I expected the whole-line fill to cost one cycle per instruction on code that runs once; the sweep shows the larger part
  is fetching words that taken branches skip: the fill cost follows the code span, not the executed words.

- My first prediction for the word fill (20,116 above the knee) gave each cold word the whole-line cost of L + 1 = 4 cycles;
  in the word fill the arrival cycle is also the accept cycle, so a miss costs L = 3 (19,159, measured 19,096). I caught
  the error before running the sweep.
- The miss counter of the word fill counts word requests, including wrong-path ones that a redirect abandons, so it
  reached 127% of the accepted fetches on `test_alu`.

- I expected the line-size sweep to show an optimum; up to 8 words it does not: with a burst latency of 0 a wasted word costs
  one cycle, so longer lines always won.
- I predicted that a forgotten burst latency would pass the directed part of the first configuration; the directed pause
  test caught it there.
- My rough prediction for `test_alu` with 2-word lines (830 cycles) was 14% too high (713): I had assumed the fill cost
  ratio of the earlier study.

- I predicted that fully used lines would never show an optimum; at B = 2 the 1 KiB loop turns up at 32 words, because the
  unexplained error term (+1.65%) outweighs the 500 cycles the model expects to be saved.
- I expected a line-size optimum to need a burst latency of at least 1; `test_branch` already has one at B = 0 (16 words).

- The first data cache updated a cached word on every store hit, which is coherent only where the memory accepts stores. An
  address outside the memory (a model of an unmapped address) in the unit test's random pool exposed it (234 failures: the
  cache disagreed with the memory); no program was affected, since only the exit store is unmapped. Only addresses inside
  the memory are cached now.
- My fix failed the lint (unused bits of a signal), the third time a lint caught my own change; and mutations with `!` inside
  double quotes did not run in an interactive shell (history expansion), which voided two of six mutation results. The mutation
  helper now disables history expansion and reports `MUTATION NOT APPLIED`.
- The cache-on SoC results were first obtained on the unfixed cache; they were re-run after the fix and were identical.

- The first failing check of the write-back mutation "a takeover keeps the old valid bits" was `mem_req` and `miss_start`, not
  `ready` or `rdata` as I predicted: the stale word hits and skips the memory read, which the per-cycle request checks see
  first.
- The independent properties of the write-back test (the last value stored, coherence) caught a write-back to the wrong address
  directly (`rdata is the last value stored`); a model compared only cycle by cycle would see it only through `mem_addr`.

- I guessed that `bench_mix_m` would keep a small conflict at 2 KiB (about 126,700); it has none (126,394).
- I had not predicted that write-back with write-allocate loses to no cache when the working set exceeds the cache
  (`bench_sieve`, 512 B).

- The random test of the associative cache did not scale with the ways: with four ways and four sets the stimulus never
  exceeded the capacity, and only the coverage checks failed (all 4,975,004 real checks passed). The pool of conflicting lines now
  grows with the ways; the direct-mapped counts are unchanged.
- Two of the first thirteen associative mutations were rejected by the lint (`sel_tag` and `hit_way` left unused), the third time
  a mutation design failed that way; variants that keep the signal in use were caught.
- I counted 61 planted faults before checking: 53 are distinct (the eight write-back faults were re-run on the rewritten module).

- The README and the summary called the two `bench_conflict` arrays "512 B arrays"; each is 256 B (512 B together). Found in a
  last read-through of the summary against the recorded runs, and corrected in v1.0.1 (the published v1.0 tag is not moved).
- The first `make regress` failed because of my script, not the design: it parsed the last line of a sub-make's output, which
  is not the FUZZ line (most likely make's directory message). The scripts now select the FUZZ line and the Makefile turns
  the directory messages off. I merged to `main` before that run passed; v1.0 was tagged only after the quick regression, the
  full regression and a fresh-clone regression all passed.

- The v1.0.1 correction of the `bench_conflict` array size introduced a new imprecision in the README (it applied "nearly none
  lost at 2 KiB" to write-through, which still loses 771 cycles there). A second read-through of the three documents against
  the recorded runs (v1.0.2) also found: a stale "the data cache is next" in the notes' introduction, `dcachecheck` described
  with ten configurations instead of fourteen, a loop range of "0.2% to 1%" that is really 0.4% to 1.3%, "tiny to 4 KiB" for a
  largest cache of 2 KiB, a layout list without the cache modules, and a cleanup item that was already done. The numbers in the
  tables were right; the sentences around them were not. Reading prose against the data is a check of its own, so I recomputed
  every percentage I could.

## 6. Open items
- Data cache: a whole-line fill with a burst-capable data port (both data caches fetch one word at a time); associativity for
  the write-through cache and the instruction cache; replacement policies other than LRU (LRU is the worst case for a loop a
  little larger than the cache, `bench_sieve` at 512 B).
- Caches: the unexplained parts of 4.10 (the model error that grows with line size, the `test_branch` zigzag at B = 1); a
  larger workload (CoreMark).
- riscv-tests and CoreMark/Dhrystone; a larger workload for predictor and cache capacity questions.
- CSRs and real exceptions (misaligned accesses and ecall/ebreak currently stop the core); fence is a no-op.
- Unconfirmed explanations above (gshare vs model, return-stack depth, the 109 unattributed redirects, the gshare
  history length) and a `make perfcheck` that fails when a redirect count changes.
- Area and clock estimates (FPGA synthesis) to complete the multiplier/divider and predictor trade-offs.
