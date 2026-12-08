#include <cstdint>
#include <cstdio>
#include <random>
#include "Vmem.h"
#include "verilated.h"

#ifndef LATENCY
#define LATENCY 3
#endif
#ifndef IBURST
#define IBURST LATENCY
#endif

static const int      L      = LATENCY;
static const int      B      = IBURST;
static const uint32_t BASE_W = 0x80000000u >> 2;     // word address of the first word of memory
static const uint32_t WORDS  = 16384;                // must match the module default

static Vmem* dut;
static int errors = 0, checks = 0;

static void expect(const char* what, uint32_t got, uint32_t want) {
  checks++;
  if (got != want) {
    errors++;
    if (errors <= 20) printf("FAIL [L=%d B=%d] %s: got=%u expected=%u\n", L, B, what, got, want);
  }
}

static uint32_t W(uint32_t i) { return BASE_W + i; }
static void edge() { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }

static void reset() {
  dut->dreq = 0; dut->dbe = 0; dut->dwdata = 0; dut->daddr = W(0);
  dut->iaddr = W(0); dut->iseq = 0;
  dut->rst = 1; edge(); edge(); dut->rst = 0;
  dut->eval();
}

// One instruction-port cycle: present the address, report iready, then clock
static bool icycle(uint32_t addr, bool seq) {
  dut->iaddr = addr; dut->iseq = seq; dut->eval();
  const bool ready = dut->iready;
  edge();
  return ready;
}

// Present addr until it is ready (iseq in every cycle, or in the first only); returns the cycles in which it was not ready
static int wait_for(uint32_t addr, bool seq, bool seq_every_cycle = true) {
  for (int n = 0; n < 4 * (L + 2); n++)
    if (icycle(addr, seq && (seq_every_cycle || n == 0))) return n;
  expect("never became ready", 0, 1);
  return -1;
}

// ---- Directed tests: the timing is worked out by hand from the protocol ----
static void directed() {
  reset();
  expect("a cold word waits L cycles", wait_for(W(10), false), L);
  expect("the next word, asked for as a burst, waits B cycles", wait_for(W(11), true), B);
  expect("and the one after", wait_for(W(12), true), B);
  expect("and the one after that", wait_for(W(13), true), B);
  icycle(W(13), false); icycle(W(13), false);                      // the word stays ready while the pipeline is stopped
  expect("a burst continues after a pause on a ready word", wait_for(W(14), true), B);
  expect("sequential but not asked for: the full latency", wait_for(W(15), false), L);
  expect("asked for but not sequential: the full latency", wait_for(W(40), true), L);
  expect("and a burst can start again", wait_for(W(41), true), B);
  expect("the same word again is ready at once", wait_for(W(41), false), 0);

  if (L >= 1) {                                                    // the previous word was not delivered yet
    icycle(W(60), false);
    expect("after a word that was not ready: the full latency", wait_for(W(61), true), L);
  }
  if (B >= 1) {                                                    // the latency of a word is fixed when it starts
    wait_for(W(70), false);
    expect("the burst latency holds when iseq is dropped", wait_for(W(71), true, false), B);
  }
  wait_for(W(80), false);                                          // reset forgets the previous word
  reset();
  expect("the first word after a reset is not a burst", wait_for(W(81), true), L);
}

// ---- Random test: a requester that mostly waits for its word and then asks for the next one ----
static void test_random(std::mt19937& rng) {
  reset();
  bool valid = false, rdy = false;
  uint32_t last = W(0), addr = W(0);
  int cnt = 0, lat = 0;
  long bursts = 0;
  for (int n = 0; n < 200000; n++) {
    bool seq = rng() & 1;
    const unsigned r = rng() % 100;
    if (rdy) {
      if (r < 55)      { addr = last + 1; seq = (rng() % 4 != 0); }   // the next word, mostly asked for as a burst
      else if (r < 75) { }                                            // the same word again
      else if (r < 90) addr = W(rng() % 24);                          // somewhere nearby
      else             addr = W(WORDS + rng() % 4);                   // outside the memory
    } else if (r >= 85) {
      addr = (rng() & 1) ? last + 1 : W(rng() % 24);                  // give up waiting
    }
    const bool same = valid && addr == last;
    const bool sq   = seq && rdy && addr == last + 1;
    const int  l    = same ? lat : (sq ? B : L);
    const int  eff  = same ? cnt : 0;
    const bool ready = (eff == l);
    bursts += (!same && sq);

    dut->iaddr = addr; dut->iseq = seq; dut->eval();
    expect("random: iready", dut->iready, ready);
    expect("random: irdata", dut->irdata, 0);                          // the memory holds zeros here
    edge();
    valid = true; last = addr; lat = l; rdy = ready; cnt = ready ? eff : eff + 1;
  }
  expect("coverage: continued words", bursts >= 2000, 1);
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
