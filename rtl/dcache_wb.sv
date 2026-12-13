// Direct-mapped data cache, write-back with write-allocate, between the core's data port and the memory's data port.
// One valid bit and one dirty bit per word, one tag per set. The only state is in the arrays, so an abandoned request
// leaves a consistent cache.
//   - hit (any access): ready at once, no memory access; a store hit also sets the word's dirty bit;
//   - a request that finds another line in its set with dirty words first writes them back, one word per memory write,
//     lowest index first; each completed write clears the word's dirty bit; a request is not ready meanwhile;
//   - then a full-word store (be = 1111) allocates without fetching the word and is ready at once;
//     a load or a partial store fetches the word from memory (a load gets it in the cycle it arrives; a partial store
//     merges it with its bytes), and the word becomes valid (and dirty, for a store); the tag is taken over, and the
//     set's other words are invalidated;
//   - an address outside the memory is never cached: the request goes straight to the memory.
// The core holds a request (same address, byte enables and data) until ready.
module dcache_wb #(
  parameter int SETS_LOG2 = 6,     // log2 of the number of sets (at least 1)
  parameter int LINE_LOG2 = 2,     // log2 of the words per line (at least 1)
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

  logic [31:0]           data     [SETS * LINE_WORDS];
  logic [TAG_BITS-1:0]   tag_q    [SETS];
  logic [LINE_WORDS-1:0] wvalid_q [SETS];      // which words of the set's line are present
  logic [LINE_WORDS-1:0] dirty_q  [SETS];      // which of them are newer than the memory (dirty implies valid)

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

  logic is_store, cached, tag_match, present, full_store;
  assign is_store   = req && (be != 4'b0000);
  assign cached     = req && in_range;
  assign tag_match  = (tag_q[set] == tag);
  assign present    = in_range && wvalid_q[set][off] && tag_match;
  assign full_store = is_store && (be == 4'b1111);

  logic [LINE_WORDS-1:0] dirty_set;
  assign dirty_set = dirty_q[set];

  logic need_evict, need_fetch, alloc_store;
  assign need_evict  = cached && !tag_match && (dirty_set != '0);
  assign need_fetch  = cached && !need_evict && !present && !full_store;
  assign alloc_store = cached && !need_evict && !present && full_store;

  // The dirty word to write back first: the lowest index
  logic [LINE_LOG2-1:0] evict_idx;
  always_comb begin
    evict_idx = '0;
    for (int i = LINE_WORDS - 1; i >= 0; i--)
      if (dirty_set[i]) evict_idx = LINE_LOG2'(i);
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
      mem_addr  = {tag_q[set], set, evict_idx};
      mem_be    = 4'b1111;
      mem_wdata = data[{set, evict_idx}];
    end else if (need_fetch) begin               // read the word
      mem_req   = 1'b1;
    end
  end

  logic [31:0] word;                             // the word as the cache holds it, or as the memory delivers it
  assign word  = present ? data[{set, off}] : mem_rdata;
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

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < SETS; i++) begin
        wvalid_q[i] <= '0;
        dirty_q[i]  <= '0;
      end
      waiting_q <= 1'b0;
    end else begin
      waiting_q <= need_fetch && !mem_ready;
      waddr_q   <= addr;
      if (need_evict) begin
        if (mem_ready) dirty_q[set][evict_idx] <= 1'b0;
      end else if (present) begin
        if (is_store) begin
          data[{set, off}]  <= merged;
          dirty_q[set][off] <= 1'b1; // store hit: the word is now newer than the memory
        end
      end else if (alloc_store) begin
        data[{set, off}] <= merged;
        tag_q[set]       <= tag;
        if (tag_match) begin
          wvalid_q[set][off] <= 1'b1;
          dirty_q[set][off]  <= 1'b1;
        end else begin
          wvalid_q[set] <= LINE_WORDS'(1) << off; // takeover (alloc)
          dirty_q[set]  <= LINE_WORDS'(1) << off;
        end
      end else if (need_fetch && mem_ready) begin
        data[{set, off}] <= is_store ? merged : mem_rdata;
        tag_q[set]       <= tag;
        if (tag_match) begin
          wvalid_q[set][off] <= 1'b1;
          if (is_store) dirty_q[set][off] <= 1'b1;
        end else begin
          wvalid_q[set] <= LINE_WORDS'(1) << off; // takeover (fetch)
          dirty_q[set]  <= is_store ? (LINE_WORDS'(1) << off) : '0;
        end
      end
    end
  end

endmodule
