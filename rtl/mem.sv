module mem #(
  parameter int          WORDS    = 16384,         // size in 32-bit words (power of two): 64 KiB
  parameter logic [31:0] BASE     = 32'h8000_0000, // byte address of the first word
  parameter int          LATENCY  = 0,             // extra cycles per access, for both ports unless set below
  parameter int          ILATENCY = LATENCY,       // extra cycles per instruction fetch (0: ready in the same cycle)
  parameter int          DLATENCY = LATENCY,       // extra cycles per data access (0: ready in the same cycle)
  parameter int          IBURST   = ILATENCY       // extra cycles of a fetch that continues a burst (at most ILATENCY)
) (
  input  logic        clk,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic        rst,         // only used when a latency is not 0
  /* verilator lint_on UNUSEDSIGNAL */

  // Instruction port: read only. Word address (byte address >> 2), presented every cycle.
  // iready: irdata is valid. With ILATENCY > 0 it goes high once the same address has been presented for ILATENCY
  // cycles, and stays high while the address stays the same.
  // iseq: this word continues the burst of the previous word. If the previous cycle delivered a word (iready) and the
  // address is the next one, the word costs IBURST extra cycles instead of ILATENCY. The latency of a word is fixed when
  // it starts.
  input  logic [31:2] iaddr,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic        iseq,        // only used when ILATENCY > 0
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [31:0] irdata,
  output logic        iready,

  // Data port: combinational read, synchronous write with byte enables.
  // dreq must be held (with the same address, byte enables and data) until dready. The access completes in the
  // cycle in which dready is high: the read data is valid then, and a write happens at the end of that cycle.
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic        dreq,        // only used when DLATENCY > 0
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [31:2] daddr,
  input  logic [3:0]  dbe,         // one bit per byte lane; 0 means no write
  input  logic [31:0] dwdata,
  output logic [31:0] drdata,
  output logic        dready
);

  localparam int AW = $clog2(WORDS);   // index width: 14 bits for 16384 words

  logic [31:0] words [WORDS];

  // Word offset from the base. Valid only if all bits above the index are zero,
  // which also rejects addresses below the base (they wrap to huge offsets).
  logic [31:2] ioff, doff;
  assign ioff = iaddr - BASE[31:2];
  assign doff = daddr - BASE[31:2];

  logic i_ok, d_ok;
  assign i_ok = (ioff[31:AW+2] == '0);
  assign d_ok = (doff[31:AW+2] == '0);

  assign irdata = i_ok ? words[ioff[AW+1:2]] : 32'b0;
  assign drdata = d_ok ? words[doff[AW+1:2]] : 32'b0;

  // ---- Instruction port timing ----
  if (ILATENCY == 0) begin : g_inowait
    assign iready = 1'b1;
  end else begin : g_iwait
    localparam int MAXL = (IBURST > ILATENCY) ? IBURST : ILATENCY;
    localparam int CW   = $clog2(MAXL + 1);

    logic [31:2]   ilast;                 // the address presented in the previous cycle
    logic          ivalid_q, iready_q;    // a previous cycle exists, and it delivered a word
    logic [CW-1:0] icnt, ilat_q, i_eff, i_lat;
    logic          i_same, i_seq;

    assign i_same = ivalid_q && (iaddr == ilast);
    // A new address continues the burst if the requester asks for it, the previous word was delivered, and it is the next word
    assign i_seq  = iseq && iready_q && (iaddr == ilast + 30'd1);
    assign i_lat  = i_same ? ilat_q : (i_seq ? CW'(IBURST) : CW'(ILATENCY));
    assign i_eff  = i_same ? icnt : '0;   // cycles this address has been presented (saturating at its latency)
    assign iready = (i_eff == i_lat);

    always_ff @(posedge clk) begin
      if (rst) begin
        ivalid_q <= 1'b0;
        iready_q <= 1'b0;
      end else begin
        ivalid_q <= 1'b1;
        iready_q <= iready;
        ilast    <= iaddr;
        ilat_q   <= i_lat;
        icnt     <= iready ? i_eff : i_eff + CW'(1);
      end
    end
  end

  // ---- Data port timing ----
  if (DLATENCY == 0) begin : g_dnowait
    assign dready = 1'b1;
  end else begin : g_dwait
    localparam int CW = $clog2(DLATENCY + 1);

    // Counted from the cycle dreq rises, or from the cycle after the previous access completed
    logic          dbusy_q;
    logic [CW-1:0] dcnt, d_eff;

    assign d_eff  = (dreq && dbusy_q) ? dcnt : '0;
    assign dready = dreq && (d_eff == CW'(DLATENCY));

    always_ff @(posedge clk) begin
      if (rst) begin
        dbusy_q <= 1'b0;
      end else begin
        dbusy_q <= dreq && !dready;
        dcnt    <= d_eff + CW'(1);
      end
    end
  end

  // Each byte lane is written only if its enable bit is set, and only when the access completes.
  always_ff @(posedge clk) begin
    if (d_ok && dready) begin
      if (dbe[0]) words[doff[AW+1:2]][7:0]   <= dwdata[7:0];
      if (dbe[1]) words[doff[AW+1:2]][15:8]  <= dwdata[15:8];
      if (dbe[2]) words[doff[AW+1:2]][23:16] <= dwdata[23:16];
      if (dbe[3]) words[doff[AW+1:2]][31:24] <= dwdata[31:24];
    end
  end

  // Start from all zeros, then load the program if +hex=<file> was given.
  string hexfile;
  initial begin
    for (int i = 0; i < WORDS; i++) words[i] = 32'b0;
    if ($value$plusargs("hex=%s", hexfile)) $readmemh(hexfile, words);
  end

endmodule
