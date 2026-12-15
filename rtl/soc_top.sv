module soc_top #(
  parameter int PIPELINED = 0,         // 0: single-cycle core, 1: 5-stage pipeline
  // Settings of the pipeline (ignored by the single-cycle core)
  /* verilator lint_off UNUSEDPARAM */
  parameter int BP_ENABLE         = 1,
  parameter int BP_INDEX_BITS     = 10,
  parameter int BP_HIST_BITS      = 10,
  parameter int BTB_INDEX_BITS    = 6,
  parameter int RAS_ENABLE        = 1,
  parameter int RAS_DEPTH_LOG2    = 3,
  parameter int MUL_BITS          = 4,
  parameter int DIV_BITS          = 2,
  parameter int IMEM_LATENCY      = 0,  // extra cycles per instruction fetch
  parameter int IMEM_BURST        = IMEM_LATENCY,  // extra cycles of a fetch that continues a burst (at most IMEM_LATENCY)
  parameter int DMEM_LATENCY      = 0,  // extra cycles per data access
  parameter int ICACHE_ENABLE     = 0,  // 1: instruction cache between the core and the memory
  parameter int ICACHE_SETS_LOG2  = 6,
  parameter int ICACHE_LINE_LOG2  = 2,
  parameter int ICACHE_WORD_FILL  = 0,  // 0: a miss fills the whole line, 1: only the word asked for
  parameter int DCACHE_ENABLE     = 0,  // 1: data cache between the core and the memory
  parameter int DCACHE_SETS_LOG2  = 6,
  parameter int DCACHE_LINE_LOG2  = 2,
  parameter int DCACHE_WRITE_BACK = 0,  // 0: write-through, no write-allocate; 1: write-back, write-allocate
  parameter int DCACHE_WAYS       = 1   // associativity of the write-back cache (1, 2 or 4)
  /* verilator lint_on UNUSEDPARAM */
) (
  input  logic        clk,
  input  logic        rst,

  // Retirement trace and trap, passed straight through from the core
  output logic        ret_valid,
  output logic [31:0] ret_pc,
  output logic [31:0] ret_inst,
  output logic [4:0]  ret_rd,
  output logic [31:0] ret_rd_data,
  output logic        ret_mem_re,
  output logic        ret_mem_we,
  output logic [31:0] ret_mem_addr,
  output logic [31:0] ret_mem_data,
  output logic        trap,
  output logic        perf_stall,
  output logic        perf_flush,
  output logic        perf_mdstall,
  output logic        perf_bubble,         // the write-back slot is a bubble, and why (see core_pipe)
  output logic [2:0]  perf_cause,
  output logic        perf_fetch,          // an instruction fetch is accepted into IF/ID (pipeline only)
  output logic        perf_imiss,          // an instruction-cache line fill starts
  output logic        perf_dmiss,          // a data-cache memory read starts
  output logic        perf_dwb             // a dirty word is written back by the write-back data cache
);

  // Memory starts here, and so does the PC after reset (Spike's default layout)
  localparam logic [31:0] BASE = 32'h8000_0000;
  localparam int MEM_WORDS = 16384;        // 64 KiB: the memory's size, also the data cache's cacheable range
  // The single-cycle core cannot wait for memory, so it always runs with latency 0 and without caches
  localparam int ILAT = (PIPELINED != 0) ? IMEM_LATENCY : 0;
  localparam int DLAT = (PIPELINED != 0) ? DMEM_LATENCY : 0;
  localparam int IBU  = (PIPELINED != 0) ? IMEM_BURST : 0;
  localparam bit CACHED  = (PIPELINED != 0) && (ICACHE_ENABLE != 0);
  localparam bit DCACHED = (PIPELINED != 0) && (DCACHE_ENABLE != 0);

  logic [31:2] imem_addr, dmem_addr;       // what the core asks for
  logic [31:0] imem_rdata, dmem_wdata, dmem_rdata;
  logic [3:0]  dmem_be;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        imem_ready, dmem_ready;     // unused by the single-cycle core
  /* verilator lint_on UNUSEDSIGNAL */
  logic        dmem_req;
  logic [31:2] mem_iaddr;                  // what reaches the memory's instruction port
  logic [31:0] mem_irdata;
  logic        mem_iready;
  logic        mem_iseq;                   // the fetch continues a burst
  logic        mem_dreq;                   // what reaches the memory's data port
  logic [31:2] mem_daddr;
  logic [3:0]  mem_dbe;
  logic [31:0] mem_dwdata, mem_drdata;
  logic        mem_dready;

  if (PIPELINED != 0) begin : g_pipe
    core_pipe #(
      .RESET_PC(BASE), .BP_ENABLE(BP_ENABLE), .BP_INDEX_BITS(BP_INDEX_BITS),
      .BP_HIST_BITS(BP_HIST_BITS), .BTB_INDEX_BITS(BTB_INDEX_BITS),
      .RAS_ENABLE(RAS_ENABLE), .RAS_DEPTH_LOG2(RAS_DEPTH_LOG2),
      .MUL_BITS(MUL_BITS), .DIV_BITS(DIV_BITS)
    ) u_core (
      .clk(clk), .rst(rst),
      .imem_addr(imem_addr), .imem_rdata(imem_rdata), .imem_ready(imem_ready),
      .dmem_req(dmem_req), .dmem_addr(dmem_addr), .dmem_be(dmem_be),
      .dmem_wdata(dmem_wdata), .dmem_rdata(dmem_rdata), .dmem_ready(dmem_ready),
      .ret_valid(ret_valid), .ret_pc(ret_pc), .ret_inst(ret_inst),
      .ret_rd(ret_rd), .ret_rd_data(ret_rd_data),
      .ret_mem_re(ret_mem_re), .ret_mem_we(ret_mem_we),
      .ret_mem_addr(ret_mem_addr), .ret_mem_data(ret_mem_data),
      .trap(trap),
      .perf_stall(perf_stall), .perf_flush(perf_flush), .perf_mdstall(perf_mdstall),
      .perf_bubble(perf_bubble), .perf_cause(perf_cause), .perf_fetch(perf_fetch)
    );
  end else begin : g_single
    core #(.RESET_PC(BASE)) u_core (
      .clk(clk), .rst(rst),
      .imem_addr(imem_addr), .imem_rdata(imem_rdata),
      .dmem_addr(dmem_addr), .dmem_be(dmem_be),
      .dmem_wdata(dmem_wdata), .dmem_rdata(dmem_rdata),
      .ret_valid(ret_valid), .ret_pc(ret_pc), .ret_inst(ret_inst),
      .ret_rd(ret_rd), .ret_rd_data(ret_rd_data),
      .ret_mem_re(ret_mem_re), .ret_mem_we(ret_mem_we),
      .ret_mem_addr(ret_mem_addr), .ret_mem_data(ret_mem_data),
      .trap(trap),
      .perf_stall(perf_stall), .perf_flush(perf_flush), .perf_mdstall(perf_mdstall)
    );
    assign dmem_req    = 1'b0;           // the single-cycle core never waits
    assign perf_bubble = 1'b0;           // and retires an instruction every cycle
    assign perf_cause  = 3'd0;
    assign perf_fetch  = 1'b0;
  end

  // The instruction side: straight to the memory, or through the cache
  if (CACHED) begin : g_icache
    icache #(.SETS_LOG2(ICACHE_SETS_LOG2), .LINE_LOG2(ICACHE_LINE_LOG2), .WORD_FILL(ICACHE_WORD_FILL)) u_icache (
      .clk(clk), .rst(rst),
      .addr(imem_addr), .rdata(imem_rdata), .ready(imem_ready),
      .mem_addr(mem_iaddr), .mem_seq(mem_iseq), .mem_rdata(mem_irdata), .mem_ready(mem_iready),
      .miss_start(perf_imiss)
    );
  end else begin : g_nocache
    assign mem_iaddr  = imem_addr;
    assign mem_iseq   = 1'b0;
    assign imem_rdata = mem_irdata;
    assign imem_ready = mem_iready;
    assign perf_imiss = 1'b0;
  end

  // The data side: straight to the memory, or through a write-through or a write-back cache
  if (DCACHED) begin : g_dcache
    if (DCACHE_WRITE_BACK != 0) begin : g_wb
      dcache_wb #(.SETS_LOG2(DCACHE_SETS_LOG2), .LINE_LOG2(DCACHE_LINE_LOG2), .WAYS(DCACHE_WAYS), .BASE(BASE),
                  .WORDS(MEM_WORDS)) u_dcache (
        .clk(clk), .rst(rst),
        .req(dmem_req), .addr(dmem_addr), .be(dmem_be), .wdata(dmem_wdata), .rdata(dmem_rdata), .ready(dmem_ready),
        .mem_req(mem_dreq), .mem_addr(mem_daddr), .mem_be(mem_dbe), .mem_wdata(mem_dwdata),
        .mem_rdata(mem_drdata), .mem_ready(mem_dready),
        .miss_start(perf_dmiss), .wb_done(perf_dwb)
      );
    end else begin : g_wt
      dcache #(.SETS_LOG2(DCACHE_SETS_LOG2), .LINE_LOG2(DCACHE_LINE_LOG2), .BASE(BASE), .WORDS(MEM_WORDS)) u_dcache (
        .clk(clk), .rst(rst),
        .req(dmem_req), .addr(dmem_addr), .be(dmem_be), .wdata(dmem_wdata), .rdata(dmem_rdata), .ready(dmem_ready),
        .mem_req(mem_dreq), .mem_addr(mem_daddr), .mem_be(mem_dbe), .mem_wdata(mem_dwdata),
        .mem_rdata(mem_drdata), .mem_ready(mem_dready),
        .miss_start(perf_dmiss)
      );
      assign perf_dwb = 1'b0;
    end
  end else begin : g_nodcache
    assign mem_dreq   = dmem_req;
    assign mem_daddr  = dmem_addr;
    assign mem_dbe    = dmem_be;
    assign mem_dwdata = dmem_wdata;
    assign dmem_rdata = mem_drdata;
    assign dmem_ready = mem_dready;
    assign perf_dmiss = 1'b0;
    assign perf_dwb   = 1'b0;
  end

  mem #(.BASE(BASE), .WORDS(MEM_WORDS), .ILATENCY(ILAT), .DLATENCY(DLAT), .IBURST(IBU)) u_mem (
    .clk(clk), .rst(rst),
    .iaddr(mem_iaddr), .iseq(mem_iseq), .irdata(mem_irdata), .iready(mem_iready),
    .dreq(mem_dreq), .daddr(mem_daddr), .dbe(mem_dbe), .dwdata(mem_dwdata), .drdata(mem_drdata),
    .dready(mem_dready)
  );

endmodule
