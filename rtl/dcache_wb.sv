// Set-associative data cache, write-back with write-allocate, between the core's data port and the memory's data port.
// WAYS ways (1, 2 or 4) of SETS lines each, true LRU replacement; WAYS = 1 is the direct-mapped cache. One valid bit and
// one dirty bit per word, one tag per line. The only state is in the arrays, so an abandoned request leaves a consistent cache.
//   - a hit in any way (load or store) is ready at once with no memory access; a store hit sets the word's dirty bit; the
//     way becomes the most recently used;
//   - a line that is in no way takes over a victim way: the lowest-numbered way with no valid word if there is one, else
//     the least recently used. If the victim has dirty words they are first written back, one word per memory write,
//     lowest index first; each completed write clears the word's dirty bit; the request is not ready meanwhile;
//   - then a full-word store (be = 1111) allocates without fetching the word and is ready at once;
//     a load or a partial store fetches the word from memory (a load gets it in the cycle it arrives; a partial store
//     merges it with its bytes), and the word becomes valid (and dirty, for a store); the tag is taken over, and the
//     line's other words are invalidated;
//   - an address outside the memory is never cached: the request goes straight to the memory.
// The core holds a request (same address, byte enables and data) until ready.
module dcache_wb #(
  parameter int SETS_LOG2 = 6,     // log2 of the number of sets per way (at least 1)
  parameter int LINE_LOG2 = 2,     // log2 of the words per line (at least 1)
  parameter int WAYS      = 1,     // associativity: 1, 2 or 4
  parameter logic [31:0] BASE  = 32'h8000_0000,   // the memory's first byte address
  parameter int          WORDS = 16384            // the memory's size in words: only addresses inside it are cached
) (
  input  logic        clk,
  input  logic        rst,

  // Core side
  input  logic        req,
  input  logic [31:2] addr,        // word address
  input  logic [3:0]  be,          // nonzero: a store
  input  logic [31:0] wdata,
  output logic [31:0] rdata,       // valid for a load when ready
  output logic        ready,

  // Memory side: the memory's data port
  output logic        mem_req,
  output logic [31:2] mem_addr,
  output logic [3:0]  mem_be,
  output logic [31:0] mem_wdata,
  input  logic [31:0] mem_rdata,
  input  logic        mem_ready,

  output logic        miss_start,  // a request starts its memory read (a load miss or a partial-store miss)
  output logic        wb_done      // a dirty word is written back (the write completes in this cycle)
);

  localparam int SETS       = 1 << SETS_LOG2;
  localparam int LINE_WORDS = 1 << LINE_LOG2;
  localparam int TAG_BITS   = 30 - SETS_LOG2 - LINE_LOG2;
  localparam int AW         = $clog2(WORDS);
  localparam int WB         = (WAYS > 1) ? $clog2(WAYS) : 1;     // bits of a way number (at least 1)

  logic [31:0]           data     [WAYS][SETS * LINE_WORDS];
  logic [TAG_BITS-1:0]   tag_q    [WAYS][SETS];
  logic [LINE_WORDS-1:0] wvalid_q [WAYS][SETS];      // which words of the line are present
  logic [LINE_WORDS-1:0] dirty_q  [WAYS][SETS];      // which of them are newer than the memory (dirty implies valid)
  logic [WB-1:0]         rank_q   [WAYS][SETS];      // LRU rank of each way in its set: 0 = most recently used

  logic [LINE_LOG2-1:0] off;
  logic [SETS_LOG2-1:0] set;
  logic [TAG_BITS-1:0]  tag;

  assign off = addr[LINE_LOG2+1:2];
  assign set = addr[LINE_LOG2+SETS_LOG2+1:LINE_LOG2+2];
  assign tag = addr[31:LINE_LOG2+SETS_LOG2+2];

  // Only addresses inside the memory are cached (the memory ignores stores outside it and reads zero there)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:2] moff;               // only the bits above the memory's index are used here
  /* verilator lint_on UNUSEDSIGNAL */
  logic        in_range;
  assign moff     = addr - BASE[31:2];
  assign in_range = (moff[31:AW+2] == '0);

  // Which way holds the line (a way with no valid word holds nothing)
  logic [WAYS-1:0] way_hit;
  always_comb begin
    for (int w = 0; w < WAYS; w++)
      way_hit[w] = (tag_q[w][set] == tag) && (wvalid_q[w][set] != '0);
  end

  logic          any_hit;
  logic [WB-1:0] hit_way, victim, way;
  always_comb begin
    any_hit = 1'b0;
    hit_way = '0;
    for (int w = WAYS - 1; w >= 0; w--)
      if (way_hit[w]) begin
        any_hit = 1'b1;
        hit_way = WB'(w);
      end
  end

  // The way a missing line takes over: the least recently used, or an empty one (the lowest-numbered) if there is one
  always_comb begin
    victim = '0;
    for (int w = 0; w < WAYS; w++)
      if (rank_q[w][set] == WB'(WAYS - 1)) victim = WB'(w);
    for (int w = WAYS - 1; w >= 0; w--)
      if (wvalid_q[w][set] == '0) victim = WB'(w);
  end

  assign way = any_hit ? hit_way : victim;

  // The selected way's line
  logic [TAG_BITS-1:0]   sel_tag;
  logic [LINE_WORDS-1:0] sel_valid, sel_dirty;
  logic [WB-1:0]         sel_rank;
  logic [31:0]           sel_word;
  always_comb begin
    sel_tag   = '0;
    sel_valid = '0;
    sel_dirty = '0;
    sel_rank  = '0;
    sel_word  = '0;
    for (int w = 0; w < WAYS; w++)
      if (way == WB'(w)) begin
        sel_tag   = tag_q[w][set];
        sel_valid = wvalid_q[w][set];
        sel_dirty = dirty_q[w][set];
        sel_rank  = rank_q[w][set];
        sel_word  = data[w][{set, off}];
      end
  end

  logic is_store, cached, present, full_store;
  assign is_store   = req && (be != 4'b0000);
  assign cached     = req && in_range;
  assign present    = in_range && any_hit && sel_valid[off];
  assign full_store = is_store && (be == 4'b1111);

  logic need_evict, need_fetch, alloc_store;
  assign need_evict  = cached && !any_hit && (sel_dirty != '0);
  assign need_fetch  = cached && !need_evict && !present && !full_store;
  assign alloc_store = cached && !need_evict && !present && full_store;

  // The dirty word to write back first: the lowest index
  logic [LINE_LOG2-1:0] evict_idx;
  always_comb begin
    evict_idx = '0;
    for (int i = LINE_WORDS - 1; i >= 0; i--)
      if (sel_dirty[i]) evict_idx = LINE_LOG2'(i);
  end

  logic [31:0] sel_evict_word;
  always_comb begin
    sel_evict_word = '0;
    for (int w = 0; w < WAYS; w++)
      if (way == WB'(w)) sel_evict_word = data[w][{set, evict_idx}];
  end

  always_comb begin
    mem_req   = 1'b0;
    mem_addr  = addr;
    mem_be    = 4'b0000;
    mem_wdata = 32'b0;
    if (req && !in_range) begin                  // outside the memory: straight through
      mem_req   = 1'b1;
      mem_be    = be;
      mem_wdata = wdata;
    end else if (need_evict) begin               // write back a dirty word of the old line
      mem_req   = 1'b1;
      mem_addr  = {sel_tag, set, evict_idx};
      mem_be    = 4'b1111;
      mem_wdata = sel_evict_word;
    end else if (need_fetch) begin               // read the word
      mem_req   = 1'b1;
    end
  end

  logic [31:0] word;                             // the word as the cache holds it, or as the memory delivers it
  assign word  = present ? sel_word : mem_rdata;
  assign rdata = word;

  always_comb begin
    if (!req)                           ready = 1'b0;
    else if (!in_range)                 ready = mem_ready;
    else if (need_evict)                ready = 1'b0;
    else if (present || alloc_store)    ready = 1'b1;
    else                                ready = mem_ready;      // a fetch
  end

  // The word as it will be after a store, byte lanes merged
  logic [31:0] merged;
  assign merged = {be[3] ? wdata[31:24] : word[31:24],
                   be[2] ? wdata[23:16] : word[23:16],
                   be[1] ? wdata[15:8]  : word[15:8],
                   be[0] ? wdata[7:0]   : word[7:0]};

  logic        waiting_q;                        // the previous cycle was a fetch that had not completed
  logic [31:2] waddr_q;
  assign miss_start = need_fetch && !(waiting_q && waddr_q == addr);
  assign wb_done    = need_evict && mem_ready;

  // A completed access (a hit, an allocation or a fetch) makes its way the most recently used
  logic touch;
  assign touch = cached && !need_evict && ready;

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int w = 0; w < WAYS; w++)
        for (int i = 0; i < SETS; i++) begin
          wvalid_q[w][i] <= '0;
          dirty_q[w][i]  <= '0;
          rank_q[w][i]   <= WB'(w);
        end
      waiting_q <= 1'b0;
    end else begin
      waiting_q <= need_fetch && !mem_ready;
      waddr_q   <= addr;
      for (int w = 0; w < WAYS; w++) begin
        if (way == WB'(w)) begin
          if (need_evict) begin
            if (mem_ready) dirty_q[w][set][evict_idx] <= 1'b0;
          end else if (present) begin
            if (is_store) begin
              data[w][{set, off}]  <= merged;
              dirty_q[w][set][off] <= 1'b1; // store hit: the word is now newer than the memory
            end
          end else if (alloc_store) begin
            data[w][{set, off}] <= merged;
            tag_q[w][set]       <= tag;
            if (any_hit) begin
              wvalid_q[w][set][off] <= 1'b1;
              dirty_q[w][set][off]  <= 1'b1;
            end else begin
              wvalid_q[w][set] <= LINE_WORDS'(1) << off; // takeover (alloc)
              dirty_q[w][set]  <= LINE_WORDS'(1) << off;
            end
          end else if (need_fetch && mem_ready) begin
            data[w][{set, off}] <= is_store ? merged : mem_rdata;
            tag_q[w][set]       <= tag;
            if (any_hit) begin
              wvalid_q[w][set][off] <= 1'b1;
              if (is_store) dirty_q[w][set][off] <= 1'b1;
            end else begin
              wvalid_q[w][set] <= LINE_WORDS'(1) << off; // takeover (fetch)
              dirty_q[w][set]  <= is_store ? (LINE_WORDS'(1) << off) : '0;
            end
          end
        end
      end
      if (touch) begin
        for (int w = 0; w < WAYS; w++) begin
          if (way == WB'(w))                  rank_q[w][set] <= '0;
          else if (rank_q[w][set] < sel_rank) rank_q[w][set] <= rank_q[w][set] + WB'(1);
        end
      end
    end
  end

endmodule
