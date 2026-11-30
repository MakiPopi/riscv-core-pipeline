#include <cstdint>
#include <cstdio>
#include <random>
#include "Vmem.h"
#include "verilated.h"

#ifndef LATENCY
#define LATENCY 3
#endif

static const int      L      = LATENCY;
static const uint32_t WORDS  = 16384;               // must match the module default
static const uint32_t BASE_W = 0x80000000u >> 2;    // word address of the first word

static Vmem* dut;
static int errors = 0, checks = 0;

static void expect(const char* what, uint32_t got, uint32_t want) {
  checks++;
  if (got != want) {
    errors++;
    if (errors <= 20) printf("FAIL %s: got=0x%x expected=0x%x\n", what, got, want);
  }
}

static uint32_t wa(uint32_t idx) { return BASE_W + idx; }

static void edge() { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }

static void reset() {
  dut->dreq = 0; dut->dbe = 0; dut->dwdata = 0; dut->daddr = wa(0); dut->iaddr = wa(0);
  dut->rst = 1; edge(); edge(); dut->rst = 0;
  dut->eval();
}

// The word at addr, as the instruction port shows it (the data is combinational, whatever iready says)
static uint32_t peek(uint32_t addr) { dut->iaddr = addr; dut->eval(); return dut->irdata; }

// One instruction-port cycle: present the address, check iready, then clock
static void icycle(const char* what, uint32_t addr, bool want_ready) {
  dut->iaddr = addr; dut->eval();
  expect(what, dut->iready, want_ready);
  edge();
}

// One data access, held the way the core holds it until dready. Checks that it takes L+1 cycles and that memory
// is unchanged until the end of the ready cycle. Returns the read data seen in the ready cycle.
static uint32_t daccess(const char* what, uint32_t addr, uint32_t be, uint32_t data, uint32_t old) {
  uint32_t seen = 0;
  for (int k = 0; k <= L; k++) {
    dut->dreq = 1; dut->daddr = addr; dut->dbe = be; dut->dwdata = data;
    dut->eval();
    expect(what, dut->dready, k == L);
    expect("memory unchanged before the end of the ready cycle", dut->drdata, old);
    seen = dut->drdata;
    edge();
  }
  return seen;   // dreq is still high: the caller decides what comes next
}

// ---- Directed tests: the timing is worked out by hand from the protocol ----
static void directed() {
  reset();

  // Instruction port: a fresh address is ready after L cycles and then stays ready while the address stays
  for (int k = 0; k < L + 4; k++) icycle("fresh address", wa(5), k >= L);
  for (int k = 0; k < L + 3; k++) icycle("another address starts a new access", wa(6), k >= L);
  if (L >= 2) {
    for (int k = 0; k < L - 1; k++) icycle("waiting for the first address", wa(7), false);
    for (int k = 0; k < L + 2; k++) icycle("a change of address restarts the wait", wa(8), k >= L);
  }
  for (int k = 0; k < L + 3; k++) icycle("returning to an earlier address pays again (no cache)", wa(5), k >= L);

  // Data port
  const uint32_t D = wa(100), E = wa(101);
  daccess("write", D, 0xF, 0xA1B2C3D4, 0);
  expect("stored at the end of the ready cycle", peek(D), 0xA1B2C3D4);
  daccess("back-to-back write to the same address is a new access", D, 0xF, 0x11223344, 0xA1B2C3D4);
  expect("second write", peek(D), 0x11223344);
  expect("read data valid in the ready cycle", daccess("read", D, 0x0, 0, 0x11223344), 0x11223344);
  daccess("write one byte lane", D, 0x2, 0x0000EE00, 0x11223344);
  expect("lane 1 written, the others unchanged", peek(D), 0x1122EE44);
  daccess("byte enable 0", D, 0x0, 0xFFFFFFFF, 0x1122EE44);
  expect("nothing written with byte enable 0", peek(D), 0x1122EE44);
  dut->dreq = 0; dut->eval(); edge();                   // a cycle without a request

  if (L >= 2) {                                         // dropping the request in the middle restarts the access
    for (int k = 0; k < L - 1; k++) {
      dut->dreq = 1; dut->daddr = E; dut->dbe = 0xF; dut->dwdata = 0x55; dut->eval();
      expect("waiting", dut->dready, 0);
      edge();
    }
    dut->dreq = 0; dut->eval(); edge();
    daccess("a dropped request restarts the wait", E, 0xF, 0x55, 0);
    expect("written once, at the end", peek(E), 0x55);
  }
}

// ---- Random test: stimulus like the core's, compared with a model of the protocol every cycle ----
struct Model {
  bool ivalid = false; uint32_t ilast = 0; int icnt = 0;
  bool dbusy = false;  int dcnt = 0;
  uint32_t mem[WORDS];
};
static Model M;

static uint32_t mread(uint32_t a) { uint32_t off = a - BASE_W; return off < WORDS ? M.mem[off] : 0; }
static void mwrite(uint32_t a, uint32_t be, uint32_t data) {
  uint32_t off = a - BASE_W;
  if (off >= WORDS) return;                              // outside memory: ignored
  for (int i = 0; i < 4; i++)
    if ((be >> i) & 1) {
      uint32_t mask = 0xFFu << (8 * i);
      M.mem[off] = (M.mem[off] & ~mask) | (data & mask);
    }
}

static void test_random(std::mt19937& rng) {
  reset();
  M.ivalid = false; M.dbusy = false; M.icnt = M.dcnt = 0;
  for (uint32_t i = 0; i < WORDS; i++) M.mem[i] = 0;

  uint32_t pool[8];
  for (int i = 0; i < 7; i++) pool[i] = wa(rng() % 24);   // few addresses: repeats and collisions are common
  pool[7] = wa(WORDS + 5);                                // outside the memory
  uint32_t iaddr = pool[0];
  bool dactive = false;
  uint32_t daddr = pool[0], dbe = 0, dwdata = 0;

  for (int n = 0; n < 200000; n++) {
    if (rng() % 4 == 0) iaddr = pool[rng() % 8];
    if (!dactive && rng() % 3 == 0) {                    // a new access; it is held until it completes
      dactive = true; daddr = pool[rng() % 8];
      dbe = (rng() % 4 == 0) ? 0 : (rng() & 0xF);
      dwdata = rng();
    }
    dut->iaddr = iaddr;
    dut->dreq = dactive; dut->daddr = daddr;
    dut->dbe = dactive ? dbe : 0; dut->dwdata = dactive ? dwdata : 0;
    dut->eval();

    int i_eff = (M.ivalid && iaddr == M.ilast) ? M.icnt : 0;
    bool iready = (i_eff == L);
    int d_eff = (dactive && M.dbusy) ? M.dcnt : 0;
    bool dready = dactive && (d_eff == L);
    expect("random: iready", dut->iready, iready);
    expect("random: irdata", dut->irdata, mread(iaddr));
    expect("random: dready", dut->dready, dready);
    expect("random: drdata", dut->drdata, mread(daddr));

    edge();
    M.ivalid = true; M.ilast = iaddr; M.icnt = iready ? i_eff : i_eff + 1;
    M.dbusy = dactive && !dready; M.dcnt = d_eff + 1;
    if (dready) { mwrite(daddr, dbe, dwdata); dactive = false; }
  }
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  dut = new Vmem;
  dut->clk = 0;
  std::mt19937 rng(1);   // fixed seed, so failures are reproducible

  directed();
  test_random(rng);

  dut->final();
  delete dut;

  if (errors) {
    printf("FAILED: %d of %d checks\n", errors, checks);
    return 1;
  }
  printf("PASSED: %d checks\n", checks);
  return 0;
}
