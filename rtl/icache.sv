// Direct-mapped instruction cache between the core's fetch port and the memory's instruction port.
//
// Core side: the address is presented every cycle. A hit is ready in the same cycle (the data comes straight from the
// arrays). There are two fill policies:
//
//   WORD_FILL = 0: a miss fills the whole line from memory, one word at a time, starting with the first word of the line;
//     the core sees ready = 0 until the line is complete, then a hit. With a memory latency of L extra cycles per word, a
//     miss takes (words per line) x (L + 1) cycles. A fill belongs to the line it started for: if the core moves to another
//     line meanwhile, the fill is abandoned and starts again from the first word when that line is needed. A set that is
//     only partly filled is invalid, so it can never hit with a mix of two lines.
//
//   WORD_FILL = 1: a miss fetches only the word that was asked for. The word goes to the core in the cycle in which it
//     arrives and is stored at the same time, so a miss costs L extra cycles, exactly what an access without a cache
//     costs, and a hit costs nothing. One valid bit per word; a miss in another line of the same set replaces the tag and
//     clears the other words.
//
// There is no coherence with stores and no fence.i: programs must not modify their own code.
module icache #(
  parameter int SETS_LOG2 = 6,     // log2 of the number of sets (at least 1)
  parameter int LINE_LOG2 = 2,     // log2 of the words per line (at least 1)
  parameter int WORD_FILL = 0      // 0: a miss fills the whole line; 1: a miss fetches only the word asked for
) (
  input  logic        clk,
  input  logic        rst,

  // Core side (word address, presented every cycle)
  input  logic [31:2] addr,
  output logic [31:0] rdata,       // valid when ready
  output logic        ready,

  // Memory side: the memory's instruction port (sticky: ready once the address has been presented for its latency)
  output logic [31:2] mem_addr,
  output logic        mem_seq,     // this word continues the burst of the previous one (whole-line fill, words 1 and up)
  input  logic [31:0] mem_rdata,
  input  logic        mem_ready,

  output logic        miss_start   // a miss starts in this cycle (a line fill, or a word miss with WORD_FILL = 1)
);

  localparam int SETS       = 1 << SETS_LOG2;
  localparam int LINE_WORDS = 1 << LINE_LOG2;
  localparam int TAG_BITS   = 30 - SETS_LOG2 - LINE_LOG2;

  logic [31:0]         data  [SETS * LINE_WORDS];
  logic [TAG_BITS-1:0] tag_q [SETS];

  // Fields of the address
  logic [LINE_LOG2-1:0] off;
  logic [SETS_LOG2-1:0] set;
  logic [TAG_BITS-1:0]  tag;

  assign off = addr[LINE_LOG2+1:2];
  assign set = addr[LINE_LOG2+SETS_LOG2+1:LINE_LOG2+2];
  assign tag = addr[31:LINE_LOG2+SETS_LOG2+2];

  if (WORD_FILL == 0) begin : g_line
    localparam int LINE_BITS = 30 - LINE_LOG2;            // bits of a line address

    logic [LINE_BITS-1:0] line;
    logic                 valid_q [SETS];

    // Fill state: which line is being filled and which word comes next
    logic                 filling_q;
    logic [LINE_BITS-1:0] fline_q;
    logic [LINE_LOG2-1:0] fidx_q;
    logic                 hit;
    logic                 cont;      // the fill in progress is for the line the core asks for
    logic [LINE_LOG2-1:0] idx;       // the word to fetch from memory now
    logic                 last;

    assign line       = addr[31:LINE_LOG2+2];
    assign hit        = valid_q[set] && (tag_q[set] == tag);
    assign ready      = hit;
    assign rdata      = data[{set, off}];
    assign cont       = filling_q && (fline_q == line);
    assign idx        = cont ? fidx_q : '0;
    assign last       = &idx;
    assign mem_addr   = {line, idx};
    assign mem_seq    = cont && (idx != '0);
    assign miss_start = !rst && !hit && !cont;

    always_ff @(posedge clk) begin
      if (rst) begin
        for (int i = 0; i < SETS; i++) valid_q[i] <= 1'b0;
        filling_q <= 1'b0;
      end else if (hit) begin
        // the core is on a line that is present: any fill in progress is abandoned
        filling_q <= 1'b0;
      end else if (mem_ready) begin
        data[{set, idx}] <= mem_rdata;
        if (last) begin
          tag_q[set]   <= tag;
          valid_q[set] <= 1'b1;
          filling_q    <= 1'b0;
        end else begin
          valid_q[set] <= 1'b0;          // the set holds a mix of two lines until the fill is complete
          filling_q    <= 1'b1;
          fline_q      <= line;
          fidx_q       <= idx + LINE_LOG2'(1);
        end
      end else begin
        filling_q <= 1'b1;               // waiting for the word: remember which line is being filled
        fline_q   <= line;
        fidx_q    <= idx;
      end
    end
  end else begin : g_word
    logic [LINE_WORDS-1:0] wvalid_q [SETS];   // which words of the set's line are present
    logic                  waiting_q;         // the previous cycle was a miss that had not completed
    logic [31:2]           waddr_q;           // the address it was waiting for
    logic                  hit;

    assign hit        = wvalid_q[set][off] && (tag_q[set] == tag);
    assign ready      = hit || mem_ready;                 // a miss passes the word on in the cycle it arrives
    assign rdata      = hit ? data[{set, off}] : mem_rdata;
    assign mem_addr   = addr;
    assign mem_seq    = 1'b0;
    assign miss_start = !rst && !hit && !(waiting_q && waddr_q == addr);

    always_ff @(posedge clk) begin
      if (rst) begin
        for (int i = 0; i < SETS; i++) wvalid_q[i] <= '0;
        waiting_q <= 1'b0;
      end else begin
        waiting_q <= !hit && !mem_ready;
        waddr_q   <= addr;
        if (!hit && mem_ready) begin
          data[{set, off}] <= mem_rdata;
          tag_q[set]       <= tag;
          if (tag_q[set] == tag) wvalid_q[set][off] <= 1'b1;               // the same line: one more word
          else                   wvalid_q[set]      <= LINE_WORDS'(1) << off;   // another line: only this word
        end
      end
    end
  end

endmodule
