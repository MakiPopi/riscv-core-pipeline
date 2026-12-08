#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>
#include "Vicache.h"
#include "verilated.h"

#ifndef SETS_LOG2
#define SETS_LOG2 2
#endif
#ifndef LINE_LOG2
#define LINE_LOG2 2
#endif
#ifndef WORD_FILL
#define WORD_FILL 0
#endif

static const int      S    = SETS_LOG2;
static const int      W    = LINE_LOG2;
static const bool     WF   = (WORD_FILL != 0);
static const uint32_t SETS = 1u << S;
static const uint32_t NW   = 1u << W;                 // words per line

static const uint32_t BASE = 0x80000000u >> 2;        // word address of the first word of memory
static const uint32_t MEMW = 1u << 14;                // words of backing memory; zero outside

static Vicache* dut;
static int errors = 0, checks = 0;
static int L = 0;                                     // memory latency under test (extra cycles per word)
static int B = 0;                                     // latency of a word that continues a burst
static uint32_t backing[MEMW];

static uint32_t mem_read(uint32_t a) { uint32_t off = a - BASE; return off < MEMW ? backing[off] : 0; }

static void expect(const char* what, uint32_t got, uint32_t want) {
  checks++;
  if (got != want) {
    errors++;
    if (errors <= 20) printf("FAIL [L=%d] %s: got=0x%x expected=0x%x\n", L, what, got, want);
  }
}

// ---- The memory behind the cache: sticky instruction port, like rtl/mem.sv ----
struct MemPort { bool valid; uint32_t last; int cnt; int lat; bool rdy; };
static MemPort mp;

// ---- Models of the cache ----
static std::vector<uint8_t>  Mv;      // whole-line policy: the set is valid
static std::vector<uint32_t> Mt, Md;  // tags, data
static std::vector<uint32_t> Mwv;     // word policy: valid bits of the words of each set
static bool     Mfilling;             // whole-line policy: a fill is in progress
static uint32_t Mline, Midx;
static bool     Mwait;                // word policy: the previous cycle was a miss that had not completed
static uint32_t Mwaddr;
static long fills = 0, hits = 0, evictions = 0, aborts = 0;   // coverage of the random test

struct Out { bool ready; uint32_t rdata; bool miss; };

static void reset() {
  dut->addr = BASE; dut->mem_ready = 0; dut->mem_rdata = 0;
  dut->rst = 1;
  for (int i = 0; i < 2; i++) { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }
  dut->rst = 0;
  dut->eval();
  for (auto& v : Mv) v = 0;
  for (auto& v : Mwv) v = 0;
  Mfilling = false;
  Mwait = false;
  mp.valid = false; mp.cnt = 0; mp.last = 0; mp.lat = 0; mp.rdy = false;   // the real memory is reset by the same signal
}

// One clock cycle with the core asking for address a: check every output, then clock, then update the model
static Out step(uint32_t a) {
  const uint32_t off = a & (NW - 1), set = (a >> W) & (SETS - 1), tag = a >> (S + W), line = a >> W;

  dut->addr = a;
  dut->mem_ready = 0; dut->mem_rdata = 0;
  dut->eval();                                        // mem_addr does not depend on the memory's answer
  const uint32_t ma   = dut->mem_addr;
  const bool     mseq = dut->mem_seq;
  const bool     same = mp.valid && ma == mp.last;
  const bool     burst = mseq && mp.rdy && ma == mp.last + 1;   // the memory continues a burst
  const int      lat  = same ? mp.lat : (burst ? B : L);
  const int      eff  = same ? mp.cnt : 0;
  const bool     mrdy = (eff == lat);
  const uint32_t mrd  = mem_read(ma);
  dut->mem_ready = mrdy; dut->mem_rdata = mrd;
  dut->eval();

  Out o{(bool)dut->ready, dut->rdata, (bool)dut->miss_start};

  bool     hit, cont = false, exp_ready, exp_miss;
  uint32_t idx = 0, exp_ma, exp_data;
  if (!WF) {
    hit       = Mv[set] && Mt[set] == tag;
    cont      = Mfilling && Mline == line;
    idx       = cont ? Midx : 0;
    exp_ready = hit;
    exp_ma    = (line << W) | idx;
    exp_miss  = !hit && !cont;
    exp_data  = Md[(set << W) | off];
  } else {
    hit       = ((Mwv[set] >> off) & 1) && Mt[set] == tag;
    exp_ready = hit || mrdy;
    exp_ma    = a;
    exp_miss  = !hit && !(Mwait && Mwaddr == a);
    exp_data  = hit ? Md[(set << W) | off] : mrd;
  }
  expect("ready", o.ready, exp_ready);
  expect("mem_addr", ma, exp_ma);
  expect("mem_seq", mseq, !WF && cont && idx != 0);
  expect("miss_start", o.miss, exp_miss);
  if (o.ready) {
    expect("rdata matches the model", o.rdata, exp_data);
    expect("rdata matches the backing memory", o.rdata, mem_read(a));   // independent of the model
  }

  dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval();
  mp.valid = true; mp.last = ma; mp.lat = lat; mp.rdy = mrdy; mp.cnt = mrdy ? eff : eff + 1;

  if (!WF) {
    if (hit) {
      hits++;
      if (Mfilling) aborts++;
      Mfilling = false;
    } else if (mrdy) {
      if (idx == 0 && Mv[set]) evictions++;
      Md[(set << W) | idx] = mrd;
      if (idx == NW - 1) {
        Mt[set] = tag; Mv[set] = 1; Mfilling = false; fills++;
      } else {
        Mv[set] = 0; Mfilling = true; Mline = line; Midx = idx + 1;
      }
    } else {
      Mfilling = true; Mline = line; Midx = idx;
    }
  } else {
    if (Mwait && Mwaddr != a) aborts++;                // a wait was abandoned
    if (hit) hits++;
    Mwait = !hit && !mrdy; Mwaddr = a;
    if (!hit && mrdy) {
      Md[(set << W) | off] = mrd;
      if (Mt[set] == tag) {
        Mwv[set] |= 1u << off;
      } else {
        if (Mwv[set]) evictions++;
        Mwv[set] = 1u << off;
      }
      Mt[set] = tag;
      fills++;
    }
  }
  return o;
}

// Hold address a until the cache is ready; returns the number of cycles it was not ready.
static int hold(uint32_t a, int* miss_pulses = nullptr) {
  int n = 0, pulses = 0;
  for (;;) {
    Out o = step(a);
    pulses += o.miss;
    if (o.ready) break;
    n++;
    if (n > 20 * (int)NW * (L + 1) + 50) { expect("the cache never became ready", 0, 1); break; }
  }
  if (miss_pulses) *miss_pulses = pulses;
  return n;
}

// ---- Directed tests, whole-line policy: the timing is worked out by hand ----
static void directed() {
  const int fill = (L + 1) + ((int)NW - 1) * (B + 1); // the first word costs L+1 cycles, each later word of the burst B+1
  const uint32_t P = BASE;                            // line 0, set 0
  const uint32_t R = BASE + NW;                       // line 1, set 1
  const uint32_t Q = BASE + NW * SETS;                // same set as P, next tag
  int pulses = 0;

  reset();
  expect("a cold miss takes words x (L+1) cycles", hold(P, &pulses), fill);
  expect("exactly one fill start", pulses, 1);
  for (uint32_t w = 0; w < NW; w++) expect("every word of the filled line hits", step(P + w).ready, 1);

  expect("the next line is a cold miss too", hold(R), fill);
  for (uint32_t w = 0; w < NW; w++) expect("every word of the second line hits", step(R + w).ready, 1);
  expect("the first line is still there", step(P).ready, 1);

  expect("a line with the same set misses", hold(Q), fill);
  expect("the evicted line misses again", hold(P), fill);
  expect("the other set was not touched", step(R).ready, 1);
  expect("and the conflict repeats", hold(Q), fill);

  // A fill abandoned in the middle must leave the old line invalid
  reset();
  hold(P);
  for (int k = 0; k < L + 1; k++) {                   // exactly one word of Q arrives
    Out o = step(Q);
    expect("fill in progress: not ready", o.ready, 0);
    expect("a fill starts only in the first cycle", o.miss, k == 0);
  }
  expect("the old line is invalid after the abandoned fill", step(P).ready, 0);
  expect("the fill starts again from the first word", 1 + hold(P), fill);
  for (uint32_t w = 0; w < NW; w++) expect("every word of the refilled line hits", step(P + w).ready, 1);

  // A fill is abandoned when the core moves to a line that is present, and starts again from the first word
  reset();
  hold(P); hold(R);
  for (int k = 0; k < L + 1; k++) step(Q);
  expect("a resident line hits during a fill", step(R).ready, 1);
  expect("the abandoned fill restarts from the first word", hold(Q), fill);

  // Reset invalidates everything
  reset();
  hold(P);
  expect("hit before a reset", step(P).ready, 1);
  reset();
  expect("miss after a reset", step(P).ready, 0);
}

// ---- Directed tests, word policy: a miss waits exactly L cycles and fetches only its own word ----
static void directed_word() {
  const uint32_t P = BASE;                            // line 0, set 0
  const uint32_t R = BASE + NW;                       // line 1, set 1
  const uint32_t Q = BASE + NW * SETS;                // same set as P, next tag
  int pulses = 0;

  reset();
  expect("a cold word miss waits L cycles", hold(P, &pulses), L);
  expect("exactly one miss start", pulses, 1);
  expect("the word hits afterwards", step(P).ready, 1);
  expect("the next word of the line is not there", hold(P + 1), L);
  expect("the first word still hits", step(P).ready, 1);
  expect("the second word hits", step(P + 1).ready, 1);
  expect("a word of the second line misses", hold(R), L);
  expect("the first line is untouched", step(P).ready, 1);

  expect("another line in the same set evicts the words", hold(Q), L);
  expect("the evicted word misses again", hold(P), L);
  expect("and so does its neighbour", hold(P + 1), L);
  expect("the other set was not touched", step(R).ready, 1);

  // A wait that is abandoned stores nothing and starts again from scratch
  if (L >= 1) {
    reset();
    for (int k = 0; k < L; k++) expect("waiting", step(P).ready, 0);
    expect("waiting for another address", step(R).ready, 0);
    expect("an abandoned wait starts over", hold(P), L);
    expect("and the other address waits its own time", hold(R), L);
  }

  // Reset invalidates everything
  reset();
  hold(P);
  expect("hit before a reset", step(P).ready, 1);
  reset();
  expect("a miss starts after a reset", step(P).miss, 1);
}

// ---- Random test: address streams with redirects, conflicts and holds, compared with the model every cycle ----
static void test_random(std::mt19937& rng) {
  reset();
  static const int change_every[5] = {2, 5, 20, 100, 400};
  uint32_t a = BASE;
  for (int n = 0; n < 150000; n++) {
    if (rng() % change_every[(n / 3000) % 5] == 0) {   // phases from constant redirects to long holds
      switch (rng() % 5) {
        case 0:  a = a + 1; break;                                   // sequential
        case 1:  a = BASE + rng() % 64; break;                       // a small window
        case 2:  a = BASE + rng() % MEMW; break;                     // anywhere in memory
        case 3:  a = BASE + MEMW + rng() % 64; break;                // outside memory: reads as zero
        default: a = BASE + ((rng() % 5) << (S + W)) + ((rng() % 2) << W) + rng() % NW; break;   // conflicts
      }
    }
    step(a);
  }
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  dut = new Vicache;
  dut->clk = 0; dut->rst = 0; dut->addr = BASE; dut->mem_ready = 0; dut->mem_rdata = 0;
  std::mt19937 rng(1);   // fixed seed, so failures are reproducible
  for (uint32_t i = 0; i < MEMW; i++) backing[i] = rng();
  Mv.assign(SETS, 0); Mt.assign(SETS, 0); Md.assign(SETS * NW, 0); Mwv.assign(SETS, 0);

  static const int latencies[] = {0, 1, 3, 4};
  for (int lat : latencies) {
    // burst latencies tried for a line fill: none (the same as L), 0 and 1; the word fill never asks for a burst
    const int bursts[3] = {lat, 0, 1};
    for (int k = 0; k < 3; k++) {
      const int b = bursts[k];
      if (b > lat || (k > 0 && b == lat) || (k == 2 && b == 0) || (WF && b != lat)) continue;
      L = lat; B = b;
      if (WF) directed_word(); else directed();
      test_random(rng);
    }
  }

  // The random test must have exercised the interesting cases, or it proves little
  expect("coverage: fills completed", fills >= 200, 1);
  expect("coverage: hits", hits >= 2000, 1);
  expect("coverage: evictions", evictions >= 40, 1);
  expect("coverage: abandoned fills", aborts >= 40, 1);

  dut->final();
  delete dut;

  if (errors) {
    printf("FAILED: %d of %d checks\n", errors, checks);
    return 1;
  }
  printf("PASSED: %d checks\n", checks);
  return 0;
}
