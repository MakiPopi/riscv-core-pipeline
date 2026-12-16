# riscv-core-pipeline: unit tests, programs, Spike co-simulation, fuzzing and performance runs.
# `make help` lists the targets. The configuration variables can be overridden on the command line, for example:
#   make perf PRED=bimodal MEM_LATENCY=3
.RECIPEPREFIX := >
.DEFAULT_GOAL := test
MAKEFLAGS += --no-print-directory

BUILD     := build
VERILATOR := verilator
VFLAGS    := --cc --exe --build -Wall
UNIT      := scripts/unit.sh

# ------------------------------------------------------------------ configuration
# pipe | single: the core the SoC simulation uses
CORE ?= pipe
# gshare (1024 counters, 10 history bits) | bimodal (256 counters) | none (predict not taken, no BTB)
PRED ?= gshare
# return-address stack (1 = on), log2 of its entries, log2 of the BTB entries
RAS       ?= 1
RAS_DEPTH ?= 3
BTB_BITS  ?= 6
# multiply/divide unit: result bits per cycle (each must divide 32)
MUL_BITS ?= 4
DIV_BITS ?= 2
# extra cycles per memory access; instruction fetch and data access can also be set separately
# (the single-cycle core always runs with 0)
MEM_LATENCY  ?= 0
IMEM_LATENCY ?= $(MEM_LATENCY)
DMEM_LATENCY ?= $(MEM_LATENCY)
# extra cycles of an instruction fetch that continues a burst (only the whole-line cache asks for bursts; at most
# IMEM_LATENCY; the default, the same as the latency, means no burst advantage)
IMEM_BURST ?= $(IMEM_LATENCY)
# instruction cache (pipeline only, direct-mapped): 1 = on, log2 of the sets, log2 of the words per line
ICACHE      ?= 0
ICACHE_SETS ?= 6
ICACHE_LINE ?= 2
# fill policy: 0 = a miss fills the whole line, 1 = a miss fetches only the word that was asked for
ICACHE_FILL ?= 0
# data cache (pipeline only, direct-mapped, write-through, no write-allocate): 1 = on, log2 of the sets, log2 of the words per line
DCACHE      ?= 0
DCACHE_SETS ?= 6
DCACHE_LINE ?= 2
# data cache write policy: 0 = write-through, no write-allocate; 1 = write-back, write-allocate
DCACHE_WB   ?= 0
# associativity of the write-back data cache (1, 2 or 4; DCACHE_SETS is then the log2 of the sets per way)
DCACHE_WAYS ?= 1

PIPELINED := $(if $(filter pipe,$(CORE)),1,0)
BP_ENABLE := $(if $(filter none,$(PRED)),0,1)
BP_INDEX  := $(if $(filter bimodal,$(PRED)),8,10)
BP_HIST   := $(if $(filter bimodal,$(PRED)),0,10)

SOC_PARAMS := -GPIPELINED=$(PIPELINED) -GBP_ENABLE=$(BP_ENABLE) -GBP_INDEX_BITS=$(BP_INDEX) \
              -GBP_HIST_BITS=$(BP_HIST) -GBTB_INDEX_BITS=$(BTB_BITS) -GRAS_ENABLE=$(RAS) \
              -GRAS_DEPTH_LOG2=$(RAS_DEPTH) -GMUL_BITS=$(MUL_BITS) -GDIV_BITS=$(DIV_BITS) \
              -GIMEM_LATENCY=$(IMEM_LATENCY) -GDMEM_LATENCY=$(DMEM_LATENCY) \
              -GICACHE_ENABLE=$(ICACHE) -GICACHE_SETS_LOG2=$(ICACHE_SETS) -GICACHE_LINE_LOG2=$(ICACHE_LINE) -GICACHE_WORD_FILL=$(ICACHE_FILL) \
              -GIMEM_BURST=$(IMEM_BURST) \
              -GDCACHE_ENABLE=$(DCACHE) -GDCACHE_SETS_LOG2=$(DCACHE_SETS) -GDCACHE_LINE_LOG2=$(DCACHE_LINE) \
              -GDCACHE_WRITE_BACK=$(DCACHE_WB) -GDCACHE_WAYS=$(DCACHE_WAYS)

# ------------------------------------------------------------------ RTL file lists (packages first)
PKGS     := rtl/alu_pkg.sv rtl/decode_pkg.sv rtl/pipe_pkg.sv
DATAPATH := rtl/alu.sv rtl/decoder.sv rtl/regfile.sv rtl/branch_cmp.sv rtl/lsu.sv
PREDICT  := rtl/bpred.sv rtl/btb.sv rtl/ras.sv
CORE_RTL := rtl/alu_pkg.sv rtl/decode_pkg.sv $(DATAPATH) rtl/core.sv
PIPE_RTL := $(PKGS) $(DATAPATH) $(PREDICT) rtl/muldiv.sv rtl/core_pipe.sv
SOC_RTL  := $(PKGS) $(DATAPATH) $(PREDICT) rtl/muldiv.sv rtl/core.sv rtl/core_pipe.sv rtl/icache.sv rtl/dcache.sv rtl/dcache_wb.sv rtl/mem.sv rtl/soc_top.sv

# ------------------------------------------------------------------ unit tests (scripts/unit.sh)
UNIT_TESTS := alu regfile decoder branch_cmp lsu mem bpred btb ras muldiv memlat icache membrst dcache dcache_wb dcache_ways

test: $(UNIT_TESTS)

alu:
> @$(UNIT) alu alu tb/alu_tb.cpp "rtl/alu_pkg.sv rtl/alu.sv"
regfile:
> @$(UNIT) regfile regfile tb/regfile_tb.cpp rtl/regfile.sv
decoder:
> @$(UNIT) decoder decoder tb/decoder_tb.cpp "rtl/alu_pkg.sv rtl/decode_pkg.sv rtl/decoder.sv"
branch_cmp:
> @$(UNIT) branch_cmp branch_cmp tb/branch_cmp_tb.cpp rtl/branch_cmp.sv
lsu:
> @$(UNIT) lsu lsu tb/lsu_tb.cpp rtl/lsu.sv
mem:
> @$(UNIT) mem mem tb/mem_tb.cpp rtl/mem.sv
bpred:
> @for c in "INDEX_BITS=4 HIST_BITS=0" "INDEX_BITS=6 HIST_BITS=3" "INDEX_BITS=10 HIST_BITS=10"; do \
>   $(UNIT) bpred bpred tb/bpred_tb.cpp rtl/bpred.sv $$c || exit 1; done
btb:
> @for c in "INDEX_BITS=2" "INDEX_BITS=6"; do \
>   $(UNIT) btb btb tb/btb_tb.cpp rtl/btb.sv $$c || exit 1; done
ras:
> @for c in "DEPTH_LOG2=1" "DEPTH_LOG2=3"; do \
>   $(UNIT) ras ras tb/ras_tb.cpp rtl/ras.sv $$c || exit 1; done
muldiv:
> @for c in "MUL_BITS=1 DIV_BITS=1" "MUL_BITS=4 DIV_BITS=2" "MUL_BITS=32 DIV_BITS=8"; do \
>   $(UNIT) muldiv muldiv tb/muldiv_tb.cpp rtl/muldiv.sv $$c || exit 1; done
memlat:
> @for c in "LATENCY=1" "LATENCY=3" "LATENCY=5"; do \
>   $(UNIT) memlat mem tb/memlat_tb.cpp rtl/mem.sv $$c || exit 1; done

lint:
> $(VERILATOR) --lint-only -Wall --top-module core $(CORE_RTL)
lint-pipe:
> $(VERILATOR) --lint-only -Wall --top-module core_pipe $(PIPE_RTL)

# ------------------------------------------------------------------ the SoC simulation
SOC_BIN := $(BUILD)/soc_top/soc_top_tb

# Always rebuilt: the configuration may have changed since the last run
soc:
> @mkdir -p $(BUILD)/soc_top
> @$(VERILATOR) $(VFLAGS) --top-module soc_top $(SOC_PARAMS) --Mdir $(BUILD)/soc_top -o soc_top_tb \
>     $(SOC_RTL) tb/soc_top_tb.cpp > $(BUILD)/soc_top/build.log 2>&1 \
>     || (cat $(BUILD)/soc_top/build.log; exit 1)
> @grep '%Warning' $(BUILD)/soc_top/build.log || true

# ------------------------------------------------------------------ building programs
RVAS := riscv64-unknown-elf-as
RVLD := riscv64-unknown-elf-ld
RVOC := riscv64-unknown-elf-objcopy
RVCC := riscv64-unknown-elf-gcc
RV_ASFLAGS := -march=rv32im -mabi=ilp32
RV_LDFLAGS := --no-warn-rwx-segments -m elf32lriscv -T sw/link.ld
# C programs are built for rv32i; those whose name ends in _m for rv32im (the compiler then emits mul/div/rem
# instead of library calls, which are not linked)
ARCH ?= rv32i
RV_CFLAGS = -O2 -Wall -Wextra -march=$(ARCH) -mabi=ilp32 -ffreestanding -fno-builtin \
            -fno-tree-loop-distribute-patterns -mno-relax -msmall-data-limit=0
$(BUILD)/prog/%_m.elf: ARCH := rv32im

# assembly programs: sw/<name>.S
$(BUILD)/prog/%.elf: sw/%.S sw/link.ld sw/test_macros.inc
> @mkdir -p $(BUILD)/prog
> $(RVAS) $(RV_ASFLAGS) $< -o $(BUILD)/prog/$*.o
> $(RVLD) $(RV_LDFLAGS) -o $@ $(BUILD)/prog/$*.o

# C programs: sw/<name>.c, linked with the startup code
$(BUILD)/prog/%.elf: sw/%.c sw/crt0.S sw/link.ld
> @mkdir -p $(BUILD)/prog
> $(RVCC) $(RV_CFLAGS) -nostdlib -static -T sw/link.ld -Wl,--no-warn-rwx-segments -o $@ sw/crt0.S $<

# random programs written by scripts/fuzz.py
$(BUILD)/prog/fuzz_%.elf: $(BUILD)/fuzz/fuzz_%.S sw/link.ld
> @mkdir -p $(BUILD)/prog
> $(RVAS) $(RV_ASFLAGS) $< -o $(BUILD)/prog/fuzz_$*.o
> $(RVLD) $(RV_LDFLAGS) -o $@ $(BUILD)/prog/fuzz_$*.o

$(BUILD)/prog/%.mem: $(BUILD)/prog/%.elf scripts/bin2mem.py
> $(RVOC) -O binary $< $(BUILD)/prog/$*.bin
> python3 scripts/bin2mem.py $(BUILD)/prog/$*.bin $@

# Keep intermediate files (.elf, .o, .bin) so they can be disassembled
.SECONDARY:

# ------------------------------------------------------------------ running programs
PROGRAMS := first_loop test_alu test_branch test_jump test_mem bench_sort bench_sieve bench_calls bench_collatz \
            bench_ras_stress test_muldiv bench_mix_m
# programs whose exit code is not 0 when they pass
EXPECT_first_loop := 15
# the benchmark kernels (the offline predictor study)
BENCHES := bench_sort bench_sieve bench_calls bench_collatz

# make run PROG=test_alu [ARGS=+expect=0]: one program with a full trace
run: soc $(BUILD)/prog/$(PROG).mem
> ./$(SOC_BIN) +hex=$(BUILD)/prog/$(PROG).mem $(ARGS)

# every program must exit with its expected code
programs: $(PROGRAMS:%=prog-%)
prog-%: soc $(BUILD)/prog/%.mem
> @if out=$$(./$(SOC_BIN) +hex=$(BUILD)/prog/$*.mem +notrace +expect=$(or $(EXPECT_$*),0)); then \
>     echo "PASS  $*"; \
>   else \
>     echo "FAIL  $*"; echo "$$out"; exit 1; \
>   fi

# every retired instruction compared with Spike
cosim: $(PROGRAMS:%=cosim-%)
cosim-%: soc $(BUILD)/prog/%.mem
> @python3 scripts/cosim.py $*

# random programs compared with Spike; FUZZ_M=m adds M-extension instructions
FUZZ_FIRST ?= 1
FUZZ_COUNT ?= 200
FUZZ_ITEMS ?= 300
FUZZ_M     ?=
fuzz:
> python3 scripts/fuzz.py $(FUZZ_FIRST) $(FUZZ_COUNT) $(FUZZ_ITEMS) $(FUZZ_M)

# ------------------------------------------------------------------ measurements
# cycles, IPC and where the lost cycles went
perf: $(PROGRAMS:%=perf-%)
perf-%: soc $(BUILD)/prog/%.mem
> @printf '%-18s' $*; ./$(SOC_BIN) +hex=$(BUILD)/prog/$*.mem +notrace | sed -n 's/^PERF: //p'

# markdown tables for all branch-handling configurations (slow: rebuilds the simulation five times)
perf-table:
> python3 scripts/perf_table.py

# offline branch predictor study on the benchmark kernels
bp: soc $(BENCHES:%=$(BUILD)/prog/%.mem)
> python3 scripts/bp_sim.py $(BENCHES)

# every program at several memory latencies: results, and data-wait = latency x memory accesses exactly
waitcheck:
> @for c in "1 1" "3 3" "5 5" "0 3" "3 0" "2 5"; do set -- $$c; \
>   echo "== IMEM_LATENCY=$$1 DMEM_LATENCY=$$2 =="; \
>   $(MAKE) -s programs IMEM_LATENCY=$$1 DMEM_LATENCY=$$2 > /dev/null 2>&1 || { echo "programs failed"; exit 1; }; \
>   python3 scripts/check_wait.py $$2 $(if $(filter 1,$(DCACHE)),$(if $(filter 1,$(DCACHE_WB)),--wb,--dcache)) $(PROGRAMS) || exit 1; done

# with instruction fetch at 0, data latency L adds exactly L cycles per memory access (slow)
additive:
> python3 scripts/check_additive.py 1 3 5

# ------------------------------------------------------------------ housekeeping
clean:
> rm -rf $(BUILD)

help:
> @echo "targets: test lint lint-pipe programs cosim fuzz perf perf-table bp waitcheck additive cachecheck icache-report regress regress-full clean"
> @echo "         run PROG=<name>, and the unit tests: $(UNIT_TESTS)"
> @echo "variables (see the top of the Makefile): CORE PRED RAS RAS_DEPTH BTB_BITS MUL_BITS DIV_BITS"
> @echo "         MEM_LATENCY IMEM_LATENCY DMEM_LATENCY ICACHE ICACHE_SETS ICACHE_LINE ICACHE_FILL DCACHE DCACHE_SETS DCACHE_LINE DCACHE_WB DCACHE_WAYS FUZZ_FIRST FUZZ_COUNT FUZZ_ITEMS FUZZ_M"

.PHONY: test $(UNIT_TESTS) lint lint-pipe soc run programs cosim fuzz perf perf-table bp waitcheck additive cachecheck icache-report clean help

icache:
> @for c in "SETS_LOG2=1 LINE_LOG2=1 WORD_FILL=0" "SETS_LOG2=2 LINE_LOG2=2 WORD_FILL=0" \
>   "SETS_LOG2=4 LINE_LOG2=2 WORD_FILL=0" "SETS_LOG2=3 LINE_LOG2=3 WORD_FILL=0" \
>   "SETS_LOG2=1 LINE_LOG2=1 WORD_FILL=1" "SETS_LOG2=2 LINE_LOG2=2 WORD_FILL=1" \
>   "SETS_LOG2=4 LINE_LOG2=2 WORD_FILL=1" "SETS_LOG2=3 LINE_LOG2=3 WORD_FILL=1"; do \
>   $(UNIT) icache icache tb/icache_tb.cpp rtl/icache.sv $$c || exit 1; done

# the instruction cache changes timing, never results: programs, Spike and the fuzzers in several configurations
cachecheck:
> scripts/cachecheck.sh

# what the cache saves, against the miss counts (instruction latency REPORT_LATENCY)
REPORT_LATENCY ?= 3
icache-report:
> python3 scripts/icache_report.py $(REPORT_LATENCY) $(ICACHE_SETS) $(ICACHE_LINE)

membrst:
> @for c in "LATENCY=3 IBURST=0" "LATENCY=3 IBURST=1" "LATENCY=4 IBURST=2" "LATENCY=2 IBURST=2" "LATENCY=1 IBURST=0"; do \
>   $(UNIT) membrst mem tb/membrst_tb.cpp rtl/mem.sv $$c || exit 1; done

dcache:
> @for c in "SETS_LOG2=1 LINE_LOG2=1" "SETS_LOG2=2 LINE_LOG2=2" "SETS_LOG2=4 LINE_LOG2=2" "SETS_LOG2=3 LINE_LOG2=3"; do \
>   $(UNIT) dcache dcache tb/dcache_tb.cpp rtl/dcache.sv $$c || exit 1; done

# the data cache changes timing, never results: programs, Spike, fuzzers and the wait identity in several configurations
.PHONY: dcachecheck
dcachecheck:
> scripts/dcachecheck.sh

dcache_wb:
> @for c in "SETS_LOG2=1 LINE_LOG2=1" "SETS_LOG2=2 LINE_LOG2=2" "SETS_LOG2=4 LINE_LOG2=2" "SETS_LOG2=3 LINE_LOG2=3"; do \
>   $(UNIT) dcache_wb dcache_wb tb/dcache_wb_tb.cpp rtl/dcache_wb.sv $$c || exit 1; done

dcache_ways:
> @for c in "SETS_LOG2=1 LINE_LOG2=1 WAYS=2" "SETS_LOG2=2 LINE_LOG2=2 WAYS=2" "SETS_LOG2=1 LINE_LOG2=2 WAYS=4" "SETS_LOG2=2 LINE_LOG2=1 WAYS=4"; do \
>   $(UNIT) dcache_ways dcache_wb tb/dcache_wb_tb.cpp rtl/dcache_wb.sv $$c || exit 1; done

# the whole regression with the expected numbers of the release: quick, or full (also the cache sweeps; slow)
.PHONY: regress regress-full
regress:
> scripts/regress.sh quick
regress-full:
> scripts/regress.sh full
