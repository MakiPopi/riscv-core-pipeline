#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "Vsoc_top.h"
#include "verilated.h"

// A store to this address ends the simulation. The stored value is the exit code.
static const uint32_t EXIT_ADDR = 0x20000000u;

static Vsoc_top* dut;

// One full clock pulse. The core's state (PC, registers, memory) updates on the rising edge.
static void tick() {
  dut->clk = 1; dut->eval();
  dut->clk = 0; dut->eval();
}

// Look for "+name=value" on the command line. Returns true and sets 'out' if found.
static bool plusarg(int argc, char** argv, const char* prefix, long& out) {
  size_t n = strlen(prefix);
  for (int i = 1; i < argc; i++)
    if (strncmp(argv[i], prefix, n) == 0) {
      out = strtol(argv[i] + n, nullptr, 0);   // base 0: accepts decimal or 0x...
      return true;
    }
  return false;
}

static int finish(int status) {
  dut->final();
  delete dut;
  return status;
}

// Cycle accounting: every cycle either retires an instruction or leaves a bubble in write-back, and every bubble
// carries the reason it was created (0 fill, 1 load-use, 2 flush, 3 mul/div, 4 ifetch wait, 5 data wait).
static void print_perf(long cycles, long retired, long stalls, long flushes, long mdstalls, const long* bub,
                       long ifetches, long imisses, long dmisses, long dwbacks) {
  long accounted = 0;
  for (int i = 0; i < 8; i++) accounted += bub[i];
  long unaccounted = cycles - retired - accounted;
  // Independent check: the bubble tags must agree with the event counters, as long as nothing waits for memory
  // (a flush that finds an empty slot does not lose an extra cycle, so with waits the two may differ)
  const char* cross = (bub[4] || bub[5]) ? "n/a"
                    : (bub[1] == stalls && bub[2] == 2 * flushes && bub[3] == mdstalls) ? "OK" : "MISMATCH";
  printf("PERF: cycles=%ld instructions=%ld IPC=%.3f | lost cycles: load-use=%ld, flush=%ld (redirects=%ld), "
         "mul/div=%ld, ifetch-wait=%ld, data-wait=%ld, fill=%ld, unaccounted=%ld, crosscheck=%s | icache: fetches=%ld misses=%ld | dcache: misses=%ld writebacks=%ld\n",
         cycles, retired, (double)retired / cycles, bub[1], bub[2], flushes, bub[3], bub[4], bub[5], bub[0],
         unaccounted, cross, ifetches, imisses, dmisses, dwbacks);
}

// One trace line per retired instruction:
//   pc (inst) [x<rd> value] [mem addr [store data]]
static void print_trace() {
  printf("0x%08x (0x%08x)", dut->ret_pc, dut->ret_inst);
  if (dut->ret_rd) printf(" x%-2d 0x%08x", dut->ret_rd, dut->ret_rd_data);
  if (dut->ret_mem_we) {
    int size = (dut->ret_inst >> 12) & 3;   // 0 = byte, 1 = half, 2 = word
    uint32_t mask = (size == 2) ? 0xFFFFFFFFu : ((1u << (8 << size)) - 1);
    printf(" mem 0x%08x 0x%0*x", dut->ret_mem_addr, 2 << size, dut->ret_mem_data & mask);
  } else if (dut->ret_mem_re) {
    printf(" mem 0x%08x", dut->ret_mem_addr);
  }
  printf("\n");
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);   // must come before the model is created: memory reads +hex=
  dut = new Vsoc_top;

  long max_cycles = 20000000, expect = 0;
  plusarg(argc, argv, "+maxcycles=", max_cycles);
  bool has_expect = plusarg(argc, argv, "+expect=", expect);
  bool trace = true;
  for (int i = 1; i < argc; i++)
    if (strcmp(argv[i], "+notrace") == 0) trace = false;

  // Reset: hold rst high for two clock pulses, then release it.
  dut->clk = 0;
  dut->rst = 1;
  dut->eval();
  tick();
  tick();
  dut->rst = 0;
  dut->eval();

  long retired = 0, stalls = 0, flushes = 0, mdstalls = 0;
  long bub[8] = {0};     // write-back bubbles by cause
  long ifetches = 0, imisses = 0;   // instruction fetches accepted, instruction-cache line fills started
  long dmisses = 0;                 // data-cache memory reads started
  long dwbacks = 0;                 // dirty words written back by the write-back data cache
  for (long cycle = 0; cycle < max_cycles; cycle++) {
    // The outputs now describe the instruction at the current PC. Read them,
    // THEN clock, because the clock edge moves on to the next instruction.
    if (dut->trap) {
      printf("TRAP: pc=0x%08x inst=0x%08x after %ld instructions\n",
             dut->ret_pc, dut->ret_inst, retired);
      return finish(3);
    }
    if (dut->ret_valid) {
      retired++;
      if (trace) print_trace();
      if (dut->ret_mem_we && dut->ret_mem_addr == EXIT_ADDR) {
        uint32_t code = dut->ret_mem_data;
        printf("EXIT: code=%u (0x%x) after %ld instructions\n", code, code, retired);
        print_perf(cycle + 1, retired, stalls, flushes, mdstalls, bub, ifetches, imisses, dmisses, dwbacks);
        if (has_expect) {
          if ((long)code != expect) {
            printf("FAIL: expected %ld\n", expect);
            return finish(1);
          }
          printf("PASS\n");
        }
        return finish(0);
      }
    }
    if (dut->perf_stall) stalls++;
    if (dut->perf_flush) flushes++;
    if (dut->perf_mdstall) mdstalls++;
    if (dut->perf_bubble) bub[dut->perf_cause & 7]++;
    if (dut->perf_fetch) ifetches++;
    if (dut->perf_imiss) imisses++;
    if (dut->perf_dmiss) dmisses++;
    if (dut->perf_dwb) dwbacks++;
    tick();
  }

  printf("TIMEOUT after %ld cycles (%ld instructions retired)\n", max_cycles, retired);
  return finish(2);
}
