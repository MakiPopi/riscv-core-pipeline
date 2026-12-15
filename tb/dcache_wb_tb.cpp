#include <cstdint>
#include <cstdio>
#include <random>
#include <set>
#include <vector>
#include "Vdcache_wb.h"
#include "verilated.h"

#ifndef SETS_LOG2
#define SETS_LOG2 2
#endif
#ifndef LINE_LOG2
#define LINE_LOG2 2
#endif
#ifndef WAYS
#define WAYS 1
#endif

static const int      S    = SETS_LOG2;
static const int      W    = LINE_LOG2;
static const int      NWAY = WAYS;
static const uint32_t SETS = 1u << S;
static const uint32_t NW   = 1u << W;                 // words per line

static const uint32_t BASE = 0x80000000u >> 2;        // word address of the first word of memory
static const uint32_t MEMW = 1u << 14;                // words of backing memory; zero outside

static Vdcache_wb* dut;
static int errors = 0, checks = 0;
static int L = 0;                                     // memory latency under test (extra cycles per access)
static uint32_t backing[MEMW];                        // the memory behind the cache (stale where the cache holds dirty words)
static uint32_t gold[MEMW];                           // what a program sees: the value of the last store to each word

static void expect(const char* what, uint32_t got, uint32_t want) {
  checks++;
  if (got != want) {
    errors++;
    if (errors <= 20) printf("FAIL [L=%d] %s: got=0x%x expected=0x%x\n", L, what, got, want);
  }
}

static uint32_t lanes(uint32_t old, uint32_t be, uint32_t data) {
  for (int i = 0; i < 4; i++)
    if ((be >> i) & 1) { uint32_t m = 0xFFu << (8 * i); old = (old & ~m) | (data & m); }
  return old;
}
static uint32_t mem_read(uint32_t a) { uint32_t off = a - BASE; return off < MEMW ? backing[off] : 0; }
static void mem_write(uint32_t a, uint32_t be, uint32_t data) {
  uint32_t off = a - BASE;
  if (off < MEMW) backing[off] = lanes(backing[off], be, data);       // outside the memory: ignored
}
static uint32_t gold_read(uint32_t a) { uint32_t off = a - BASE; return off < MEMW ? gold[off] : 0; }
static void gold_write(uint32_t a, uint32_t be, uint32_t data) {
  uint32_t off = a - BASE;
  if (off < MEMW) gold[off] = lanes(gold[off], be, data);
}

// The memory's data port, like rtl/mem.sv
static bool m_busy;
static int  m_cnt;

// ---- Model of the cache: NWAY ways of SETS lines; li(way, set) indexes a line, di(way, set, off) a word ----
static inline uint32_t li(int way, uint32_t set) { return (uint32_t)way * SETS + set; }
static inline uint32_t di(int way, uint32_t set, uint32_t off) { return li(way, set) * NW + off; }
static std::vector<uint32_t> Mt, Mwv, Mdk, Mrk, Md;   // tags, valid bits, dirty bits, LRU ranks (0 = most recent), data
static bool     Mwait;                                // the previous cycle was a fetch that had not completed
static uint32_t Mwaddr;
static std::set<uint32_t> touched;                    // word addresses (inside the memory) that were accessed
static long load_hits = 0, store_hits = 0, fetches = 0, writebacks = 0, allocs = 0, takeovers = 0;

static void reset() {
  dut->req = 0; dut->addr = BASE; dut->be = 0; dut->wdata = 0; dut->mem_ready = 0; dut->mem_rdata = 0;
  dut->rst = 1;
  for (int i = 0; i < 2; i++) { dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval(); }
  dut->rst = 0;
  dut->eval();
  for (auto& v : Mwv) v = 0;
  for (auto& v : Mdk) v = 0;
  for (int k = 0; k < NWAY; k++)
    for (uint32_t s = 0; s < SETS; s++) Mrk[li(k, s)] = k;
  Mwait = false; m_busy = false; m_cnt = 0;
  for (uint32_t i = 0; i < MEMW; i++) gold[i] = backing[i];     // the dirty words are lost at a reset
  touched.clear();
}

struct Out { bool ready; uint32_t rdata; bool miss; bool wb; };

static Out step(bool req, uint32_t a, uint32_t be, uint32_t wd) {
  const uint32_t off = a & (NW - 1), set = (a >> W) & (SETS - 1), tag = a >> (S + W);
  const bool in_range = (a - BASE) < MEMW;
  const bool store = req && be != 0;
  const bool cached = req && in_range;

  int hw = -1;                                        // the way that holds the line
  for (int k = 0; k < NWAY; k++)
    if (Mt[li(k, set)] == tag && Mwv[li(k, set)] != 0) hw = k;
  const bool any_hit = hw >= 0;
  int victim = 0;                                     // otherwise: an empty way (the lowest), else the least recently used
  for (int k = 0; k < NWAY; k++)
    if (Mrk[li(k, set)] == (uint32_t)(NWAY - 1)) victim = k;
  for (int k = NWAY - 1; k >= 0; k--)
    if (Mwv[li(k, set)] == 0) victim = k;
  const int way = any_hit ? hw : victim;
  const uint32_t sv = Mwv[li(way, set)], sd = Mdk[li(way, set)];

  const bool present = in_range && any_hit && ((sv >> off) & 1);
  const bool full = store && be == 0xF;
  const bool need_evict = cached && !any_hit && sd != 0;
  const bool need_fetch = cached && !need_evict && !present && !full;
  const bool alloc = cached && !need_evict && !present && full;
  uint32_t eidx = 0;
  for (int i = (int)NW - 1; i >= 0; i--) if ((sd >> i) & 1) eidx = i;

  // what the cache must ask of the memory
  bool e_mreq = false;
  uint32_t e_ma = a, e_mbe = 0, e_mwd = 0;
  if (req && !in_range)  { e_mreq = true; e_mbe = be; e_mwd = wd; }
  else if (need_evict)   { e_mreq = true; e_ma = (Mt[li(way, set)] << (S + W)) | (set << W) | eidx; e_mbe = 0xF; e_mwd = Md[di(way, set, eidx)]; }
  else if (need_fetch)   { e_mreq = true; }

  dut->req = req; dut->addr = a; dut->be = be; dut->wdata = wd;
  dut->mem_ready = 0; dut->mem_rdata = 0;
  dut->eval();                                        // the memory-side requests do not depend on the memory's answer
  const bool     mreq = dut->mem_req;
  const uint32_t ma = dut->mem_addr, mbe = dut->mem_be, mwd = dut->mem_wdata;
  const int      d_eff = (mreq && m_busy) ? m_cnt : 0;
  const bool     mrdy  = (L == 0) ? true : (mreq && d_eff == L);
  const uint32_t mrd   = mem_read(ma);
  dut->mem_ready = mrdy; dut->mem_rdata = mrd;
  dut->eval();

  const bool     e_ready = !req ? false : !in_range ? mrdy : need_evict ? false : (present || alloc) ? true : mrdy;
  const bool     e_miss  = need_fetch && !(Mwait && Mwaddr == a);
  const bool     e_wb    = need_evict && mrdy;
  const uint32_t e_rd    = present ? Md[di(way, set, off)] : mrd;

  expect("mem_req", mreq, e_mreq);
  expect("mem_addr", ma, e_ma);
  expect("mem_be", mbe, e_mbe);
  expect("mem_wdata", mwd, e_mwd);
  expect("ready", dut->ready, e_ready);
  expect("miss_start", dut->miss_start, e_miss);
  expect("wb_done", dut->wb_done, e_wb);
  Out o{(bool)dut->ready, dut->rdata, (bool)dut->miss_start, (bool)dut->wb_done};
  if (req && !store && e_ready) {
    expect("rdata matches the model", o.rdata, e_rd);
    expect("rdata is the last value stored (independent of the cache)", o.rdata, gold_read(a));
  }

  dut->clk = 1; dut->eval(); dut->clk = 0; dut->eval();

  // the memory and the program's view
  if (mreq && mrdy && mbe != 0) mem_write(ma, mbe, mwd);
  m_busy = mreq && !mrdy; m_cnt = d_eff + 1;
  if (store && e_ready) gold_write(a, be, wd);
  if (req && in_range) touched.insert(a);

  // the cache
  if (cached) {
    if (need_evict) {
      if (mrdy) { Mdk[li(way, set)] &= ~(1u << eidx); writebacks++; }
    } else if (present) {
      if (store) {
        Md[di(way, set, off)] = lanes(Md[di(way, set, off)], be, wd);
        Mdk[li(way, set)] |= 1u << off;
        store_hits++;
      } else load_hits++;
    } else if (alloc) {
      Md[di(way, set, off)] = wd;
      Mt[li(way, set)] = tag;
      if (any_hit) { Mwv[li(way, set)] |= 1u << off; Mdk[li(way, set)] |= 1u << off; }
      else         { if (sv) takeovers++; Mwv[li(way, set)] = 1u << off; Mdk[li(way, set)] = 1u << off; }
      allocs++;
    } else if (need_fetch && mrdy) {
      Md[di(way, set, off)] = store ? lanes(mrd, be, wd) : mrd;
      Mt[li(way, set)] = tag;
      if (any_hit) { Mwv[li(way, set)] |= 1u << off; if (store) Mdk[li(way, set)] |= 1u << off; }
      else         { if (sv) takeovers++; Mwv[li(way, set)] = 1u << off; Mdk[li(way, set)] = store ? (1u << off) : 0; }
      fetches++;
    }
    if (!need_evict && e_ready) {                     // a completed access makes its way the most recently used
      const uint32_t r = Mrk[li(way, set)];
      for (int k = 0; k < NWAY; k++) {
        if (k == way) Mrk[li(k, set)] = 0;
        else if (Mrk[li(k, set)] < r) Mrk[li(k, set)]++;
      }
    }
  }
  Mwait = need_fetch && !mrdy; Mwaddr = a;
  return o;
}

// Hold a request until the cache is ready, as the core does; returns the cycles in which it was not ready
static int issue(uint32_t a, uint32_t be, uint32_t wd, uint32_t* rd = nullptr, int* misses = nullptr, int* wbs = nullptr) {
  int n = 0, m = 0, w = 0;
  for (;;) {
    Out o = step(true, a, be, wd);
    m += o.miss; w += o.wb;
    if (o.ready) { if (rd) *rd = o.rdata; break; }
    if (++n > (int)(NW + 3) * (L + 2) + 20) { expect("the request never completed", 0, 1); break; }
  }
  if (misses) *misses = m;
  if (wbs) *wbs = w;
  return n;
}

// The invariants of write-back, checked on the model: for every address, the cache or the memory holds the last value
// stored; a clean cached word equals the memory; dirty implies valid. With several ways also: the LRU ranks of a set are a
// permutation, and no line is in two ways
static void check_one(uint32_t a) {
  if ((a - BASE) >= MEMW) return;
  const uint32_t off = a & (NW - 1), set = (a >> W) & (SETS - 1), tag = a >> (S + W);
  int hw = -1;
  for (int k = 0; k < NWAY; k++)
    if (Mt[li(k, set)] == tag && Mwv[li(k, set)] != 0) hw = k;
  const bool pres = hw >= 0 && ((Mwv[li(hw, set)] >> off) & 1);
  const uint32_t eff = pres ? Md[di(hw, set, off)] : mem_read(a);
  expect("coherence: the cache or the memory holds the last stored value", eff, gold_read(a));
  if (pres && !((Mdk[li(hw, set)] >> off) & 1))
    expect("a clean cached word equals the memory", Md[di(hw, set, off)], mem_read(a));
}
static void check_all() {
  for (uint32_t a : touched) check_one(a);
  for (uint32_t s = 0; s < SETS; s++)
    for (int k = 0; k < NWAY; k++) expect("dirty implies valid", Mdk[li(k, s)] & ~Mwv[li(k, s)], 0);
  if (NWAY > 1) {
    for (uint32_t s = 0; s < SETS; s++) {
      uint32_t seen = 0;
      for (int k = 0; k < NWAY; k++) seen |= 1u << Mrk[li(k, s)];
      expect("the LRU ranks of a set are a permutation", seen, (1u << NWAY) - 1);
      for (int k = 0; k < NWAY; k++)
        for (int j = k + 1; j < NWAY; j++)
          expect("no line is in two ways", Mwv[li(k, s)] != 0 && Mwv[li(j, s)] != 0 && Mt[li(k, s)] == Mt[li(j, s)], 0);
    }
  }
}

// ---- Directed tests, direct-mapped: the timing is worked out by hand ----
static void directed() {
  const uint32_t P = BASE;                            // line 0, set 0
  const uint32_t Q = BASE + NW * SETS;                // same set, another tag
  const uint32_t Z = BASE + MEMW + 3;                 // outside the memory
  uint32_t rd = 0;
  int m = 0, w = 0;

  reset();
  const uint32_t p0 = mem_read(P), p1 = mem_read(P + 1), q0 = mem_read(Q), q1 = mem_read(Q + 1);

  expect("a cold load miss waits L cycles", issue(P, 0, 0, &rd, &m, &w), L);
  expect("one memory read started", m, 1);
  expect("and nothing was written back", w, 0);
  expect("it loaded the memory's word", rd, p0);
  expect("a hit takes no time", issue(P, 0, 0), 0);

  expect("a store hit takes no time", issue(P, 0xF, 0x11111111), 0);
  expect("the memory has not seen the store (write-back)", mem_read(P), p0);
  issue(P, 0, 0, &rd);
  expect("a load of it hits and sees the new value", rd, 0x11111111);
  expect("a byte store hit takes no time", issue(P, 0x2, 0x0000AB00), 0);
  issue(P, 0, 0, &rd);
  expect("only its lane changed", rd, 0x1111AB11);

  expect("a full-word store to an absent word allocates without a memory access",
         issue(P + 1, 0xF, 0x22222222, nullptr, &m), 0);
  expect("and starts no memory read", m, 0);
  expect("the memory has not seen it either", mem_read(P + 1), p1);

  expect("a conflicting load writes back both dirty words, then fetches", issue(Q, 0, 0, &rd, &m, &w), 2 * (L + 1) + L);
  expect("two write-backs", w, 2);
  expect("one read", m, 1);
  expect("it loaded the new line's word", rd, q0);
  expect("the first dirty word reached the memory", mem_read(P), 0x1111AB11);
  expect("the second dirty word reached the memory", mem_read(P + 1), 0x22222222);

  expect("the evicted line misses again", issue(P, 0, 0, &rd, &m, &w), L);
  expect("a clean line is replaced without a write-back", w, 0);
  expect("the old line comes back from the memory", rd, 0x1111AB11);

  expect("a partial store miss fetches the word first", issue(Q + 1, 0x4, 0x00330000, nullptr, &m, &w), L);
  expect("one read", m, 1);
  expect("and no write-back", w, 0);
  const uint32_t q1m = lanes(q1, 0x4, 0x00330000);
  issue(Q + 1, 0, 0, &rd);
  expect("the merged word is cached", rd, q1m);
  expect("the memory still has the old word", mem_read(Q + 1), q1);

  expect("a full-word store that conflicts writes back one dirty word, then allocates",
         issue(P, 0xF, 0x44444444, nullptr, &m, &w), L + 1);
  expect("one write-back", w, 1);
  expect("and no read", m, 0);
  expect("the written-back word reached the memory", mem_read(Q + 1), q1m);
  issue(P, 0, 0, &rd);
  expect("the stored word is cached", rd, 0x44444444);

  expect("a load outside the memory waits L cycles", issue(Z, 0, 0, &rd, &m, &w), L);
  expect("and reads zero", rd, 0);
  expect("it is not cached: the next load waits again", issue(Z, 0, 0), L);
  expect("a store there waits L cycles", issue(Z, 0xF, 0x55), L);
  expect("and a load after it still waits", issue(Z, 0, 0, &rd), L);
  expect("and still reads zero", rd, 0);
  check_all();

  reset();                                            // the dirty word of P is lost
  expect("after a reset the cache is empty", issue(P, 0, 0, &rd), L);
  expect("and the memory has the written-back value", rd, mem_read(P));
  (void)p1; (void)q0;
}

// ---- Directed tests, associative: lines of one set differ by T words ----
static void directed_ways() {
  const uint32_t T = NW * SETS;
  const uint32_t Z = BASE + MEMW + 3;                 // outside the memory
  uint32_t rd = 0;
  int m = 0, wbk = 0;

  // every way of a set takes one line, and the lines stay while there is room
  reset();
  for (int k = 0; k < NWAY; k++)
    expect("a cold line takes a free way: a miss of L cycles", issue(BASE + k * T, 0, 0), L);
  for (int k = 0; k < NWAY; k++)
    expect("and all of them are present", issue(BASE + k * T, 0, 0), 0);

  // one line more replaces the least recently used: line 0, the first touched in the loop above
  expect("a line beyond the associativity misses", issue(BASE + NWAY * T, 0, 0), L);
  for (int k = 1; k <= NWAY; k++)
    expect("the lines used more recently are still present", issue(BASE + k * T, 0, 0), 0);
  expect("the least recently used line was replaced", issue(BASE, 0, 0), L);

  // a hit makes a line the most recently used
  reset();
  for (int k = 0; k < NWAY; k++) issue(BASE + k * T, 0, 0);
  expect("touch line 0", issue(BASE, 0, 0), 0);
  expect("a new line now replaces line 1", issue(BASE + NWAY * T, 0, 0), L);
  expect("line 0 survived", issue(BASE, 0, 0), 0);
  expect("line 1 was replaced", issue(BASE + T, 0, 0), L);

  // a dirty line that is the least recently used is written back when it is replaced
  reset();
  expect("a full-word store allocates without a memory access", issue(BASE, 0xF, 0x12345678, nullptr, &m), 0);
  expect("and starts no read", m, 0);
  for (int k = 1; k < NWAY; k++) issue(BASE + k * T, 0, 0);
  expect("a new line replaces the dirty LRU line: write-back, then fetch",
         issue(BASE + NWAY * T, 0, 0, &rd, &m, &wbk), (L + 1) + L);
  expect("one write-back", wbk, 1);
  expect("one read", m, 1);
  expect("the dirty word reached the memory", mem_read(BASE), 0x12345678);
  expect("replacing a clean line costs no write-back", issue(BASE + (NWAY + 1) * T, 0, 0, &rd, &m, &wbk), L);
  expect("no write-back", wbk, 0);

  // addresses outside the memory are never cached
  expect("a load outside the memory waits L cycles", issue(Z, 0, 0, &rd), L);
  expect("and reads zero", rd, 0);
  expect("it is not cached: the next load waits again", issue(Z, 0, 0), L);
  expect("a store there waits L cycles", issue(Z, 0xF, 0x55), L);
  check_all();

  reset();
  expect("after a reset the cache is empty", issue(BASE, 0, 0, &rd), L);
  expect("and the memory has the written-back value", rd, mem_read(BASE));
}

// ---- Random test: loads and stores held until ready, with idle cycles, compared with the model every cycle ----
static void test_random(std::mt19937& rng) {
  reset();
  static const uint32_t partial[9] = {1, 2, 4, 8, 3, 12, 5, 10, 6};
  uint32_t pool[32];
  int npool = 12;
  bool active = false;
  uint32_t a = BASE, be = 0, wd = 0;
  for (int n = 0; n < 150000; n++) {
    if (n % 20000 == 0) {                              // new address pools: a small window, conflicts, outside memory
      if (NWAY == 1) {                                 // unchanged, so the direct-mapped counts stay the same
        for (int i = 0; i < 6; i++)  pool[i] = BASE + rng() % 24;
        for (int i = 6; i < 11; i++) pool[i] = BASE + ((rng() % 5) << (S + W)) + ((rng() % 2) << W) + rng() % NW;
        pool[11] = BASE + MEMW + rng() % 8;
      } else {                                         // more lines than ways in a set, or nothing is ever replaced
        npool = 6 + (4 + 3 * NWAY) + 1;
        for (int i = 0; i < 6; i++) pool[i] = BASE + rng() % 24;
        for (int i = 6; i < npool - 1; i++)
          pool[i] = BASE + ((rng() % (2 * NWAY + 2)) << (S + W)) + ((rng() % 2) << W) + rng() % NW;
        pool[npool - 1] = BASE + MEMW + rng() % 8;
      }
    }
    if (!active && rng() % 3 != 0) {
      active = true;
      a = pool[rng() % npool];
      const unsigned r = rng() % 4;
      be = (r < 2) ? 0 : (r == 2 ? 0xF : partial[rng() % 9]);
      wd = rng();
    }
    Out o = step(active, active ? a : BASE, active ? be : 0, active ? wd : (uint32_t)rng());
    if (active && o.ready) { active = false; check_one(a); }
    if (n % 500 == 0) check_all();
  }
  check_all();
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  dut = new Vdcache_wb;
  dut->clk = 0; dut->rst = 0; dut->req = 0; dut->addr = BASE; dut->be = 0; dut->wdata = 0;
  dut->mem_ready = 0; dut->mem_rdata = 0;
  std::mt19937 rng(1);   // fixed seed, so failures are reproducible
  for (uint32_t i = 0; i < MEMW; i++) backing[i] = rng();
  Mt.assign(NWAY * SETS, 0); Mwv.assign(NWAY * SETS, 0); Mdk.assign(NWAY * SETS, 0); Mrk.assign(NWAY * SETS, 0);
  Md.assign(NWAY * SETS * NW, 0);

  static const int latencies[] = {0, 1, 3, 4};
  for (int lat : latencies) {
    L = lat;
    if (NWAY == 1) directed(); else directed_ways();
    test_random(rng);
  }

  // The random test must have exercised the interesting cases, or it proves little
  expect("coverage: load hits", load_hits >= 2000, 1);
  expect("coverage: store hits", store_hits >= 500, 1);
  expect("coverage: fetches", fetches >= 200, 1);
  expect("coverage: write-backs", writebacks >= 100, 1);
  expect("coverage: allocations without a fetch", allocs >= 100, 1);
  if (NWAY > 1) expect("coverage: replacements of valid lines", takeovers >= 100, 1);

  dut->final();
  delete dut;

  if (errors) {
    printf("FAILED: %d of %d checks\n", errors, checks);
    return 1;
  }
  printf("PASSED: %d checks\n", checks);
  return 0;
}
