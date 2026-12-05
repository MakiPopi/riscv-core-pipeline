// 5-stage in-order pipeline: IF, ID, EX, MEM, WB. The ports are those of core.sv plus the memory handshakes
// (imem_ready, dmem_req, dmem_ready), which the single-cycle core does not have.
//
// Data hazards: EX takes operands from the older instructions in MEM and WB (forwarding), and an instruction that needs
// the result of the load right ahead of it waits one cycle in ID.
//
// Control hazards: with BP_ENABLE = 1, IF predicts branches, jal and jalr with a branch target buffer (BTB), a direction
// predictor (bimodal or gshare) and a return-address stack. The prediction travels with the instruction. EX works out
// the real next PC; if it differs from the predicted one, EX redirects the PC and flushes the two wrong-path
// instructions behind it (2 cycles). With BP_ENABLE = 0 nothing is predicted.
//
// Multiply/divide: an iterative unit; EX is held until the result is ready.
//
// Memory waits: IF waits until the instruction has arrived (a bubble enters IF/ID meanwhile). A load or store in MEM
// waits until its data is ready; meanwhile IF, ID, EX and MEM are frozen and WB receives bubbles. A frozen EX has no
// effects: no redirect, no training of the predictors, and the multiply/divide unit is frozen too.
module core_pipe
  import alu_pkg::*;
  import decode_pkg::*;
  import pipe_pkg::*;
#(
  parameter logic [31:0] RESET_PC       = 32'h8000_0000,
  parameter int          BP_ENABLE      = 1,    // 0: predict not taken
  parameter int          BP_INDEX_BITS  = 10,   // log2 of the number of direction counters
  parameter int          BP_HIST_BITS   = 10,   // global history bits: 0 = bimodal, BP_INDEX_BITS = gshare
  parameter int          BTB_INDEX_BITS = 6,    // log2 of the number of BTB entries
  parameter int          RAS_ENABLE     = 1,    // 1: predict returns and jalr targets (return-address stack)
  parameter int          RAS_DEPTH_LOG2 = 3,    // log2 of the number of return-stack entries
  parameter int          MUL_BITS       = 4,    // multiplier bits per cycle (must divide 32)
  parameter int          DIV_BITS       = 2,    // divider bits per cycle (must divide 32)
  localparam int         HW = (BP_HIST_BITS == 0) ? 1 : BP_HIST_BITS
) (
  input  logic        clk,
  input  logic        rst,            // synchronous, active high

  output logic [31:2] imem_addr,
  input  logic [31:0] imem_rdata,
  input  logic        imem_ready,     // imem_rdata is valid

  output logic        dmem_req,       // a load or store is in MEM; held until dmem_ready
  output logic [31:2] dmem_addr,
  output logic [3:0]  dmem_be,
  output logic [31:0] dmem_wdata,
  input  logic [31:0] dmem_rdata,
  input  logic        dmem_ready,

  output logic        ret_valid,
  output logic [31:0] ret_pc,
  output logic [31:0] ret_inst,
  output logic [4:0]  ret_rd,
  output logic [31:0] ret_rd_data,
  output logic        ret_mem_re,
  output logic        ret_mem_we,
  output logic [31:0] ret_mem_addr,
  output logic [31:0] ret_mem_data,

  output logic        trap,           // a trapping instruction reached write-back

  // Performance events, counted by the harness
  output logic        perf_stall,     // this cycle is a load-use stall
  output logic        perf_flush,     // a misprediction redirects the PC (2 cycles lost)
  output logic        perf_mdstall,   // this cycle EX is held by a multiply/divide

  // The slot in write-back holds a bubble this cycle, and the reason it was created
  output logic        perf_bubble,
  output logic [2:0]  perf_cause,

  // An instruction fetch is accepted into IF/ID in this cycle (the denominator of the cache miss rate)
  output logic        perf_fetch
);

  // ---- Pipeline registers ----
  logic [31:0] pc;
  if_id_t      if_id;
  id_ex_t      id_ex;
  ex_mem_t     ex_mem;
  mem_wb_t     mem_wb;

  // What IF predicted for the instruction in IF/ID and in ID/EX. Kept beside the structs because
  // the history width depends on the parameters.
  logic          ifid_pred_taken, idex_pred_taken;
  logic [31:2]   ifid_pred_target, idex_pred_target;
  logic [HW-1:0] ifid_bp_hist, idex_bp_hist;

  // Lost-cycle accounting: why each bubble in the pipeline was created. The cause travels with the bubble to
  // write-back, where it is counted; a slot that holds a valid instruction ignores it. A bubble that is killed
  // again (a flush of an empty slot) keeps its original cause.
  localparam logic [2:0] C_FILL = 3'd0, C_LOADUSE = 3'd1, C_FLUSH = 3'd2, C_MDHOLD = 3'd3,
                         C_IWAIT = 3'd4, C_DWAIT = 3'd5;
  logic [2:0]    c_ifid, c_idex, c_exmem, c_memwb;

  // Signals that cross stage boundaries
  logic          redirect;              // EX: the fetched path was wrong, restart from redirect_target
  logic [31:0]   redirect_target;
  logic          stall;                 // ID: load-use hazard, hold IF and ID for one cycle
  logic          ex_hold;               // EX: a multiply/divide is still working, hold everything behind it
  logic          mem_freeze;            // MEM: a load or store is waiting for memory, freeze IF to MEM
  logic          front_hold;            // IF and IF/ID keep their state this cycle
  logic          ex_leave;              // EX: the instruction in EX really leaves EX this cycle (effects happen now)
  logic          rf_we;                 // WB: register file write
  logic [31:0]   wb_data;
  logic [31:0]   fwd_rs1, fwd_rs2;      // EX: operands after forwarding
  logic          cmp_taken;             // EX: the branch condition holds
  logic [31:0]   actual_target;         // EX: where the instruction goes if it is taken
  logic [HW-1:0] fix_hist;              // EX: history to restore on a redirect
  logic          btb_upd_en;            // EX: train the BTB
  logic          btb_hit, btb_uncond, bp_taken;   // IF: lookup results
  logic [31:2]   btb_target;
  logic          btb_call, btb_ret;     // IF: the BTB entry is a call / a return
  logic [31:2]   ras_top;               // IF: predicted return address
  logic          ex_call, ex_ret;       // EX: the instruction is a call / a return
  // Returns are only predicted when the predictor itself is on
  localparam int RAS_ON = ((BP_ENABLE != 0) && (RAS_ENABLE != 0)) ? 1 : 0;
  logic [HW-1:0] bp_hist;

  // ===================== IF: fetch and predict =====================
  assign imem_addr = pc[31:2];

  // The BTB says "there is a branch or jump at this PC, and it goes to btb_target". For a conditional
  // branch the direction predictor decides whether to take it. A return takes its target from the stack.
  logic        pred_taken;
  logic [31:2] pred_target;
  logic [31:0] pred_next_pc;
  logic        fetch_accept;

  assign pred_target  = btb_ret ? ras_top : btb_target;
  assign pred_taken   = (BP_ENABLE != 0) && btb_hit && (btb_uncond || bp_taken);
  assign pred_next_pc = pred_taken ? {pred_target, 2'b00} : pc + 32'd4;
  assign front_hold   = stall || ex_hold || mem_freeze;
  // This fetch moves into IF/ID: the instruction has arrived, and it is not held or thrown away
  assign fetch_accept = !rst && !redirect && !front_hold && imem_ready;

  btb #(.INDEX_BITS(BTB_INDEX_BITS)) u_btb (
    .clk(clk), .rst(rst),
    .pc(pc[31:2]), .hit(btb_hit), .target(btb_target), .uncond(btb_uncond),
    .is_call(btb_call), .is_ret(btb_ret),
    .upd_en(btb_upd_en), .upd_pc(id_ex.pc[31:2]),
    .upd_target(actual_target[31:2]), .upd_uncond(id_ex.is_jal || id_ex.is_jalr),
    .upd_call(ex_call), .upd_ret(ex_ret)
  );

  // The history is shifted here, once per fetched conditional branch that the BTB knows about (with the
  // predicted outcome), and restored in EX on a redirect. Training happens in EX with the history that
  // the branch was predicted with.
  bpred #(.INDEX_BITS(BP_INDEX_BITS), .HIST_BITS(BP_HIST_BITS)) u_bpred (
    .clk(clk), .rst(rst),
    .pc(pc[31:2]), .taken(bp_taken), .hist(bp_hist),
    .spec_en(fetch_accept && btb_hit && !btb_uncond), .spec_taken(bp_taken),
    .fix_en(redirect), .fix_hist(fix_hist),
    .upd_en(ex_leave && id_ex.is_branch), .upd_pc(id_ex.pc[31:2]),
    .upd_hist(idex_bp_hist), .upd_taken(cmp_taken)
  );

  // Return-address stack: IF pushes and pops a speculative copy as it predicts; EX applies the calls and
  // returns that really execute to a committed copy, which replaces the speculative one on every redirect.
  ras #(.DEPTH_LOG2(RAS_DEPTH_LOG2)) u_ras (
    .clk(clk), .rst(rst),
    .top_addr(ras_top),
    .push((RAS_ON != 0) && fetch_accept && btb_hit && btb_call), .push_val(pc[31:2] + 30'd1),
    .pop((RAS_ON != 0) && fetch_accept && btb_hit && btb_ret),
    .c_push((RAS_ON != 0) && ex_leave && ex_call), .c_push_val(id_ex.pc[31:2] + 30'd1),
    .c_pop((RAS_ON != 0) && ex_leave && ex_ret),
    .restore(redirect)
  );

  // The PC only moves on when the instruction at it has arrived
  always_ff @(posedge clk) begin
    if (rst)                            pc <= RESET_PC;
    else if (redirect)                  pc <= redirect_target;
    else if (!front_hold && imem_ready) pc <= pred_next_pc;
  end

  always_ff @(posedge clk) begin
    if (rst || redirect) begin             // flush: whatever is being fetched now is wrong-path
      if_id            <= '0;
      ifid_pred_taken  <= 1'b0;
      ifid_pred_target <= '0;
      ifid_bp_hist     <= '0;
      c_ifid           <= rst ? C_FILL : imem_ready ? C_FLUSH : C_IWAIT;
    end else if (!front_hold) begin        // when held, IF/ID keeps its value and the PC holds
      if (!imem_ready) begin               // the instruction has not arrived yet: a bubble
        if_id            <= '0;
        ifid_pred_taken  <= 1'b0;
        ifid_pred_target <= '0;
        ifid_bp_hist     <= '0;
        c_ifid           <= C_IWAIT;   // not ready
      end else begin
        if_id            <= '{valid: 1'b1, pc: pc, inst: imem_rdata};
        ifid_pred_taken  <= pred_taken;
        ifid_pred_target <= pred_target;
        ifid_bp_hist     <= bp_hist;
        c_ifid           <= C_FILL;        // (valid: the cause is ignored)
      end
    end
  end

  // ===================== ID: decode and register read =====================
  logic [4:0]  d_rs1, d_rs2, d_rd;
  logic [2:0]  d_funct3;
  logic [31:0] d_imm;
  alu_op_e     d_alu_op;
  a_sel_e      d_a_sel;
  b_sel_e      d_b_sel;
  wb_sel_e     d_wb_sel;
  logic        d_reg_write, d_mem_read, d_mem_write;
  logic        d_is_branch, d_is_jal, d_is_jalr, d_uses_rs1, d_uses_rs2, d_illegal, d_is_muldiv;

  decoder u_decoder (
    .inst(if_id.inst),
    .rs1(d_rs1), .rs2(d_rs2), .rd(d_rd), .funct3(d_funct3), .imm(d_imm),
    .alu_op(d_alu_op), .a_sel(d_a_sel), .b_sel(d_b_sel),
    .reg_write(d_reg_write), .wb_sel(d_wb_sel),
    .mem_read(d_mem_read), .mem_write(d_mem_write),
    .is_branch(d_is_branch), .is_jal(d_is_jal), .is_jalr(d_is_jalr),
    .uses_rs1(d_uses_rs1), .uses_rs2(d_uses_rs2),
    .is_muldiv(d_is_muldiv),
    .illegal(d_illegal)
  );

  // The register file is written in WB and read here. BYPASS=1: a read of the register that WB writes in
  // the same cycle returns the new value (producer 3 instructions ahead).
  logic [31:0] rf_rdata1, rf_rdata2;

  regfile #(.BYPASS(1'b1)) u_regfile (
    .clk(clk), .we(rf_we), .waddr(mem_wb.rd), .wdata(wb_data),
    .raddr1(d_rs1), .raddr2(d_rs2), .rdata1(rf_rdata1), .rdata2(rf_rdata2)
  );

  // Load-use hazard: the instruction in EX is a load, and the instruction in ID needs its result.
  // The loaded data does not exist before the end of MEM, so ID waits one cycle: the PC and IF/ID are
  // held and a bubble enters EX. The load then reaches WB while the consumer is in EX, and forwarding
  // from WB delivers the data. (A stall and a redirect cannot happen together: the first needs a load
  // in EX, the second a branch or jump. While MEM is frozen nothing moves, so nothing is counted.)
  assign stall = !mem_freeze && if_id.valid && id_ex.valid && id_ex.mem_read && id_ex.rd != 5'd0 &&
                 ((d_uses_rs1 && d_rs1 == id_ex.rd) || (d_uses_rs2 && d_rs2 == id_ex.rd));

  id_ex_t id_next;

  always_comb begin
    id_next = '0;                          // an empty IF/ID slot becomes a bubble
    if (if_id.valid) begin
      id_next.valid     = 1'b1;
      id_next.pc        = if_id.pc;
      id_next.inst      = if_id.inst;
      id_next.rs1       = d_rs1;
      id_next.rs2       = d_rs2;
      id_next.rd        = d_rd;
      id_next.funct3    = d_funct3;
      id_next.imm       = d_imm;
      id_next.rs1_val   = rf_rdata1;
      id_next.rs2_val   = rf_rdata2;
      id_next.alu_op    = d_alu_op;
      id_next.a_sel     = d_a_sel;
      id_next.b_sel     = d_b_sel;
      id_next.reg_write = d_reg_write;
      id_next.wb_sel    = d_wb_sel;
      id_next.mem_read  = d_mem_read;
      id_next.mem_write = d_mem_write;
      id_next.is_branch = d_is_branch;
      id_next.is_jal    = d_is_jal;
      id_next.is_jalr   = d_is_jalr;
      id_next.uses_rs1  = d_uses_rs1;
      id_next.uses_rs2  = d_uses_rs2;
      id_next.illegal   = d_illegal;
      id_next.is_muldiv = d_is_muldiv;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      id_ex            <= '0;
      idex_pred_taken  <= 1'b0;
      idex_pred_target <= '0;
      idex_bp_hist     <= '0;
      c_idex           <= C_FILL;
    end else if (mem_freeze) begin
      // Frozen: ID/EX keeps its instruction and takes over the operands as forwarded now. The producers they come
      // from (the instruction in WB) leave the pipeline while MEM waits, so later cycles could not forward them.
      id_ex.rs1_val    <= fwd_rs1;
      id_ex.rs2_val    <= fwd_rs2;
    end else if (redirect || (stall && !ex_hold)) begin   // flush, or the bubble of a stall
      id_ex            <= '0;
      idex_pred_taken  <= 1'b0;
      idex_pred_target <= '0;
      idex_bp_hist     <= '0;
      // a valid instruction killed by a flush or delayed by a stall leaves a bubble with that cause;
      // a slot that was already empty keeps its cause
      c_idex           <= redirect ? (if_id.valid ? C_FLUSH : c_ifid) : C_LOADUSE;
    end else if (!ex_hold) begin           // while EX is held by a multiply/divide, ID/EX keeps its value
      id_ex            <= id_next;
      idex_pred_taken  <= ifid_pred_taken;
      idex_pred_target <= ifid_pred_target;
      idex_bp_hist     <= ifid_bp_hist;
      c_idex           <= if_id.valid ? C_FILL : c_ifid;
    end
  end

  // ===================== EX: execute, resolve branches, check the prediction =====================

  // ---- Forwarding ----
  // The operands read in ID can be stale: the instruction that produces them may still be in the
  // pipeline. Distance 1: the producer is in MEM (ex_mem). Distance 2: it is in WB (mem_wb). Distance 3 is
  // covered by the register file's bypass, 4 or more by its storage. If both match, the younger producer
  // (ex_mem) wins. A LOAD in MEM has no data yet; that case never reaches EX: the load-use stall in ID
  // holds the consumer until the load is in WB.
  logic [31:0] ex_mem_result;
  logic        fwd1_mem, fwd1_wb, fwd2_mem, fwd2_wb;

  assign ex_mem_result = (ex_mem.wb_sel == WB_PC4) ? ex_mem.pc + 32'd4 : ex_mem.alu_result;

  assign fwd1_mem = id_ex.uses_rs1 && ex_mem.valid && ex_mem.reg_write &&
                    ex_mem.rd != 5'd0 && ex_mem.rd == id_ex.rs1;
  assign fwd1_wb  = id_ex.uses_rs1 && mem_wb.valid && mem_wb.reg_write &&
                    mem_wb.rd != 5'd0 && mem_wb.rd == id_ex.rs1;
  assign fwd2_mem = id_ex.uses_rs2 && ex_mem.valid && ex_mem.reg_write &&
                    ex_mem.rd != 5'd0 && ex_mem.rd == id_ex.rs2;
  assign fwd2_wb  = id_ex.uses_rs2 && mem_wb.valid && mem_wb.reg_write &&
                    mem_wb.rd != 5'd0 && mem_wb.rd == id_ex.rs2;

  assign fwd_rs1 = fwd1_mem ? ex_mem_result : fwd1_wb ? wb_data : id_ex.rs1_val;
  assign fwd_rs2 = fwd2_mem ? ex_mem_result : fwd2_wb ? wb_data : id_ex.rs2_val;

  logic [31:0] alu_a, alu_b, alu_result;

  always_comb begin
    case (id_ex.a_sel)
      A_RS1:   alu_a = fwd_rs1;
      A_PC:    alu_a = id_ex.pc;
      default: alu_a = 32'b0;              // A_ZERO (lui)
    endcase
  end

  assign alu_b = (id_ex.b_sel == B_IMM) ? id_ex.imm : fwd_rs2;

  alu u_alu (.a(alu_a), .b(alu_b), .op(id_ex.alu_op), .result(alu_result));

  branch_cmp u_branch_cmp (
    .a(fwd_rs1), .b(fwd_rs2), .funct3(id_ex.funct3), .taken(cmp_taken)
  );

  // ---- Multiply/divide (M extension): an iterative unit; EX is held until the result is ready ----
  // The unit latches the operands when it accepts the operation. While it works, EX and everything behind it hold,
  // and a bubble enters MEM. The result joins the normal path (ex_next.alu_result), so forwarding is unchanged.
  // While MEM waits for memory the unit is frozen (en = 0); a frozen ID/EX keeps the operands up to date.
  logic        md_done;
  logic [31:0] md_result;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        md_busy;
  /* verilator lint_on UNUSEDSIGNAL */

  muldiv #(.MUL_BITS(MUL_BITS), .DIV_BITS(DIV_BITS)) u_muldiv (
    .clk(clk), .rst(rst),
    .en(!mem_freeze),
    .start(id_ex.valid && id_ex.is_muldiv),
    .funct3(id_ex.funct3), .a(fwd_rs1), .b(fwd_rs2),
    .busy(md_busy), .done(md_done), .result(md_result)
  );

  assign ex_hold  = id_ex.valid && id_ex.is_muldiv && !md_done;
  // The instruction in EX moves on this cycle: it is not held by a multiply/divide and MEM is not frozen
  assign ex_leave = id_ex.valid && !mem_freeze && !ex_hold;

  // ---- The real outcome of the instruction in EX, and the check against the prediction ----
  logic        actual_taken, jump_misaligned;
  logic [31:0] actual_next_pc, predicted_next_pc;

  assign actual_taken      = id_ex.is_jal || id_ex.is_jalr || (id_ex.is_branch && cmp_taken);
  // branch/jal target = PC + imm (the ALU result); jalr: (rs1 + imm) with bit 0 forced to zero
  assign actual_target     = id_ex.is_jalr ? {alu_result[31:1], 1'b0} : alu_result;
  assign actual_next_pc    = actual_taken ? actual_target : id_ex.pc + 32'd4;
  assign predicted_next_pc = idex_pred_taken ? {idex_pred_target, 2'b00} : id_ex.pc + 32'd4;

  // Any difference between the PC that was fetched next and the one that should have been: wrong
  // direction, wrong target, or a prediction on an instruction that is not a branch. A frozen EX does not redirect
  // (it will, in the cycle it moves on).
  assign redirect        = id_ex.valid && !mem_freeze && (actual_next_pc != predicted_next_pc);
  assign redirect_target = actual_next_pc;
  assign jump_misaligned = id_ex.valid && actual_taken && (actual_target[1:0] != 2'b00);

  // History to restore on a redirect: what this instruction saw at fetch, plus its real outcome if it
  // is a conditional branch. This also discards the shifts made by younger wrong-path branches.
  assign fix_hist = id_ex.is_branch ? ((idex_bp_hist << 1) | HW'(cmp_taken)) : idex_bp_hist;

  // Calls and returns (RISC-V hints): x1 and x5 are link registers. A call writes one (jal or jalr);
  // a return is a jalr that reads one and writes none.
  logic rd_link, rs1_link;
  assign rd_link  = (id_ex.rd  == 5'd1) || (id_ex.rd  == 5'd5);
  assign rs1_link = (id_ex.rs1 == 5'd1) || (id_ex.rs1 == 5'd5);
  assign ex_call  = (id_ex.is_jal || id_ex.is_jalr) && rd_link;
  assign ex_ret   = id_ex.is_jalr && rs1_link && !rd_link;

  // Train the BTB with every resolved conditional branch, jal and jalr, taken or not, once per instruction. A target
  // that is not word aligned would lose its low bits (and traps anyway), so it is not stored.
  assign btb_upd_en = ex_leave && (id_ex.is_branch || id_ex.is_jal || ((RAS_ON != 0) && id_ex.is_jalr)) &&
                      (actual_target[1:0] == 2'b00);

  ex_mem_t ex_next;

  always_comb begin
    ex_next = '0;
    if (id_ex.valid) begin
      ex_next.valid      = 1'b1;
      ex_next.trap       = id_ex.illegal || jump_misaligned;
      ex_next.pc         = id_ex.pc;
      ex_next.inst       = id_ex.inst;
      ex_next.rd         = id_ex.rd;
      ex_next.funct3     = id_ex.funct3;
      ex_next.alu_result = id_ex.is_muldiv ? md_result : alu_result;
      ex_next.store_data = fwd_rs2;
      ex_next.reg_write  = id_ex.reg_write;
      ex_next.wb_sel     = id_ex.wb_sel;
      ex_next.mem_read   = id_ex.mem_read;
      ex_next.mem_write  = id_ex.mem_write;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      ex_mem  <= '0;
      c_exmem <= C_FILL;
    end else if (!mem_freeze) begin        // while MEM waits for memory, EX/MEM keeps its value
      if (ex_hold) begin                   // a held EX sends a bubble to MEM
        ex_mem  <= '0;
        c_exmem <= C_MDHOLD;
      end else begin
        ex_mem  <= ex_next;
        c_exmem <= id_ex.valid ? C_FILL : c_idex;
      end
    end
  end

  // ===================== MEM: data memory access =====================
  logic [3:0]  lsu_be;
  logic [31:0] load_data;
  logic        lsu_misaligned, mem_misaligned;

  lsu u_lsu (
    .addr_lo(ex_mem.alu_result[1:0]), .funct3(ex_mem.funct3),
    .store_data(ex_mem.store_data), .load_raw(dmem_rdata),
    .store_be(lsu_be), .store_wdata(dmem_wdata),
    .load_data(load_data), .misaligned(lsu_misaligned)
  );

  assign dmem_addr      = ex_mem.alu_result[31:2];
  assign mem_misaligned = ex_mem.valid && (ex_mem.mem_read || ex_mem.mem_write) && lsu_misaligned;
  // A load or store asks memory for its data, unless it is misaligned or an older instruction is trapping in WB
  // (a younger store must then not happen). It waits here until the memory says it is ready.
  assign dmem_req       = ex_mem.valid && (ex_mem.mem_read || ex_mem.mem_write) && !lsu_misaligned && !trap;
  assign mem_freeze     = dmem_req && !dmem_ready;
  assign dmem_be        = (dmem_req && ex_mem.mem_write) ? lsu_be : 4'b0000;

  mem_wb_t mem_next;

  always_comb begin
    mem_next = '0;
    if (ex_mem.valid) begin
      mem_next.valid      = 1'b1;
      mem_next.trap       = ex_mem.trap || mem_misaligned;
      mem_next.pc         = ex_mem.pc;
      mem_next.inst       = ex_mem.inst;
      mem_next.rd         = ex_mem.rd;
      mem_next.reg_write  = ex_mem.reg_write;
      mem_next.wb_sel     = ex_mem.wb_sel;
      mem_next.alu_result = ex_mem.alu_result;
      mem_next.mem_data   = ex_mem.mem_write ? ex_mem.store_data : load_data;
      mem_next.mem_read   = ex_mem.mem_read;
      mem_next.mem_write  = ex_mem.mem_write;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      mem_wb  <= '0;
      c_memwb <= C_FILL;
    end else if (mem_freeze) begin         // MEM is waiting: write-back gets a bubble
      mem_wb  <= '0;
      c_memwb <= C_DWAIT;
    end else begin
      mem_wb  <= mem_next;
      c_memwb <= ex_mem.valid ? C_FILL : c_exmem;
    end
  end

  // ===================== WB: write back and retire =====================
  always_comb begin
    case (mem_wb.wb_sel)
      WB_MEM:  wb_data = mem_wb.mem_data;
      WB_PC4:  wb_data = mem_wb.pc + 32'd4;
      default: wb_data = mem_wb.alu_result;  // WB_ALU
    endcase
  end

  // A trapped instruction has no side effects
  assign rf_we = mem_wb.valid && mem_wb.reg_write && !mem_wb.trap;
  assign trap  = mem_wb.valid && mem_wb.trap;

  // Retirement trace: one record per completed instruction
  assign ret_valid    = mem_wb.valid && !mem_wb.trap;
  assign ret_pc       = mem_wb.pc;
  assign ret_inst     = mem_wb.inst;
  assign ret_rd       = (mem_wb.reg_write && mem_wb.rd != 5'd0) ? mem_wb.rd : 5'd0;
  assign ret_rd_data  = (ret_rd != 5'd0) ? wb_data : 32'b0;
  assign ret_mem_re   = mem_wb.mem_read;
  assign ret_mem_we   = mem_wb.mem_write;
  assign ret_mem_addr = mem_wb.alu_result;
  assign ret_mem_data = mem_wb.mem_data;

  assign perf_stall   = stall;
  assign perf_flush   = redirect;
  assign perf_mdstall = ex_hold && !mem_freeze;
  assign perf_bubble  = !mem_wb.valid;
  assign perf_cause   = c_memwb;
  assign perf_fetch   = fetch_accept;

endmodule
