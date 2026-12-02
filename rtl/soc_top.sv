module soc_top #(
  parameter int PIPELINED = 0,         // 0: single-cycle core, 1: 5-stage pipeline
  // Settings of the pipeline (ignored by the single-cycle core)
  /* verilator lint_off UNUSEDPARAM */
  parameter int BP_ENABLE      = 1,
  parameter int BP_INDEX_BITS  = 10,
  parameter int BP_HIST_BITS   = 10,
  parameter int BTB_INDEX_BITS = 6,
  parameter int RAS_ENABLE     = 1,
  parameter int RAS_DEPTH_LOG2 = 3,
  parameter int MUL_BITS       = 4,
  parameter int DIV_BITS       = 2,
  parameter int IMEM_LATENCY   = 0,    // extra cycles per instruction fetch
  parameter int DMEM_LATENCY   = 0     // extra cycles per data access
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
  output logic [2:0]  perf_cause
);

  // Memory starts here, and so does the PC after reset (Spike's default layout)
  localparam logic [31:0] BASE = 32'h8000_0000;
  // The single-cycle core cannot wait for memory, so it always runs with latency 0
  localparam int ILAT = (PIPELINED != 0) ? IMEM_LATENCY : 0;
  localparam int DLAT = (PIPELINED != 0) ? DMEM_LATENCY : 0;

  logic [31:2] imem_addr, dmem_addr;
  logic [31:0] imem_rdata, dmem_wdata, dmem_rdata;
  logic [3:0]  dmem_be;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        imem_ready, dmem_ready;     // unused by the single-cycle core
  /* verilator lint_on UNUSEDSIGNAL */
  logic        dmem_req;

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
      .perf_bubble(perf_bubble), .perf_cause(perf_cause)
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
  end

  mem #(.BASE(BASE), .ILATENCY(ILAT), .DLATENCY(DLAT)) u_mem (
    .clk(clk), .rst(rst),
    .iaddr(imem_addr), .irdata(imem_rdata), .iready(imem_ready),
    .dreq(dmem_req), .daddr(dmem_addr), .dbe(dmem_be), .dwdata(dmem_wdata), .drdata(dmem_rdata),
    .dready(dmem_ready)
  );

endmodule
