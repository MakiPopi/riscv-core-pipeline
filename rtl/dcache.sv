// Direct-mapped data cache between the core's data port and the memory's data port.
// Write-through, no write-allocate, one valid bit per word:
//   - a store (nonzero byte enable) always goes to memory and completes with it; if the word is in the cache, the cached
//     copy is updated at the same edge (byte lanes merged); a store to an absent word does not allocate;
//   - a load hit is ready at once and does not touch the memory;
//   - a load miss fetches only its word from memory and passes it to the core in the cycle it arrives; the word is stored
//     in the same edge (a miss in another line of the same set replaces the tag and clears the other words).
// Memory is always current, so the cache never holds dirty data. The core holds a request (same address, byte enables
// and data) until ready.
module dcache #(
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

  output logic        miss_start   // a load miss starts in this cycle
);

  localparam int SETS       = 1 << SETS_LOG2;
  localparam int LINE_WORDS = 1 << LINE_LOG2;
  localparam int TAG_BITS   = 30 - SETS_LOG2 - LINE_LOG2;

  logic [31:0]           data     [SETS * LINE_WORDS];
  logic [TAG_BITS-1:0]   tag_q    [SETS];
  logic [LINE_WORDS-1:0] wvalid_q [SETS];      // which words of the set's line are present

  logic [LINE_LOG2-1:0] off;
  logic [SETS_LOG2-1:0] set;
  logic [TAG_BITS-1:0]  tag;

  assign off = addr[LINE_LOG2+1:2];
  assign set = addr[LINE_LOG2+SETS_LOG2+1:LINE_LOG2+2];
  assign tag = addr[31:LINE_LOG2+SETS_LOG2+2];

  logic is_store, is_load, hit;
  assign is_store = req && (be != 4'b0000);
  assign is_load  = req && (be == 4'b0000);
  // Only addresses inside the memory are cached. The memory ignores stores outside it and reads zero there, so a cached
  // copy updated by such a store would disagree with the memory (the way an uncacheable region works in a real system).
  localparam int AW = $clog2(WORDS);
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:2] moff;               // only the bits above the memory's index are used here
  /* verilator lint_on UNUSEDSIGNAL */
  logic        in_range;
  assign moff     = addr - BASE[31:2];
  assign in_range = (moff[31:AW+2] == '0);

  assign hit      = in_range && wvalid_q[set][off] && (tag_q[set] == tag);

  // A store always goes to memory; a load only when it misses
  assign mem_req   = is_store || (is_load && !hit);
  assign mem_addr  = addr;
  assign mem_be    = be;
  assign mem_wdata = wdata;

  // A store completes with the memory; a load hit is ready at once; a load miss passes the word on as it arrives
  assign ready = (is_store || !hit) ? mem_ready : 1'b1;
  assign rdata = hit ? data[{set, off}] : mem_rdata;

  // The word as it will be after a store, byte lanes merged
  logic [31:0] merged;
  assign merged = {be[3] ? wdata[31:24] : data[{set, off}][31:24],
                   be[2] ? wdata[23:16] : data[{set, off}][23:16],
                   be[1] ? wdata[15:8]  : data[{set, off}][15:8],
                   be[0] ? wdata[7:0]   : data[{set, off}][7:0]};

  logic        waiting_q;       // the previous cycle was a load miss that had not completed
  logic [31:2] waddr_q;
  assign miss_start = is_load && !hit && !(waiting_q && waddr_q == addr);

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < SETS; i++) wvalid_q[i] <= '0;
      waiting_q <= 1'b0;
    end else begin
      waiting_q <= is_load && !hit && !mem_ready;
      waddr_q   <= addr;
      if (is_store) begin
        if (hit && mem_ready) data[{set, off}] <= merged;     // write-through: keep a present word current
      end else if (is_load && !hit && mem_ready && in_range) begin
        data[{set, off}] <= mem_rdata;                        // a load miss allocates (a store never does)
        tag_q[set]       <= tag;
        if (tag_q[set] == tag) wvalid_q[set][off] <= 1'b1;                   // the same line: one more word
        else                   wvalid_q[set]      <= LINE_WORDS'(1) << off;  // another line: only this word
      end
    end
  end

endmodule
