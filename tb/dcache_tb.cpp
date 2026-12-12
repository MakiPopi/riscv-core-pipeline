#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>
#include "Vdcache.h"
#include "verilated.h"

#ifndef SETS_LOG2
#define SETS_LOG2 2
#endif
#ifndef LINE_LOG2
#define LINE_LOG2 2
#endif

static const int      S    = SETS_LOG2;
static const int      W    = LINE_LOG2;
static const uint32_t SETS = 1u << S;
static const uint32_t NW   = 1u << W;                 // words per line

static const uint32_t BASE = 0x80000000u >> 2;        // word address of the first word of memory
static const uint32_t MEMW = 1u << 14;                // words of backing memory; zero outside

static Vdcache* dut;
static int errors = 0, checks = 0;
static int L = 0;                                     // memory latency under test (extra cycles per access)
static uint32_t backing[MEMW];                        // the memory behind the cache

static void expect(const char* what, uint32_t got, uint32_t want) {
  checks++;
  if (got != want) {
    errors++;
    if (errors <= 20) printf("FAIL [L=%d] %s: got=0x%x expected=0x%x\n", L, what, got, want);
  }
}

// ---- The memory behind the cache: the data port of rtl/mem.sv ----
static uint32_t mem_read(uint32_t a) { uint32_t off = a - BASE; return off < MEMW ? backing[off] : 0; }
static void mem_write(uint32_t a, uint32_t be, uint32_t data) {
  uint32_t off = a - BASE;
  if (off >= MEMW) return;                            // outside memory: ignored
  for (int i = 0; i < 4; i++)
    if ((be >> i) & 1) {
      uint32_t m = 0xFFu << (8 * i);
      backing[off] = (backing[off] & ~m) | (data & m);
    }
}
static bool m_busy;                                   // dbusy_q of mem.sv
static int  m_cnt;                                    // dcnt of mem.sv

// ---- Model of the cache ----
static std::vector<uint32_t> Mt, Mwv, Md;             // tags, valid bits of the words of each set, data
static bool     Mwait;                                // the previous cycle was a load miss that had not completed
static uint32_t Mwaddr;
static long load_hits = 0, store_hits = 0, load_misses = 0, evictions = 0;   // coverage of the random test

static void reset() {
  dut->req = 0; dut->addr = BASE; dut->be = 0; dut->wdata = 0; dut->mem_ready = 0; dut->mem_rdata = 0;
  dut->rst = 1;
  for (int i = 0; i < 2; i++) { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }
  dut->rst = 0;
  dut->eval();
  for (auto& v : Mwv) v = 0;
  Mwait = false; m_busy = false; m_cnt = 0;           // the real memory is reset by the same signal
}

struct Out { bool ready; uint32_t rdata; bool miss; };

// One clock cycle: the core presents a request (or none), every output is checked, then the clock edge, then the models
static Out step(bool req, uint32_t a, uint32_t be, uint32_t wd) {
  const uint32_t off = a & (NW - 1), set = (a >> W) & (SETS - 1), tag = a >> (S + W);
  const bool store = req && be != 0, load = req && be == 0;
  const bool cacheable = (a - BASE) < MEMW;           // only addresses inside the memory are cached

  dut->req = req; dut->addr = a; dut->be = be; dut->wdata = wd;
  dut->mem_ready = 0; dut->mem_rdata = 0;
  dut->eval();                                        // the memory-side requests do not depend on the memory's answer
  const bool     mreq = dut->mem_req;
  const uint32_t ma = dut->mem_addr, mbe = dut->mem_be, mwd = dut->mem_wdata;
  // the memory's data port, like rtl/mem.sv
  const int      d_eff = (mreq && m_busy) ? m_cnt : 0;
  const bool     mrdy  = (L == 0) ? true : (mreq && d_eff == L);
  const uint32_t mrd   = mem_read(ma);
  dut->mem_ready = mrdy; dut->mem_rdata = mrd;
  dut->eval();

  const bool hit = cacheable && ((Mwv[set] >> off) & 1) && Mt[set] == tag;
  expect("mem_req", mreq, store || (load && !hit));
  expect("mem_addr", ma, a);
  expect("mem_be", mbe, be);
  expect("mem_wdata", mwd, wd);
  expect("miss_start", dut->miss_start, load && !hit && !(Mwait && Mwaddr == a));
  Out o{(bool)dut->ready, dut->rdata, (bool)dut->miss_start};
  if (req) {
    const bool exp_ready = (store || !hit) ? mrdy : true;
    expect("ready", o.ready, exp_ready);
    if (load && exp_ready) {
      expect("rdata matches the model", o.rdata, hit ? Md[(set << W) | off] : mrd);
      expect("rdata matches the memory", o.rdata, mem_read(a));   // independent: write-through keeps the cache coherent
    }
  }

  dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval();

  // the memory
  if (mrdy && mbe != 0) mem_write(ma, mbe, mwd);
  m_busy = mreq && !mrdy; m_cnt = d_eff + 1;

  // the cache
  if (store) {
    if (hit && mrdy) {
      uint32_t& w = Md[(set << W) | off];
      for (int i = 0; i < 4; i++)
        if ((be >> i) & 1) { uint32_t m = 0xFFu << (8 * i); w = (w & ~m) | (wd & m); }
      store_hits++;
    }
  } else if (load && !hit && mrdy && cacheable) {
    load_misses++;
    Md[(set << W) | off] = mrd;
    if (Mt[set] == tag) {
      Mwv[set] |= 1u << off;
    } else {
      if (Mwv[set]) evictions++;
      Mwv[set] = 1u << off;
    }
    Mt[set] = tag;
  } else if (load && hit) {
    load_hits++;
  }
  Mwait = load && !hit && !mrdy; Mwaddr = a;
  return o;
}

// Hold a request until the cache is ready, as the core does; returns the cycles in which it was not ready
static int issue(uint32_t a, uint32_t be, uint32_t wd, uint32_t* rd = nullptr, int* pulses = nullptr) {
  int n = 0, p = 0;
  for (;;) {
    Out o = step(true, a, be, wd);
    p += o.miss;
    if (o.ready) { if (rd) *rd = o.rdata; break; }
    if (++n > 4 * (L + 2)) { expect("the request never completed", 0, 1); break; }
  }
  if (pulses) *pulses = p;
  return n;
}
static int load(uint32_t a, uint32_t* rd = nullptr, int* p = nullptr) { return issue(a, 0, 0, rd, p); }
static int store(uint32_t a, uint32_t be, uint32_t wd) { return issue(a, be, wd); }

// ---- Directed tests: the timing is worked out by hand ----
static void directed() {
  const uint32_t P = BASE;                            // line 0, set 0
  const uint32_t Q = BASE + NW * SETS;                // same set as P, another tag
  const uint32_t Z = BASE + 3 * NW * SETS + NW + 1;   // somewhere else
  int pulses = 0;
  uint32_t rd = 0;

  // loads
  reset();
  expect("a cold load miss waits L cycles", load(P, &rd, &pulses), L);
  expect("exactly one miss start", pulses, 1);
  expect("the loaded word is the memory's", rd, mem_read(P));
  expect("the same word hits at once", load(P), 0);
  expect("the next word of the line misses", load(P + 1), L);
  expect("and then hits", load(P + 1), 0);

  // stores
  reset();
  load(P);
  expect("a store waits L cycles even when the word is present", store(P, 0xF, 0x11223344), L);
  expect("a load of it hits at once", load(P, &rd), 0);
  expect("and sees the new value", rd, 0x11223344);
  store(P, 0x2, 0x0000AB00);
  load(P, &rd);
  expect("a byte store changes only its lane", rd, 0x1122AB44);
  store(P, 0x8, 0x77000000);
  load(P, &rd);
  expect("another lane", rd, 0x7722AB44);
  expect("a store to an absent word waits L cycles", store(Z, 0xF, 0xCAFEBABE), L);
  expect("and does not allocate: the load misses", load(Z, &rd), L);
  expect("and sees the stored value", rd, 0xCAFEBABE);

  // conflicts
  reset();
  load(P);
  expect("another line in the same set misses", load(Q), L);
  expect("and evicts the old line", load(P), L);
  expect("its neighbour was evicted too", load(P + 1), L);

  // a store to another line of the same set does not evict (no write-allocate)
  reset();
  load(P);
  expect("a store to another line of the set waits L cycles", store(Q, 0xF, 0x77), L);
  expect("the resident line still hits", load(P, &rd), 0);
  expect("with its own data", rd, mem_read(P));
  expect("the stored word reached the memory", mem_read(Q), 0x77);

  // addresses outside the memory are never cached: the memory ignores stores there and reads zero
  const uint32_t Y = BASE + MEMW + 3;
  reset();
  expect("a load from outside memory waits L cycles", load(Y, &rd), L);
  expect("and reads zero", rd, 0);
  expect("it is not cached: the next load waits again", load(Y), L);
  expect("a store there waits L cycles", store(Y, 0xF, 0x1234), L);
  expect("a load after it still waits", load(Y, &rd), L);
  expect("and still reads zero", rd, 0);

  // reset invalidates everything
  reset();
  load(P);
  expect("hit before a reset", load(P), 0);
  reset();
  expect("miss after a reset", load(P), L);
}

// ---- Random test: loads and stores held until ready, with idle cycles, compared with the model every cycle ----
static void test_random(std::mt19937& rng) {
  reset();
  static const uint32_t bes[10] = {1, 2, 4, 8, 3, 12, 15, 5, 10, 6};
  uint32_t pool[12];
  bool active = false;
  uint32_t a = BASE, be = 0, wd = 0;
  for (int n = 0; n < 150000; n++) {
    if (n % 20000 == 0) {                              // new address pools: a small window, conflicts, outside memory
      for (int i = 0; i < 6; i++)  pool[i] = BASE + rng() % 24;
      for (int i = 6; i < 11; i++) pool[i] = BASE + ((rng() % 5) << (S + W)) + ((rng() % 2) << W) + rng() % NW;
      pool[11] = BASE + MEMW + rng() % 8;
    }
    if (!active && rng() % 3 != 0) {
      active = true;
      a  = pool[rng() % 12];
      be = (rng() & 1) ? 0 : bes[rng() % 10];
      wd = rng();
    }
    Out o = step(active, active ? a : BASE, active ? be : 0, active ? wd : (uint32_t)rng());
    if (active && o.ready) active = false;
  }
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  dut = new Vdcache;
  dut->clk = 0; dut->rst = 0; dut->req = 0; dut->addr = BASE; dut->be = 0; dut->wdata = 0;
  dut->mem_ready = 0; dut->mem_rdata = 0;
  std::mt19937 rng(1);   // fixed seed, so failures are reproducible
  for (uint32_t i = 0; i < MEMW; i++) backing[i] = rng();
  Mt.assign(SETS, 0); Mwv.assign(SETS, 0); Md.assign(SETS * NW, 0);

  static const int latencies[] = {0, 1, 3, 4};
  for (int lat : latencies) {
    L = lat;
    directed();
    test_random(rng);
  }

  // The random test must have exercised the interesting cases, or it proves little
  expect("coverage: load hits", load_hits >= 2000, 1);
  expect("coverage: store hits", store_hits >= 500, 1);
  expect("coverage: load misses", load_misses >= 200, 1);
  expect("coverage: evictions", evictions >= 40, 1);

  dut->final();
  delete dut;

  if (errors) {
    printf("FAILED: %d of %d checks\n", errors, checks);
    return 1;
  }
  printf("PASSED: %d checks\n", checks);
  return 0;
}
