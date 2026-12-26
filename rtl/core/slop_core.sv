// In-house RV64 core (issue #18). Five-stage in-order pipeline
// (IF/ID/EX/MEM/WB) with M/S/U privilege, precise traps,
// interrupts, PMP, and an Sv39+Svnapot MMU, over two
// latency-tolerant request/response memory ports (instruction
// fetch and data) that the L1 caches serve (slop_cpu.sv);
// see docs/CORE.md for the contract and staging plan.
//
// Pipeline policy:
// - Full forwarding to EX (EX/MEM and MEM/WB) plus a WB->ID
//   bypass so an instruction reading a register in the cycle its
//   producer is in WB latches the new value.
// - One bubble on load-use (consumer in ID against a load in EX).
// - IF predicts branches, direct jumps and returns (64 two-bit
//   counters, targets from the instruction, a 4-entry return
//   stack). All control transfers resolve in EX: a wrong or
//   missing prediction, xRET, SFENCE and FENCE.I flush IF/ID +
//   ID/EX.
// - CSR writes commit on the EX->MEM edge; CSR reads in EX see
//   all older writes. Privilege changes only via trap entry
//   (WB) and xRET (EX), both of which flush, so priv_o always
//   names the privilege of every instruction in flight.
// - Exceptions travel with their instruction to WB; the
//   trapping instruction and everything younger perform no
//   register, memory, or CSR write. At WB the trap is taken
//   (redirect to the handler) unless trap_halt_i requests the
//   stage-1/2 freeze-and-report behavior for directed TBs.
// - Interrupts are injected in ID as an exception on the next
//   unexecuted instruction, making epc precise by construction.
// - Virtual memory: fetch translates combinationally (TLB hit)
//   or stalls IF while the walker runs; a data miss stalls the
//   whole pipeline with the access parked in MEM. PMP is always
//   checked on physical addresses (port C covers PTE accesses).
// - Memory ports (L1 stage): each port has at most one request
//   in flight and every accepted request gets exactly one
//   response, at the earliest the next cycle (the data port: the
//   same cycle, below). IF holds the PC
//   until its fetch word arrives (a flush or trap marks an
//   outstanding fetch stale and its response is dropped). MEM
//   holds the whole pipeline (mem_stall) until its access
//   responds; a MEM access is only issued when no older
//   instruction is trapping, so it is never abandoned. The
//   page-table walker shares the data port (MEM first); AMOs
//   are a read then a write with the port held in between.
// - D$ hits do not stall (#110): EX's address goes to the D$ as a
//   look-ahead (dpre_*), which reads its arrays while the
//   instruction moves to MEM; MEM's request then compares the tags
//   and completes in its first cycle on a hit. The look-ahead is
//   only a hint: without it the access takes the two-cycle path.
`default_nettype none
module slop_core import slop_pkg::*, slop_cache_pkg::*; #(
    // Cacheable windows, as in the caches (packed vector accesses)
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire        cache_en_i,
    input  wire [63:0] boot_pc_i,     // reset PC strap (0 for directed TBs); read
                                      // until the first PC update after reset,
                                      // so it must stay stable until then
    // Instruction fetch port: PA of an aligned 32-bit word.
    output logic       ireq_valid_o,
    input  wire        ireq_ready_i,
    output wire [63:0] ireq_addr_o,
    output wire        ireq_spec_o,     // older instructions still in the pipeline
    input  wire        irsp_valid_i,
    input  wire [63:0] irsp_rdata_i,    // aligned doubleword around it
    input  wire        irsp_wide_i,     // both words valid (else the requested one)
    output wire        icache_inval_o,  // FENCE.I: invalidate I$
    // Data port (op: slop_cache_pkg DOP_LOAD/STORE/CLEAN).
    // LOAD returns the aligned 64-bit word; be names the
    // accessed lanes for loads and stores alike.
    output logic       dreq_valid_o,
    input  wire        dreq_ready_i,
    output logic [63:0] dreq_addr_o,
    output logic [1:0] dreq_op_o,
    output logic [63:0] dreq_wdata_o,
    output logic [7:0] dreq_be_o,
    // MEM or the walker may present a request this cycle (from
    // registered state: no permission checks); the request may be
    // answered in its accept cycle (MEM's, never the walker's).
    output wire        dreq_may_o,
    output wire        dreq_fast_o,
    // Look-ahead: the access MEM is expected to make next cycle.
    output wire        dpre_valid_o,
    output wire        dpre_load_o,
    output wire [11:0] dpre_addr_o,
    input  wire        drsp_valid_i,
    input  wire [63:0] drsp_rdata_i,
    // Trap observability: pulses the cycle a trap is taken.
    output wire        trap_o,
    output wire [63:0] trap_cause_o,
    output wire [63:0] trap_pc_o,
    // 1 = freeze on first trap (directed-TB mode), 0 = take trap.
    input  wire        trap_halt_i,
    // Interrupt lines (CLINT/PLIC equivalents in a future SoC).
    input  wire [63:0] time_i,          // platform time (CLINT mtime)
    input  wire        irq_m_timer_i,
    input  wire        irq_m_soft_i,
    input  wire        irq_m_ext_i,
    input  wire        irq_s_timer_i,
    // Events for the counters, one cycle after they happen.
    input  wire        ev_imiss_i,
    input  wire        ev_dmiss_i,
    input  wire        irq_s_ext_i
);

  // Two instructions per cycle (#58, docs/CORE.md "Second lane").
  // +define+SLOP_SINGLE_ISSUE builds the core without the second lane.
`ifdef SLOP_SINGLE_ISSUE
  localparam bit Dual = 1'b0;
`else
  localparam bit Dual = 1'b1;
`endif

  // ------------------------------------------------------------
  // CSR / privileged state (declared first: ID/EX read it)
  // ------------------------------------------------------------
  logic [1:0]  priv;
  // The core consumes mstatus.MPRV/MPP today; satp feeds the MMU.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] csr_mstatus, csr_satp, csr_hgatp;
  logic [63:0] csr_fsatp, csr_vsatp;
  logic        virt, dvirt, csr_virt_inst, csr_sum, csr_mxr, csr_hs_mxr;
  logic        csr_spvp, csr_vs_sum, csr_vs_mxr;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  eff_priv_data;  // MPRV-adjusted privilege for data
  assign eff_priv_data = (priv == 2'b11 && csr_mstatus[17])
                             ? csr_mstatus[12:11] : priv;

  logic [11:0] csr_addr;
  logic [63:0] csr_rdata, csr_rmw_rdata, csr_wdata, csr_src;
  logic        csr_illegal, csr_we, csr_wr_intent;
  logic        sys_illegal;
  logic [2:0]  sys_op;
  logic [63:0] xret_pc;
  logic        irq_valid;
  logic [63:0] irq_cause;
  logic        trap_fire, trap_take;
  logic [63:0] trap_target;
  logic [1:0]  trap_priv_unused;
  logic        pmp_allow_fetch, pmp_allow_data, pmp_allow_walk;
  logic [2:0]  pmp_rdy;           // the verdict is known: fetch, data, walker

  // MMU (instantiated after MEM; signals declared here for IF)
  logic [63:0] mmu_if_pa, mmu_d_pa;
  // *_ok: translated, and the PMP verdict for the address is known.
  logic        mmu_if_xl, mmu_d_xl;   // translated
  logic        mmu_if_ok, mmu_if_fault, mmu_if_fault_page;
  logic        mmu_d_ok, mmu_d_fault, mmu_d_fault_page;
  logic        mmu_if_fault_guest, mmu_d_fault_guest;
  logic [63:0] mmu_if_fault_gpa, mmu_d_fault_gpa;
  logic        walk_req, walk_we, walk_grant, walk_abandon, walk_lock;
  logic [63:0] walk_addr, walk_wdata;
  logic [1:0]  walk_acc;
  // MMU data lookup port (FPGA_TIMING, #53; see g_dl)
  logic [63:0] dl_va, dl_satp;
  logic [1:0]  dl_priv;
  logic        dl_write, dl_exec, dl_virt, dl_sum, dl_mxr, dl_mem, dl_ld, dl_vld;
  logic        mem_stall;     // MEM waiting (translation or port): hold all regs
  logic        mem_port_done; // MEM's data-port access completes this cycle
  logic        fpu_req, fpu_done;
  logic        muldiv_req, muldiv_done;
  // M unit mode: multi-cycle (default) or, with
  // +define+SLOP_MULDIV_COMB, the legacy single-cycle unit
  // behind the same handshake (done in the issue cycle).
`ifdef SLOP_MULDIV_COMB
  localparam int unsigned MuldivComb = 1;
`else
  localparam int unsigned MuldivComb = 0;
`endif
  logic        ex_mc_busy;    // a multi-cycle EX unit is still working
  logic        ex_hold;       // EX holds (multi-cycle unit / vector WB)
  logic        ex_ir_wait;    // EX holds: minstret access, older ones not counted yet
  logic        ex_advance;    // EX contents move to EX/MEM this cycle
  logic        sfence_fire;   // SFENCE.VMA commits this cycle
  // Forward declarations for signals driven in later
  // stages but read in EX/ID gating (slang synthesis
  // requires declaration before use; Verilator did not).
  logic        vec_ex_stall, vec_fflags_we, mem_exc;
  logic        ex_csr_write;  // a CSR write is in EX
  logic [63:0] load_shifted;

  // ------------------------------------------------------------
  // IF stage
  // ------------------------------------------------------------
  logic [63:0] pc_q, pc_d;
  // Reset PC without an async-load flop: pc_r resets to 0 and
  // boot_q (async-set, cleared by the first PC update after
  // reset) selects boot_pc_i until then. With boot_pc_i stable
  // until that update (a strap), pc_q reads exactly as an async
  // load of boot_pc_i would, but maps to plain set/reset flops
  // (ASIC libraries have no async-load D flop).
  logic [63:0] pc_r;
  logic        boot_q;
  assign pc_q = boot_q ? boot_pc_i : pc_r;
  logic        stall, lu_stall, csr_stall;  // ID waits: load-use, CSR write
  logic        mul_stall, cry_stall;        // ... or the result of a multiply, a crypto op
  logic        flush;
  logic [63:0] redirect_pc;
  logic        freeze;
  logic        fetch_fault, fetch_stall;
  logic [63:0] fetch_cause;

  // Fetch realignment for 16-bit parcels (stage 5 C):
  // the MMU translates (and the PMP checks) one aligned 32-bit
  // fetch word at a time. A 32-bit instruction starting in the
  // upper half completes in the same cycle when the fetch buffer
  // holds its second parcel and that word is known to be allowed
  // (split_ok, below). Otherwise it latches its low parcel
  // (straddle_q) and completes from the next aligned word next
  // cycle; that second fetch is translated (and may fault)
  // independently, with tval naming the second half's address.
  logic        straddle_q;
  logic [15:0] straddle_lo_q;
  logic [63:0] fetch_va;
  assign fetch_va = straddle_q ? (pc_q + 64'd2)
                               : {pc_q[63:2], 2'b00};
  // Physical addresses are 56 bits: an untranslated (M-mode /
  // Bare) address at or above 2^56 access-faults. Translated
  // PAs from the MMU are 56-bit by construction. Gated on
  // mmu_if_ok: while a walk is in flight if_pa_o still carries
  // the raw VA, which may be a high canonical address.
  logic fetch_pa_illegal;
  assign mmu_if_ok = mmu_if_xl && pmp_rdy[0];
  assign fetch_pa_illegal = mmu_if_ok && |mmu_if_pa[63:56];
  // IALIGN=16 (C extension): only translation and PMP faults
  // remain at fetch.
  assign fetch_fault = mmu_if_fault || fetch_pa_illegal ||
                       (mmu_if_ok && !pmp_allow_fetch);
  assign fetch_cause = mmu_if_fault ?
      (mmu_if_fault_guest ? 64'd20 :
       mmu_if_fault_page ? 64'd12 : 64'd1) : 64'd1;
  // Fetch buffer (#61): two doubleword slots. Slot 0 holds the
  // doubleword of pc_q, slot 1 the one after it; fb_v_q marks the
  // valid 32-bit words (an uncacheable fetch returns only one).
  // The buffer supplies data only: the word IF consumes is still
  // translated and PMP-checked in that cycle, as before, so faults
  // and their priority do not depend on what was prefetched.
  // A demand request fetches the word IF waits for. While IF has
  // its word and slot 1 is empty, the next doubleword is
  // prefetched if it is in the same page (same translation), slot 0
  // came from cacheable memory (cacheability is per page or
  // coarser), and the PMP allows the whole page. It is requested
  // while slot 0 is still on its way: the I$ takes a request before
  // it has answered the last one only if that one hit, so it was
  // cacheable (#58).
  logic [63:0] fb_q [2];
  logic [1:0]  fb_v_q [2];
  logic        fb_wide_q, fb_wide1_q;   // slot 0/1: whole, from cacheable memory
  logic        ifq_pend_q, ifq_drop_q;  // request outstanding / stale
  logic        ifq_slot_q, ifq_w1_q;    // its slot, its word in it
  logic        fencei_block, if_shift, fb_kill;
  logic        rsp_ok;
  logic [1:0]  rsp_mask;
  assign rsp_ok = irsp_valid_i && ifq_pend_q && !ifq_drop_q;
  assign rsp_mask = irsp_wide_i ? 2'b11 : ifq_w1_q ? 2'b10 : 2'b01;
  // Target buffer (#138): the doublewords at the last targets of jumps
  // and taken branches, looked up with pc_q. When slot 0 is empty after
  // a jump, a hit supplies it in the target's first IF cycle, and the
  // I$ is free to fetch the doubleword after it. An entry was cacheable
  // and its page wholly allowed by the PMP when stored. Everything that can change the translation, the PMP,
  // the privilege or the code empties the buffer (tb_kill). IF still
  // translates and PMP-checks each word it consumes.
  localparam int unsigned TB = 16;
  logic [TB-1:0] tb_v_q;
  logic [56:0]   tb_tag_q [TB];
  logic [63:0]   tb_d_q [TB];
  logic [3:0]    tb_idx;
  logic          tb_hit, tb_use, tb_kill, tb_alloc, tb_tgt_q;
  assign tb_idx = pc_q[6:3];
  assign tb_hit = tb_v_q[tb_idx] && (tb_tag_q[tb_idx] == pc_q[63:7]);
  assign tb_use = tb_hit && (fb_v_q[0] == 2'b00);
  // Slot contents including this cycle's response.
  logic [63:0] fb_d [2];
  logic [1:0]  fb_v [2];
  always_comb begin
    for (int s = 0; s < 2; s++) begin
      fb_v[s] = fb_v_q[s];
      if (rsp_ok && (ifq_slot_q == s[0])) fb_v[s] = fb_v_q[s] | rsp_mask;
      fb_d[s][31:0]  = fb_v_q[s][0] ? fb_q[s][31:0]  : irsp_rdata_i[31:0];
      fb_d[s][63:32] = fb_v_q[s][1] ? fb_q[s][63:32] : irsp_rdata_i[63:32];
    end
    if (tb_use) begin
      fb_v[0] = 2'b11;
      fb_d[0] = tb_d_q[tb_idx];
    end
  end
  logic        need_slot, need_w1, fetch_word_ok, need_held, same_page;
  logic        ifq_live, need_cov;
  logic [31:0] fetch_word;
  assign need_slot = straddle_q && pc_q[2];
  assign need_w1 = straddle_q ? !pc_q[2] : pc_q[2];
  assign fetch_word_ok = fb_v[need_slot][need_w1];
  assign need_held = fb_v_q[need_slot][need_w1] || (tb_use && !need_slot);
  // Held, or requested and still wanted (from flops: the request
  // address does not wait for the I$'s hit).
  assign ifq_live = ifq_pend_q && !ifq_drop_q;
  assign need_cov = need_held || (ifq_live && (ifq_slot_q == need_slot));
  assign fetch_word = need_w1 ? fb_d[need_slot][63:32] : fb_d[need_slot][31:0];
  assign same_page = (pc_q[11:3] != 9'h1FF);
  // A translation miss, or a translated (non-faulting) fetch
  // whose word has not arrived yet.
  assign fetch_stall = !fetch_fault && !(mmu_if_ok && fetch_word_ok);

  // PMP verdict for the whole page of pc_q, from a registered address:
  // usable in the cycle it is computed, then kept for as long as fetch
  // stays in that page (also across jumps). tb_kill drops it with the
  // target buffer. A page the PMP splits counts as not allowed: IF then
  // fetches word by word.
  logic [43:0] fpa_q;
  logic [51:0] pgv_vpn_q;
  logic        fpa_v_q, fpa_allow, fpa_set, pgv_v_q, pgv_ok_q, pgv_match, pg_ok;
  assign pgv_match = (pgv_vpn_q == pc_q[63:12]) && (fpa_v_q || pgv_v_q);
  // FPGA_TIMING: the PMP table gives the verdict of the page being
  // fetched from along with its translation; the register serves while
  // the second half of an instruction is fetched (straddle_q).
  if (FPGA_TIMING) begin : g_pg_tab
    assign pg_ok = tb_hit || (straddle_q ? (pgv_match && pgv_ok_q) : (mmu_if_ok && fpa_allow));
  end else begin : g_pg_reg
    assign pg_ok = tb_hit || (pgv_match && (fpa_v_q ? fpa_allow : pgv_ok_q));
  end
  assign fpa_set = mmu_if_ok && !fetch_fault && !straddle_q && !pgv_match;

  logic ifq_demand, ifq_ahead;
  logic f2_v, f2_taken;   // a second instruction (below); predicted taken
  assign ifq_demand = mmu_if_ok && !fetch_fault && !need_cov;
  assign ifq_ahead = mmu_if_ok && !fetch_fault && need_cov && !straddle_q &&
                     (fb_v_q[1] == 2'b00) && !(ifq_live && ifq_slot_q) &&
                     (fb_wide_q || tb_use || ifq_live) && same_page &&
                     pg_ok && !(fetch_word_ok && bp_taken) && !(f2_v && f2_taken);
  assign ireq_valid_o = (ifq_demand || ifq_ahead) && !fencei_block;
  assign ireq_addr_o = need_cov ? {mmu_if_pa[63:12], pc_q[11:3] + 9'd1, 3'b000}
                                : mmu_if_pa;

  // Parcel assembly and decompression.
  logic [15:0] parcel16;
  logic        parcel_long, rvc_illegal, straddle_enter;
  logic [31:0] fetch_instr, rvc_expanded;
  logic        fetch_rvc;
  logic [63:0] fetch_tval;
  assign parcel16 = pc_q[1] ? fetch_word[31:16]
                            : fetch_word[15:0];
  assign parcel_long = (parcel16[1:0] == 2'b11);
  // The second parcel of an instruction in the upper half of a word
  // is at hand: in the same doubleword, or first in slot 1 (same
  // page), with the PMP allowing that whole page.
  logic        split_ok;
  logic [15:0] split_hi;
  assign split_ok = pc_q[2] ? (fb_v[1][0] && same_page && pg_ok)
                            : (fb_v[0][1] && pg_ok);
  assign split_hi = pc_q[2] ? fb_d[1][15:0] : fb_d[0][47:32];
  assign straddle_enter = !straddle_q && parcel_long && pc_q[1] &&
                          !split_ok && !fetch_fault && !fetch_stall;
  slop_rvc u_rvc (
      .in_i      (parcel16),
      .out_o     (rvc_expanded),
      .illegal_o (rvc_illegal)
  );
  always_comb begin
    if (straddle_q) begin
      fetch_instr = {fetch_word[15:0], straddle_lo_q};
      fetch_rvc = 1'b0;
    end else if (!parcel_long) begin
      fetch_instr = rvc_illegal ? 32'b0 : rvc_expanded;
      fetch_rvc = 1'b1;
    end else begin
      fetch_instr = pc_q[1] ? {split_hi, parcel16} : fetch_word;
      fetch_rvc = 1'b0;
    end
  end
  assign fetch_tval = straddle_q ? (pc_q + 64'd2) : pc_q;

  // Branch prediction (#57), on the instruction IF is about to hand to
  // ID: a conditional branch by a table of 64 two-bit counters, a JAL
  // always, both to the target in the instruction itself, and a
  // return (JALR through x1/x5) by a 4-entry return stack. EX checks
  // every prediction (flush), so the state here is only a hint and
  // needs no invalidation. Other JALRs are not predicted.
  localparam int unsigned RAS = 4;
  logic [1:0]  bht_q [64];
  logic [63:0] ras_q [RAS];
  logic [1:0]  ras_sp_q, ras_arch_q;    // next free entry: IF's, EX's
  logic        bp_jal, bp_br, bp_jalr, bp_link_rd, bp_link_rs1;
  logic        bp_call, bp_ret, bp_taken;
  logic [63:0] bp_seq, bp_target, bp_imm;
  logic [5:0]  bp_idx;
  assign bp_jal  = (fetch_instr[6:0] == 7'b1101111);
  assign bp_br   = (fetch_instr[6:0] == 7'b1100011) && (fetch_instr[14:13] != 2'b01);
  assign bp_jalr = (fetch_instr[6:0] == 7'b1100111) && (fetch_instr[14:12] == 3'b000);
  assign bp_link_rd  = (fetch_instr[11:7] == 5'd1) || (fetch_instr[11:7] == 5'd5);
  assign bp_link_rs1 = (fetch_instr[19:15] == 5'd1) || (fetch_instr[19:15] == 5'd5);
  assign bp_call = (bp_jal || bp_jalr) && bp_link_rd;
  assign bp_ret  = bp_jalr && bp_link_rs1 && !bp_link_rd;
  assign bp_idx = pc_q[6:1];
  assign bp_taken = !fetch_fault && (bp_jal || (bp_br && bht_q[bp_idx][1]) || bp_ret);
  assign bp_seq = pc_q + (fetch_rvc ? 64'd2 : 64'd4);
  assign bp_imm = bp_jal ?
      {{43{fetch_instr[31]}}, fetch_instr[31], fetch_instr[19:12], fetch_instr[20],
       fetch_instr[30:21], 1'b0} :
      {{51{fetch_instr[31]}}, fetch_instr[31], fetch_instr[7], fetch_instr[30:25],
       fetch_instr[11:8], 1'b0};
  assign bp_target = bp_ret ? ras_q[ras_sp_q - 2'd1] : (pc_q + bp_imm);

  // The instruction after it (#58), handed over in the same cycle if
  // its bytes are buffered, in the same page, and that page is allowed
  // as a whole (so it cannot fault), and if the first one is not a jump
  // or predicted taken. Its position depends on the first one's length:
  // both cases are worked out in parallel.
  logic [7:0][15:0] f2_win;
  logic [7:0]       f2_have;
  logic [1:0]       f2c_ok, f2c_rvc, f2c_taken, f2c_call, f2c_ret;
  logic [1:0][15:0] f2c_parcel;
  logic [1:0][31:0] f2c_instr;
  logic [1:0][63:0] f2c_pc, f2c_seq, f2c_target;
  logic             f2_rvc, f2_call, f2_ret;
  logic [15:0]      f2_parcel;
  logic [31:0]      f2_instr;
  logic [63:0]      f2_pc, f2_seq, f2_target;
  assign f2_win = {fb_d[1], fb_d[0]};
  assign f2_have = {{2{fb_v[1][1] && same_page}}, {2{fb_v[1][0] && same_page}},
                    {2{fb_v[0][1]}}, {2{fb_v[0][0]}}};
  for (genvar c = 0; c < 2; c++) begin : g_f2
    logic [2:0]  pos, pos1;
    logic        long_i, ill, jal, br, jalr, link_rd, link_rs1;
    logic [31:0] exp_i, ins;
    logic [63:0] imm;
    assign pos = {1'b0, pc_q[2:1]} + 3'(c + 1);
    assign pos1 = {1'b0, pc_q[2:1]} + 3'(c + 2);
    assign f2c_parcel[c] = f2_win[pos];
    assign long_i = (f2c_parcel[c][1:0] == 2'b11);
    assign f2c_ok[c] = f2_have[pos] && (!long_i || f2_have[pos1]);
    slop_rvc u_rvc2 (
        .in_i      (f2c_parcel[c]),
        .out_o     (exp_i),
        .illegal_o (ill)
    );
    assign ins = long_i ? {f2_win[pos1], f2c_parcel[c]} : ill ? 32'd0 : exp_i;
    assign f2c_instr[c] = ins;
    assign f2c_rvc[c] = !long_i;
    assign f2c_pc[c] = pc_q + 64'(2 * (c + 1));
    assign f2c_seq[c] = pc_q + (long_i ? 64'(2 * (c + 3)) : 64'(2 * (c + 2)));
    assign jal = (ins[6:0] == 7'b1101111);
    assign br = (ins[6:0] == 7'b1100011) && (ins[14:13] != 2'b01);
    assign jalr = (ins[6:0] == 7'b1100111) && (ins[14:12] == 3'b000);
    assign link_rd = (ins[11:7] == 5'd1) || (ins[11:7] == 5'd5);
    assign link_rs1 = (ins[19:15] == 5'd1) || (ins[19:15] == 5'd5);
    assign f2c_call[c] = (jal || jalr) && link_rd;
    assign f2c_ret[c] = jalr && link_rs1 && !link_rd;
    assign f2c_taken[c] = jal || (br && bht_q[f2c_pc[c][6:1]][1]) || f2c_ret[c];
    assign imm = jal ?
        {{43{ins[31]}}, ins[31], ins[19:12], ins[20], ins[30:21], 1'b0} :
        {{51{ins[31]}}, ins[31], ins[7], ins[30:25], ins[11:8], 1'b0};
    assign f2c_target[c] = f2c_ret[c] ? ras_q[ras_sp_q - 2'd1] : (f2c_pc[c] + imm);
  end
  assign f2_v = Dual && !straddle_q && !fetch_fault && !fetch_stall && pg_ok &&
                !straddle_enter && !bp_taken && !bp_jalr && f2c_ok[parcel_long];
  assign f2_taken = f2c_taken[parcel_long];
  assign f2_call = f2c_call[parcel_long];
  assign f2_ret = f2c_ret[parcel_long];
  assign f2_rvc = f2c_rvc[parcel_long];
  assign f2_parcel = f2c_parcel[parcel_long];
  assign f2_instr = f2c_instr[parcel_long];
  assign f2_pc = f2c_pc[parcel_long];
  assign f2_seq = f2c_seq[parcel_long];
  assign f2_target = f2c_target[parcel_long];

  // IF/ID: a queue of two instructions. ID issues the older one, or
  // both; what is left moves up and IF refills the rest. The younger
  // entry never holds a fetch fault.
  logic        ifid1_valid_q;
  logic [63:0] ifid1_pc_q;
  logic [31:0] ifid1_instr_q;
  logic        ifid1_rvc_q;
  logic [15:0] ifid1_parcel_q;
  logic        ifid1_pred_q;
  logic [63:0] ifid1_ptgt_q;
  logic        pair;            // ID issues both
  logic        id_go;           // the older entry leaves ID (or is empty)
  logic        rem0, rem1;      // entries still occupied after this cycle's issue
  logic        if_room;         // IF can hand over an instruction
  logic        if_give1, if_give2;
  assign id_go = !stall && !ex_hold;
  assign rem0 = id_go ? (ifid1_valid_q && !pair) : (ifid_valid_q || !Dual);
  assign rem1 = !id_go && ifid1_valid_q;
  assign if_room = (Dual && !fetch_fault) ? !rem1 : !rem0;

  // IF/ID register
  logic        ifid_valid_q;
  logic [63:0] ifid_pc_q;
  logic [31:0] ifid_instr_q;
  logic        ifid_exc_q;      // fetch fault (access or page)
  logic [63:0] ifid_cause_q;
  logic        ifid_rvc_q;      // instruction was a 16-bit parcel
  logic [15:0] ifid_parcel_q;   // raw parcel (illegal tval)
  logic [63:0] ifid_tval_q;     // fetch-fault address
  logic [63:0] ifid_gpa_q;      // faulting GPA (guest faults)
  logic        ifid_pred_q;     // predicted taken
  logic [63:0] ifid_ptgt_q;     // to here

  // ------------------------------------------------------------
  // ID stage
  // ------------------------------------------------------------
  slop_pkg::ctrl_t id_ctrl;
  logic [63:0] id_imm;
  logic [4:0]  id_rs1, id_rs2, id_rd;
  logic        id_exc;
  logic [63:0] id_cause, id_tval, id_gpa;
  logic        irq_inject;

  slop_decoder u_decoder (
      .instr_i (ifid_instr_q),
      .ctrl_o  (id_ctrl),
      .imm_o   (id_imm),
      .rs1_o   (id_rs1),
      .rs2_o   (id_rs2),
      .rd_o    (id_rd)
  );

  always_comb begin
    id_gpa = 64'd0;
    if (ifid_exc_q) begin
      id_exc = ifid_valid_q;
      id_cause = ifid_cause_q;          // 1 access / 12 page / 20 guest
      id_tval = ifid_tval_q;
      id_gpa = ifid_gpa_q;
    end else if (id_ctrl.ecall) begin
      id_exc = ifid_valid_q;
      id_cause = (priv == 2'b11) ? 64'd11 :
                 (priv == 2'b01) ? (virt ? 64'd10 : 64'd9) : 64'd8;
      id_tval = 64'd0;
    end else if (id_ctrl.ebreak) begin
      id_exc = ifid_valid_q;
      id_cause = CAUSE_BREAKPOINT;
      id_tval = ifid_pc_q;
    end else if (!id_ctrl.valid) begin
      id_exc = ifid_valid_q;
      id_cause = CAUSE_ILLEGAL_INSTR;
      id_tval = ifid_rvc_q ? {48'd0, ifid_parcel_q}
                           : {32'd0, ifid_instr_q};
    end else begin
      id_exc = 1'b0;
      id_cause = 64'd0;
      id_tval = 64'd0;
    end
  end

  // irq_valid reads the registered CSR state. Behind a write of a
  // privileged CSR the ID instruction waits (csr_stall), so it is
  // judged by the state after that write: an interrupt the write
  // disabled is not taken (#81), and one it enabled is taken before
  // the next instruction, which could disable it again.
  assign irq_inject = irq_valid && ifid_valid_q && !stall && !flush &&
                      !freeze && !mem_stall && !ex_hold;

  // Which sources an ID instruction reads (load-use interlock).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [1:0] f_uses(input logic [6:0] op,
                                        input slop_pkg::ctrl_t c);
    f_uses[0] = (op != 7'b0110111) && (op != 7'b0010111) && (op != 7'b1101111);
    f_uses[1] = (op == 7'b0110011) ||
                (op == 7'b0111011) ||
                (op == 7'b0100011) ||
                (op == 7'b1100011) ||
                (op == 7'b0101111) ||  // AMO/SC source
                (c.hlv && c.mem_write) ||  // HSV data
                (c.vec && (c.bext_op == VLS_STRIDED)) ||  // stride
                (c.vset && (c.fpu_aux == 2'd2));  // vsetvl vtype
                // (LR's rs2 field is x0; the rd!=0 guard covers it)
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  logic       id_uses_rs1, id_uses_rs2;
  assign {id_uses_rs2, id_uses_rs1} = f_uses(ifid_instr_q[6:0], id_ctrl);

  // The younger ID instruction (#58). A pair needs one plain ALU
  // instruction, which goes to the second lane: that lane cannot trap,
  // redirect or stall. The other one goes to the full pipeline (lane 0)
  // and is an ALU, B-extension, multiply, scalar load/store, branch or
  // jump instruction. Everything else issues alone.
  slop_pkg::ctrl_t id1_ctrl;
  logic [63:0] id1_imm;
  logic [4:0]  id1_rs1, id1_rs2, id1_rd;
  logic        id1_uses_rs1, id1_uses_rs2;
  slop_decoder u_decoder1 (
      .instr_i (ifid1_instr_q),
      .ctrl_o  (id1_ctrl),
      .imm_o   (id1_imm),
      .rs1_o   (id1_rs1),
      .rs2_o   (id1_rs2),
      .rd_o    (id1_rd)
  );
  assign {id1_uses_rs2, id1_uses_rs1} = f_uses(ifid1_instr_q[6:0], id1_ctrl);
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic f_alu(input logic [6:0] op, input slop_pkg::ctrl_t c);
    f_alu = c.valid && !c.muldiv && !c.bext &&
            ((op == 7'b0010011) || (op == 7'b0011011) || (op == 7'b0110011) ||
             (op == 7'b0111011) || (op == 7'b0110111) || (op == 7'b0010111));
  endfunction
  function automatic logic f_pairs(input logic [6:0] op, input slop_pkg::ctrl_t c);
    f_pairs = c.valid && !c.vec && !(c.muldiv && c.funct3[2]) &&
              ((op == 7'b0010011) || (op == 7'b0011011) || (op == 7'b0110011) ||
               (op == 7'b0111011) || (op == 7'b0110111) || (op == 7'b0010111) ||
               (op == 7'b0000011) || (op == 7'b0000111) ||   // loads
               (op == 7'b0100011) || (op == 7'b0100111) ||   // stores
               (op == 7'b1100011) || (op == 7'b1101111) || (op == 7'b1100111));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  logic id_alu, id1_alu, id_dep, stall1, id_swap;
  assign id_alu = f_alu(ifid_instr_q[6:0], id_ctrl);
  assign id1_alu = f_alu(ifid1_instr_q[6:0], id1_ctrl);
  // The younger one reads or writes what the older one writes.
  assign id_dep = id_ctrl.reg_write && (id_rd != 5'd0) &&
                  ((id1_uses_rs1 && (id1_rs1 == id_rd)) ||
                   (id1_uses_rs2 && (id1_rs2 == id_rd)) ||
                   (id1_ctrl.reg_write && (id1_rd == id_rd)));
  assign pair = Dual && ifid_valid_q && ifid1_valid_q && !ifid_exc_q && !irq_valid &&
                f_pairs(ifid_instr_q[6:0], id_ctrl) &&
                f_pairs(ifid1_instr_q[6:0], id1_ctrl) &&
                (id_alu || id1_alu) && !id_dep && !stall1;
  // The older one is the ALU instruction and takes the second lane.
  // Without a pair it goes to lane 0 as always; it then reads no FP
  // register, so the FP read addresses may follow id_swap alone.
  assign id_swap = Dual && ifid1_valid_q && id_alu && !id1_alu;

  // What goes to lane 0.
  slop_pkg::ctrl_t is_ctrl;
  logic        is_from1;
  logic [63:0] is_imm, is_rs1_val, is_rs2_val;
  logic [4:0]  is_rs1, is_rs2, is_rs3, is_rd;
  assign is_from1 = pair && id_swap;
  assign is_ctrl = is_from1 ? id1_ctrl : id_ctrl;
  assign is_imm = is_from1 ? id1_imm : id_imm;
  assign is_rs1 = is_from1 ? id1_rs1 : id_rs1;
  assign is_rs2 = is_from1 ? id1_rs2 : id_rs2;
  assign is_rd = is_from1 ? id1_rd : id_rd;
  assign is_rs3 = id_swap ? ifid1_instr_q[31:27] : ifid_instr_q[31:27];

  // ID/EX register
  logic        idex_valid_q;
  logic [63:0] idex_pc_q;
  slop_pkg::ctrl_t idex_ctrl_q;
  logic [63:0] idex_imm_q;
  logic [31:0] idex_instr_q;  // for illegal-instruction tval in EX
  logic [63:0] idex_rs1_q, idex_rs2_q;
  logic [63:0] idex_frs1_q, idex_frs2_q, idex_frs3_q;
  logic [4:0]  idex_rs1_addr_q, idex_rs2_addr_q, idex_rd_q;
  logic [4:0]  idex_rs3_addr_q;
  logic        idex_exc_q;
  logic [63:0] idex_cause_q, idex_tval_q, idex_gpa_q;
  logic        idex_rvc_q;
  logic        idex_pred_q;
  logic [63:0] idex_ptgt_q;

  // Lane 1 (#58): a plain ALU instruction. valid implies that lane 0
  // is valid in the same stage; old = it comes before lane 0's.
  logic        idex1_valid_q, idex1_old_q;
  logic [63:0] idex1_pc_q, idex1_imm_q, idex1_rs1_q, idex1_rs2_q;
  logic [4:0]  idex1_rs1_addr_q, idex1_rs2_addr_q, idex1_rd_q;
  slop_pkg::alu_op_e idex1_alu_op_q;
  logic        idex1_word_q, idex1_src_imm_q, idex1_a_pc_q;
  logic        exmem1_valid_q, exmem1_old_q;
  logic [63:0] exmem1_result_q;
  logic [4:0]  exmem1_rd_q;
  logic        memwb1_valid_q, memwb1_old_q;
  logic [63:0] memwb1_result_q;
  logic [4:0]  memwb1_rd_q;

  // FP sources of the ID instruction (from the decoder ctrl).
  logic [4:0] id_rs3;
  assign id_rs3 = ifid_instr_q[31:27];
  // One cycle behind a write of a privileged CSR (address bits 9:8
  // are its privilege level; user CSRs cannot change an interrupt).
  assign csr_stall = ifid_valid_q && ex_csr_write && (idex_imm_q[9:8] != 2'b00);
  assign stall = lu_stall || csr_stall || mul_stall || cry_stall;
  // A multiply (#135) has the low half ready at the end of MEM, like a
  // load, so a reader waits one cycle. The high half is ready in WB:
  // its reader waits here until then and takes it through the WB-to-ID
  // bypass, so it never needs forwarding to EX.
  logic idex_mul, exmem_mul, exmem_mulh, memwb_mulh_q;
  assign idex_mul = (MuldivComb == 0) && idex_valid_q && !idex_exc_q &&
                    idex_ctrl_q.muldiv && !idex_ctrl_q.funct3[2];
  assign exmem_mul = (MuldivComb == 0) && exmem_valid_q && !exmem_exc_q &&
                     exmem_ctrl_q.muldiv && !exmem_ctrl_q.funct3[2];
  assign exmem_mulh = exmem_mul && (exmem_ctrl_q.funct3[1:0] != 2'b00);
  // The same for the instructions of slop_crypto_pipe (#207): ready at
  // the end of MEM, or in WB (exmem_cryh).
  logic idex_cry, exmem_cry, exmem_cryh, memwb_cryh_q;
  assign idex_cry = idex_valid_q && !idex_exc_q && idex_ctrl_q.bext &&
                    slop_bext_pkg::bop_pipe(idex_ctrl_q.bext_op[5:0]);
  assign exmem_cry = exmem_valid_q && !exmem_exc_q && exmem_ctrl_q.bext &&
                     slop_bext_pkg::bop_pipe(exmem_ctrl_q.bext_op[5:0]);
  assign exmem_cryh = exmem_cry && slop_bext_pkg::bop_wb(exmem_ctrl_q.bext_op[5:0]);
  // Loads, multiplies and crypto are only ever in lane 0.
  function automatic logic f_hit(input logic [1:0] uses, input logic [4:0] rs1,
                                 input logic [4:0] rs2, input logic [4:0] rd);
    f_hit = (rd != 5'd0) && ((uses[0] && (rd == rs1)) || (uses[1] && (rd == rs2)));
  endfunction
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic f_fp_hit(input slop_pkg::ctrl_t c, input logic [4:0] rs1,
                                    input logic [4:0] rs2, input logic [4:0] rs3,
                                    input logic [4:0] rd);
    f_fp_hit = (c.fp_rs1 && (rd == rs1)) || (c.fp_rs2 && (rd == rs2)) ||
               (c.fp_op && (c.fpu_op >= 5'd12) && (c.fpu_op <= 5'd15) && (rd == rs3));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  logic idex_load;
  assign idex_load = idex_valid_q && idex_ctrl_q.mem_read && !idex_exc_q;
  // What ID reads is written by EX, by MEM (id1: the younger one).
  logic id_hit_ex, id_hit_mem, id1_hit_ex, id1_hit_mem;
  assign id_hit_ex = f_hit({id_uses_rs2, id_uses_rs1}, id_rs1, id_rs2, idex_rd_q);
  assign id_hit_mem = f_hit({id_uses_rs2, id_uses_rs1}, id_rs1, id_rs2, exmem_rd_q);
  assign id1_hit_ex = f_hit({id1_uses_rs2, id1_uses_rs1}, id1_rs1, id1_rs2, idex_rd_q);
  assign id1_hit_mem = f_hit({id1_uses_rs2, id1_uses_rs1}, id1_rs1, id1_rs2, exmem_rd_q);
  assign mul_stall = ifid_valid_q && !ifid_exc_q &&
      ((idex_mul && id_hit_ex) || (exmem_mulh && id_hit_mem));
  assign cry_stall = ifid_valid_q && !ifid_exc_q &&
      ((idex_cry && id_hit_ex) || (exmem_cryh && id_hit_mem));
  assign lu_stall = idex_load && ifid_valid_q && !ifid_exc_q &&
      (idex_ctrl_q.fp_rd ? f_fp_hit(id_ctrl, id_rs1, id_rs2, id_rs3, idex_rd_q)
                         : id_hit_ex);
  // The younger instruction would have to wait: the older issues alone.
  assign stall1 =
      ((idex_mul || idex_cry) && id1_hit_ex) ||
      ((exmem_mulh || exmem_cryh) && id1_hit_mem) ||
      (idex_load &&
       (idex_ctrl_q.fp_rd ? f_fp_hit(id1_ctrl, id1_rs1, id1_rs2, 5'd0, idex_rd_q)
                          : id1_hit_ex));

  // ------------------------------------------------------------
  // EX stage
  // ------------------------------------------------------------
  logic [63:0] ex_rs1, ex_rs2;
  logic [63:0] alu_a, alu_b, alu_result, muldiv_result;
  logic [63:0] ex_result;
  logic        branch_taken;
  logic        ex_misalign, ex_illegal, fp_illegal;
  logic        ex_exc, ex_gva;
  logic [63:0] ex_cause, ex_tval, ex_gpa;
  logic        ex_ret, ex_serialize;

  // EX/MEM register
  logic        exmem_valid_q;
  logic [63:0] exmem_pc_q;
  /* verilator lint_off UNUSEDSIGNAL */
  slop_pkg::ctrl_t exmem_ctrl_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] exmem_result_q;
  logic [63:0] exmem_addr_q;
  logic [63:0] exmem_store_data_q;
  logic          exmem_vm_q;        // vector mask-enable bit
  logic [4:0]    exmem_vs2_q;       // index group register (indexed LS)
  logic [63:0]   exmem_vec_stride_q; // stride scalar (strided LS)
  logic [2:0]    exmem_vec_nf_q;    // nf field (whole-register LS)
  logic [4:0]  exmem_rd_q;
  logic        exmem_exc_q, exmem_gva_q;
  logic [63:0] exmem_cause_q, exmem_tval_q, exmem_gpa_q;

  // MEM/WB register
  logic        memwb_valid_q;
  logic [63:0] memwb_pc_q;
  logic [63:0] memwb_result_q;
  logic [4:0]  memwb_rd_q;
  logic        memwb_reg_write_q;
  logic        memwb_fp_write_q;
  logic        memwb_exc_q, memwb_gva_q;
  logic [63:0] memwb_cause_q, memwb_tval_q, memwb_gpa_q;

  logic        wb_write;
  // A vector arithmetic op holds EX (front stages frozen,
  // bubbles into EX/MEM) from the cycle it reaches EX until
  // the element-serial vector unit reports done; see the
  // vector datapath section below (vec_ex_stall is
  // forward-declared at the top of the module).
  assign wb_write = memwb_valid_q && memwb_reg_write_q && !memwb_exc_q;
  logic [63:0] mul_lo, mul_hi, cry_lo, cry_hi, wb_result;
  assign wb_result = memwb_mulh_q ? mul_hi : memwb_cryh_q ? cry_hi : memwb_result_q;
  logic        wb_fp_write;
  assign wb_fp_write = memwb_valid_q && memwb_fp_write_q &&
                       !memwb_exc_q;
  assign trap_fire = memwb_valid_q && memwb_exc_q;
  // Instructions leaving WB. Lane 1's, if older than a trapping
  // instruction, retires as the trap is taken.
  logic retire0, retire1;
  assign retire0 = memwb_valid_q && !memwb_exc_q && !mem_stall;
  assign retire1 = memwb1_valid_q && (memwb_exc_q ? (memwb1_old_q && trap_take)
                                                  : !mem_stall);
  assign trap_take = trap_fire && !trap_halt_i;
  assign freeze = trap_fire && trap_halt_i;
  assign trap_o = trap_fire;
  assign trap_cause_o = memwb_cause_q;
  assign trap_pc_o = memwb_pc_q;

  // Lane 1 writes back unless it comes after a trapping instruction.
  logic wb1_write;
  assign wb1_write = memwb1_valid_q && (memwb1_old_q || !memwb_exc_q);
  logic [3:0][4:0]  rf_ra;
  logic [3:0][63:0] rf_rd, rf_byp;
  assign rf_ra = {id1_rs2, id1_rs1, id_rs2, id_rs1};
  slop_regfile #(.LVT(FPGA_TIMING)) u_regfile (
      .clk_i   (clk_i),
      .we_i    ({wb1_write, wb_write && !freeze}),
      .waddr_i ({memwb1_rd_q, memwb_rd_q}),
      .wdata_i ({memwb1_result_q, wb_result}),
      .raddr_i (rf_ra),
      .rdata_o (rf_rd)
  );
  // WB-to-ID bypass (the lanes never write the same register at once).
  always_comb begin
    for (int p = 0; p < 4; p++) begin
      if (wb_write && (memwb_rd_q != 5'd0) && (memwb_rd_q == rf_ra[p]))
        rf_byp[p] = wb_result;
      else if (wb1_write && (memwb1_rd_q != 5'd0) && (memwb1_rd_q == rf_ra[p]))
        rf_byp[p] = memwb1_result_q;
      else
        rf_byp[p] = rf_rd[p];
    end
  end
  assign is_rs1_val = is_from1 ? rf_byp[2] : rf_byp[0];
  assign is_rs2_val = is_from1 ? rf_byp[3] : rf_byp[1];

  logic [63:0] frf_rs1, frf_rs2, frf_rs3;
  logic [63:0] id_frs1_val, id_frs2_val, id_frs3_val;
  logic [4:0]  frf_ra1, frf_ra2;
  assign frf_ra1 = id_swap ? id1_rs1 : id_rs1;
  assign frf_ra2 = id_swap ? id1_rs2 : id_rs2;
  slop_fpregfile u_fpregfile (
      .clk_i     (clk_i),
      .we_i      (wb_fp_write && !freeze),
      .waddr_i   (memwb_rd_q),
      .wdata_i   (memwb_result_q),
      .raddr1_i  (frf_ra1),
      .raddr2_i  (frf_ra2),
      .raddr3_i  (is_rs3),
      .rdata1_o  (frf_rs1),
      .rdata2_o  (frf_rs2),
      .rdata3_o  (frf_rs3)
  );
  assign id_frs1_val = (wb_fp_write && (memwb_rd_q == frf_ra1))
                       ? memwb_result_q : frf_rs1;
  assign id_frs2_val = (wb_fp_write && (memwb_rd_q == frf_ra2))
                       ? memwb_result_q : frf_rs2;
  assign id_frs3_val = (wb_fp_write && (memwb_rd_q == is_rs3))
                       ? memwb_result_q : frf_rs3;

  logic [63:0] ex_frs1, ex_frs2, ex_frs3;
  always_comb begin
    if (exmem_valid_q && exmem_ctrl_q.fp_rd &&
        !exmem_ctrl_q.mem_read && !exmem_exc_q &&
        (exmem_rd_q == idex_rs1_addr_q))
      ex_frs1 = exmem_result_q;
    else if (wb_fp_write && (memwb_rd_q == idex_rs1_addr_q))
      ex_frs1 = memwb_result_q;
    else
      ex_frs1 = idex_frs1_q;
    if (exmem_valid_q && exmem_ctrl_q.fp_rd &&
        !exmem_ctrl_q.mem_read && !exmem_exc_q &&
        (exmem_rd_q == idex_rs2_addr_q))
      ex_frs2 = exmem_result_q;
    else if (wb_fp_write && (memwb_rd_q == idex_rs2_addr_q))
      ex_frs2 = memwb_result_q;
    else
      ex_frs2 = idex_frs2_q;
    if (exmem_valid_q && exmem_ctrl_q.fp_rd &&
        !exmem_ctrl_q.mem_read && !exmem_exc_q &&
        (exmem_rd_q == idex_rs3_addr_q))
      ex_frs3 = exmem_result_q;
    else if (wb_fp_write && (memwb_rd_q == idex_rs3_addr_q))
      ex_frs3 = memwb_result_q;
    else
      ex_frs3 = idex_frs3_q;
  end

  // Forwarding to EX, for both lanes' operands, from both lanes in MEM
  // and WB. MEM is the younger stage and wins; within a stage at most
  // one lane matches.
  logic [3:0][4:0]  fw_a;
  logic [3:0][63:0] fw_held, fw_val;
  logic             fw_m0, fw_m1, fw_w0, fw_w1;
  logic [63:0]      ex1_rs1, ex1_rs2, alu1_result;
  assign fw_a = {idex1_rs2_addr_q, idex1_rs1_addr_q, idex_rs2_addr_q, idex_rs1_addr_q};
  assign fw_held = {idex1_rs2_q, idex1_rs1_q, idex_rs2_q, idex_rs1_q};
  assign fw_m0 = exmem_valid_q && exmem_ctrl_q.reg_write && !exmem_ctrl_q.mem_read &&
                 !exmem_exc_q && (exmem_rd_q != 5'd0);
  assign fw_m1 = exmem1_valid_q && (exmem1_rd_q != 5'd0);
  assign fw_w0 = wb_write && (memwb_rd_q != 5'd0);
  assign fw_w1 = wb1_write && (memwb1_rd_q != 5'd0);
  always_comb begin
    for (int p = 0; p < 4; p++) begin
      if (fw_m0 && (exmem_rd_q == fw_a[p]))        fw_val[p] = exmem_result_q;
      else if (fw_m1 && (exmem1_rd_q == fw_a[p]))  fw_val[p] = exmem1_result_q;
      else if (fw_w0 && (memwb_rd_q == fw_a[p]))   fw_val[p] = memwb_result_q;
      else if (fw_w1 && (memwb1_rd_q == fw_a[p]))  fw_val[p] = memwb1_result_q;
      else                                         fw_val[p] = fw_held[p];
    end
  end
  assign {ex1_rs2, ex1_rs1, ex_rs2, ex_rs1} = fw_val;

  slop_alu u_alu1 (
      .op_i      (idex1_alu_op_q),
      .word_op_i (idex1_word_q),
      .a_i       (idex1_a_pc_q ? idex1_pc_q : ex1_rs1),
      .b_i       (idex1_src_imm_q ? idex1_imm_q : ex1_rs2),
      .result_o  (alu1_result)
  );

  assign alu_a = idex_ctrl_q.alu_a_pc ? idex_pc_q : ex_rs1;
  assign alu_b = idex_ctrl_q.alu_src_imm ? idex_imm_q : ex_rs2;

  slop_alu u_alu (
      .op_i      (idex_ctrl_q.alu_op),
      .word_op_i (idex_ctrl_q.word_op),
      .a_i       (alu_a),
      .b_i       (alu_b),
      .result_o  (alu_result)
  );

  logic [2:0]  csr_frm;
  logic [1:0]  csr_fs;
  logic [63:0] fpu_result;
  logic [4:0]  fpu_flags;
  logic [2:0]  fpu_rm;
  assign fpu_rm = (idex_ctrl_q.funct3 == 3'b111) ? csr_frm
                                                 : idex_ctrl_q.funct3;
  // ---- EX-stage multi-cycle units (generic handshake) ----
  // A unit with req && !done holds EX (ex_mc_busy): IF/ID/EX
  // keep their contents, a bubble enters EX/MEM, and older
  // instructions in MEM/WB drain normally. The result is
  // consumed (ack) on the cycle EX advances; a trap squashes
  // the unit (kill). See docs/CORE.md "EX-stage multi-cycle
  // units". A new unit adds its req && !done term to
  // ex_mc_busy and uses the same ack/kill.
  // M unit (slop_muldiv_mc): DIV*/REM* 2 EX cycles (x/0,
  // overflow) or 3..35 (operand-dependent). MUL* do not hold EX
  // (slop_mul_pipe).
  // FPGA_TIMING (#53): the requests drop ex_illegal. For an FP op it
  // equals fp_illegal and for an M op it is 0 (the CSR, system,
  // vector, FP and M decode classes are disjoint), but the netlist
  // form also carries the CSR checks and, through them, MEM's
  // exception/stall verdict into the FPU and M unit.
  if (FPGA_TIMING) begin : g_mc_req
    assign fpu_req = idex_valid_q && idex_ctrl_q.fp_op && !idex_exc_q &&
                     !fp_illegal;
    assign muldiv_req = idex_valid_q && idex_ctrl_q.muldiv && !idex_exc_q &&
                        !idex_mul;
  end else begin : g_mc_req_off
    assign fpu_req = idex_valid_q && idex_ctrl_q.fp_op && !idex_exc_q &&
                     !ex_illegal;
    assign muldiv_req = idex_valid_q && idex_ctrl_q.muldiv && !idex_exc_q &&
                        !idex_mul && !ex_illegal;
  end
  assign ex_mc_busy = (fpu_req && !fpu_done) ||
                      (muldiv_req && !muldiv_done);
  // EX holds for a busy multi-cycle unit or the vector unit.
  // The vector unit keeps its own start/ack handshake. It and
  // a scalar FP op only ever serve the instruction in EX
  // (vector and FP-scalar decodes are disjoint), so the FPU is
  // free for the vector unit's FP sub-steps while it is busy
  // (asserted in simulation after vec_commit).
  // minstret counts in WB. A CSR access to it (or to mcountinhibit)
  // waits in EX until every older instruction has been counted. The
  // block timer (0xCC0) needs no wait: its value is the cycle in which
  // the read leaves EX, and a busy unit or a pending memory access of an
  // older instruction holds it there.
  assign ex_ir_wait = idex_valid_q && idex_ctrl_q.csr && !idex_exc_q &&
                      ((idex_imm_q[11:0] == 12'hB02) || (idex_imm_q[11:0] == 12'hC02) ||
                       (idex_imm_q[11:0] == 12'h320)) &&
                      (exmem_valid_q || memwb_valid_q);
  assign ex_hold = vec_ex_stall || ex_mc_busy || ex_ir_wait;
  // EX contents move to EX/MEM this cycle.
  assign ex_advance = !trap_take && !freeze && !mem_stall && !ex_hold;

  // The vector unit runs its FP element sub-steps on this FPU
  // (vfpu_*): while the unit is busy the FPU serves only it
  // (no scalar FP op can be in EX then), and the vector unit
  // takes each result the cycle it completes.
  logic        vfpu_req, vfpu_fmt_d, vfpu_strm, vfpu_sdone;
  logic [4:0]  vfpu_op;
  logic [2:0]  vfpu_rm;
  logic [63:0] vfpu_a, vfpu_b, vfpu_c;
  logic [1:0]  vfpu_aux;
  logic        vec_busy;
  logic        vmul_req;
  logic [1:0]  vmul_sgn;
  logic [63:0] vmul_a, vmul_b;
  logic [127:0] vmul_prod;
  slop_fpu u_fpu (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .req_i     (vec_busy ? vfpu_req : fpu_req),
      .strm_i    (vfpu_strm),
      .strm_done_o (vfpu_sdone),
      .ack_i     (vec_busy || ex_advance),
      .kill_i    (trap_take),
      .done_o    (fpu_done),
      .op_i      (vec_busy ? vfpu_op : idex_ctrl_q.fpu_op),
      .fmt_d_i   (vec_busy ? vfpu_fmt_d : idex_ctrl_q.fmt_d),
      .rm_i      (vec_busy ? vfpu_rm : fpu_rm),
      .a_i       (vec_busy ? vfpu_a :
                  (idex_ctrl_q.fp_rs1 ? ex_frs1 : ex_rs1)),
      .b_i       (vec_busy ? vfpu_b : ex_frs2),
      .c_i       (vec_busy ? vfpu_c : ex_frs3),
      .aux_i     (vec_busy ? vfpu_aux : idex_ctrl_q.fpu_aux),
      .result_o  (fpu_result),
      .flags_o   (fpu_flags)
  );
  // FP instructions need FS != Off; dynamic rounding mode must
  // name a real mode (static bad rms are illegal at decode).
  assign fp_illegal = (idex_ctrl_q.fp && (csr_fs == 2'b00)) ||
                      (idex_ctrl_q.fp_rm &&
                       (idex_ctrl_q.funct3 == 3'b111) &&
                       (csr_frm > 3'd4));
  logic csr_fflags_we, fp_dirty_ex, fp_dirty_mem, fp_dirty;
  // !mem_exc on every EX-committed side effect: an older
  // instruction already carrying an exception in MEM must take
  // its trap before this instruction writes architectural state
  // (OpenSBI's mtvec restore right after a trapping CSR probe
  // otherwise beats the in-flight trap to the vector).
  // fpu_done: flags commit once, on the cycle the FP op leaves EX.
  assign csr_fflags_we = idex_valid_q && idex_ctrl_q.fp_op &&
                         !idex_exc_q && !ex_illegal && !trap_fire &&
                         !mem_exc && !mem_stall && fpu_done;
  assign fp_dirty_ex = (csr_fflags_we && idex_ctrl_q.fp_rd) ||
                       vec_fflags_we;
  assign fp_dirty_mem = exmem_valid_q && exmem_ctrl_q.fp_rd &&
                        exmem_ctrl_q.mem_read && !exmem_exc_q &&
                        !mem_exc && !mem_stall;
  assign fp_dirty = fp_dirty_ex || fp_dirty_mem;
  // The same load seen without the end-of-MEM verdict (registered
  // state only): a CSR op in EX commits only when the load leaves MEM
  // without a trap, and re-reads until then (#82).
  logic fp_load_pend;
  assign fp_load_pend = exmem_valid_q && exmem_ctrl_q.fp_rd &&
                        exmem_ctrl_q.mem_read && !exmem_exc_q;

  // Vector datapath: arithmetic/permutation/mask ops run in
  // the element-serial vector unit (slop_vec) while the
  // instruction holds EX. The unit starts only once every
  // older instruction is known not to trap (the same !mem_exc
  // / !mem_stall / !trap_fire gating as CSR writes) and no
  // vector load/store is in MEM, so its element-by-element
  // VRF writes are precise; front stages freeze and EX/MEM
  // takes bubbles until done, then the op leaves EX and its
  // CSR side effects (vxsat, fflags, vstart := 0, VS dirty)
  // commit in that cycle. Interrupts wait for the op to end
  // (they are injected in ID, which is frozen meanwhile).
  logic [1:0]    csr_vec_vs;
  /* verilator lint_off UNUSEDSIGNAL */  // vtype[62:8] read zero
  logic [63:0]   csr_vtype;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]   csr_vl, csr_vstart, csr_vset_vl;
  logic [63:0]   vec_scalar;
  logic          vec_illegal, vec_align_bad;
  logic          ex_vstart0_op;  // illegal when vstart != 0
  logic [2:0]    vec_wlmul;
  logic [63:0]   vset_avl, vset_vtype_raw, vec_vlmax;
  logic [1:0]    csr_vxrm;
  logic          vset_en, vec_sat;
  logic [4:0]    vec_fflags;
  logic          vec_unit_op, vec_done, vec_start, vec_commit;
  logic          vls_is;  // MEM holds a vector load/store
  // EX holds an instruction the vector unit executes.
  assign vec_unit_op = idex_valid_q && idex_ctrl_q.vec &&
                       !idex_ctrl_q.vset &&
                       !idex_ctrl_q.mem_read && !idex_ctrl_q.mem_write &&
                       !idex_exc_q && !vec_illegal;
  assign vec_start = vec_unit_op && !vec_busy && !trap_fire &&
                     !mem_exc && !mem_stall && !vls_is;
  // A CSR access or vset in EX is held for as long as a
  // vector load/store occupies MEM (the whole pipeline is
  // frozen by mem_stall until its last cycle anyway; this
  // adds that last cycle), so it observes the vstart/vl
  // updates that commit on the load/store's final edge. So is
  // an op whose legality depends on vstart (ex_vstart0_op): a
  // legal one waits for vec_start anyway, but one judged
  // illegal on the old vstart must not trap on it.
  assign vec_ex_stall = (vec_unit_op && !vec_done) ||
                        (idex_valid_q && !idex_exc_q && vls_is &&
                         (idex_ctrl_q.csr || idex_ctrl_q.vset ||
                          (idex_ctrl_q.vec && ex_vstart0_op)));
  assign vec_commit = vec_unit_op && vec_done && !trap_fire &&
                      !mem_exc && !mem_stall;
`ifndef SYNTHESIS
  // The FPU, the M unit and the vector unit are never in
  // flight together: each serves only the instruction in EX
  // (fp_op, muldiv and vec decodes are disjoint) and returns to
  // idle when that instruction leaves EX or is killed.
  logic vec_busy_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) vec_busy_q <= 1'b0;
    else         vec_busy_q <= vec_busy;
  end
  // Checks are armed by the first reset edge: before reset the
  // state is arbitrary (e.g. under +verilator+rand+reset+2).
  logic chk_armed;
  initial chk_armed = 1'b0;
  always @(posedge clk_i or negedge rst_ni) if (!rst_ni) chk_armed <= 1'b1;
  always_ff @(posedge clk_i) if (chk_armed) begin
    if (vec_busy && fpu_req)
      $error("slop_core: FPU request while the vector unit is busy");
    if (fpu_req && vec_unit_op)
      $error("slop_core: FP and vector op in EX together");
    if (vec_busy && muldiv_req)
      $error("slop_core: M-unit request while the vector unit is busy");
    if (muldiv_req && (vec_unit_op || fpu_req))
      $error("slop_core: M-unit op in EX together with an FP/vector op");
    // Unit state (hierarchical, simulation only): a non-idle
    // unit means an operation is in flight or its result held.
    // The vector unit drives the FPU only while busy.
    if ((u_fpu.state_q != u_fpu.S_IDLE) && muldiv_req)
      $error("slop_core: FPU in flight with the M unit");
    if (vfpu_req && !vec_busy)
      $error("slop_core: vector FPU request while the unit is idle");
    // The FPU is shared: a vector op starts only on an idle FPU,
    // the vector unit always takes its results (never HOLD), and
    // hands the FPU back idle when it finishes.
    if (vec_start && (u_fpu.state_q != u_fpu.S_IDLE))
      $error("slop_core: vector op starts with the FPU busy");
    if (vec_busy && (u_fpu.state_q == u_fpu.S_HOLD))
      $error("slop_core: FPU parked in HOLD while the vector unit is busy");
    if (vec_busy_q && !vec_busy && (u_fpu.state_q != u_fpu.S_IDLE))
      $error("slop_core: vector unit finished with the FPU not idle");
  end
  // The multi-cycle M unit's state exists only with COMB = 0 (the
  // legacy single-cycle mode has none). S_IDLE is encoding 0 (the
  // enum item itself is not referenced: Verilator 5.020 fails on a
  // hierarchical enum-item reference inside a generate block).
  if (MuldivComb == 0) begin : g_md_inflight_chk
    always_ff @(posedge clk_i) begin
      if (chk_armed && (|u_muldiv.g_mc.state_q) &&
          (fpu_req || vec_busy || (u_fpu.state_q != u_fpu.S_IDLE)))
        $error("slop_core: M unit in flight with the FPU/vector unit");
    end
  end
  // FPGA_TIMING (#53) step 1: the FP/M requests equal main's form,
  // and a CSR op whose read-only check saw the write intent without
  // csr_we leaves EX only ahead of an older trap (an exception in
  // MEM), which flushes it the next cycle.
  if (FPGA_TIMING) begin : g_fpga_req_chk
    logic csr_intent_only_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) csr_intent_only_q <= 1'b0;
      else csr_intent_only_q <= ex_advance && idex_valid_q &&
                                idex_ctrl_q.csr && !idex_exc_q &&
                                csr_wr_intent && !csr_we;
    end
    always_ff @(posedge clk_i) begin
      if (chk_armed &&
          ((fpu_req != (idex_valid_q && idex_ctrl_q.fp_op && !idex_exc_q &&
                        !ex_illegal)) ||
           (muldiv_req != (idex_valid_q && idex_ctrl_q.muldiv &&
                           !idex_exc_q && !idex_mul && !ex_illegal))))
        $error("slop_core: FP/M request differs from the ex_illegal form");
      if (chk_armed && csr_intent_only_q && !trap_fire)
        $error("slop_core: CSR op left EX on its write intent without a trap");
    end
  end
`endif
  // FP vector ops accrue fflags and dirty FS on commit.
  assign vec_fflags_we = vec_commit &&
      (idex_ctrl_q.bext_op >= VOP_FBIN) &&
      (idex_ctrl_q.bext_op <= VOP_FMVFS);
  // VLMAX for the execution unit (same formula as the CSR
  // vset logic): group bits / SEW.
  always_comb begin
    logic [63:0] group_bits;
    unique case (csr_vtype[2:0])
      3'd1: group_bits = 64'd1024;
      3'd2: group_bits = 64'd2048;
      3'd3: group_bits = 64'd4096;
      3'd5: group_bits = 64'd64;
      3'd6: group_bits = 64'd128;
      3'd7: group_bits = 64'd256;
      default: group_bits = 64'd512;
    endcase
    vec_vlmax = group_bits >> (csr_vtype[5:3] + 3'd3);
  end
  // Per-class group geometry for legality and write width.
  // vmv.s.x / vmv.x.s / vcpop / vfirst touch one register or
  // a scalar, so group rules do not apply; vmv<nr>r.v copies
  // whole registers independent of vtype (legal even with
  // vill set) and is handled by its own alignment rule.
  logic ex_is_wide, ex_is_narrow, ex_is_mask_dest;
  logic signed [3:0] ex_lmul_log2, ex_vd_log2, ex_vs2_log2, ex_vs1_log2;
  assign ex_is_wide =
      ((idex_ctrl_q.bext_op >= VOP_WADD) &&
       (idex_ctrl_q.bext_op <= VOP_WMACCUS)) ||
      (idex_ctrl_q.bext_op == VOP_FBINW) ||
      (idex_ctrl_q.bext_op == VOP_FMACCW) ||
      ((idex_ctrl_q.bext_op == VOP_FCVT) &&
       (idex_imm_q[4:0] >= 5'd8) && (idex_imm_q[4:0] < 5'd16));
  assign ex_is_narrow =
      ((idex_ctrl_q.bext_op >= VOP_NSRL) &&
       (idex_ctrl_q.bext_op <= VOP_NCLIPU)) ||
      ((idex_ctrl_q.bext_op == VOP_FCVT) &&
       (idex_imm_q[4:0] >= 5'd16));
  assign ex_is_mask_dest = (idex_ctrl_q.bext_op == VOP_MADC) ||
      (idex_ctrl_q.bext_op == VOP_MSBC) ||
      ((idex_ctrl_q.bext_op >= VOP_CMPEQ) &&
       (idex_ctrl_q.bext_op <= VOP_CMPGT)) ||
      (idex_ctrl_q.bext_op == VOP_MLOG) ||
      (idex_ctrl_q.bext_op == VOP_MSBIT) ||
      (idex_ctrl_q.bext_op == VOP_FCMP);
  always_comb begin
    logic signed [3:0] mvr_log2;
    unique case (csr_vtype[2:0])
      3'd5: ex_lmul_log2 = -4'sd3;
      3'd6: ex_lmul_log2 = -4'sd2;
      3'd7: ex_lmul_log2 = -4'sd1;
      default: ex_lmul_log2 = 4'(signed'({1'b0, csr_vtype[2:0]}));
    endcase
    mvr_log2 = (idex_instr_q[19:15] == 5'd1) ? 4'sd1 :
               (idex_instr_q[19:15] == 5'd3) ? 4'sd2 :
               (idex_instr_q[19:15] == 5'd7) ? 4'sd3 : 4'sd0;
    if (idex_ctrl_q.bext_op == VOP_MVR) begin
      ex_vd_log2 = mvr_log2;
      ex_vs2_log2 = mvr_log2;
    end else if (ex_is_wide) begin
      ex_vd_log2 = ex_lmul_log2 + 4'sd1;
      ex_vs2_log2 = ((idex_ctrl_q.bext_op == VOP_WADDW) ||
                     (idex_ctrl_q.bext_op == VOP_WADDUW) ||
                     (idex_ctrl_q.bext_op == VOP_WSUBW) ||
                     (idex_ctrl_q.bext_op == VOP_WSUBUW) ||
                     ((idex_ctrl_q.bext_op == VOP_FBINW) &&
                      idex_imm_q[7]))
                    ? (ex_lmul_log2 + 4'sd1) : ex_lmul_log2;
    end else if (ex_is_narrow) begin
      ex_vd_log2 = ex_lmul_log2;
      ex_vs2_log2 = ex_lmul_log2 + 4'sd1;
    end else if (ex_is_mask_dest ||
                 (idex_ctrl_q.bext_op == VOP_RED) ||
                 (idex_ctrl_q.bext_op == VOP_WRED) ||
                 (idex_ctrl_q.bext_op == VOP_FRED) ||
                 (idex_ctrl_q.bext_op == VOP_FWRED)) begin
      ex_vd_log2 = -4'sd3;  // single register: no constraint
      // Mask-register sources (logicals, vmsbf family) are
      // single registers; data sources use the full group.
      ex_vs2_log2 = ((idex_ctrl_q.bext_op == VOP_MLOG) ||
                     (idex_ctrl_q.bext_op == VOP_MSBIT))
                    ? -4'sd3 : ex_lmul_log2;
    end else if (idex_ctrl_q.bext_op == VOP_IOTA) begin
      ex_vd_log2 = ex_lmul_log2;
      ex_vs2_log2 = -4'sd3;  // vs2 is a mask register
    end else if (idex_ctrl_q.bext_op == VOP_EXT) begin
      ex_vd_log2 = ex_lmul_log2;
      // imm[2:1]: 01=/8, 10=/4, 11=/2
      ex_vs2_log2 = ex_lmul_log2 -
                    (4'sd4 - 4'(signed'({2'b00, idex_imm_q[2:1]})));
    end else begin
      ex_vd_log2 = ex_lmul_log2;
      ex_vs2_log2 = ex_lmul_log2;
    end
    ex_vs1_log2 = (idex_ctrl_q.bext_op == VOP_GATHEREI16)
        ? (ex_lmul_log2 + 4'sd1 -
           4'(signed'({1'b0, csr_vtype[5:3]})))
        : ex_lmul_log2;
  end
  // RVV vector-scalar FP operand: with SEW=32 an f register that
  // does not hold a NaN-boxed single is read as the canonical NaN
  // (RVV 1.0 sec. 13 / "NaN boxing"), for every .vf form, including
  // the moves, merges and slides that bypass the FPU (vfmv.v.f,
  // vfmv.s.f, vfmerge.vfm, vfslide1up/down.vf).
  logic [63:0] vec_frs1;
  assign vec_frs1 = ((csr_vtype[5:3] == 3'd2) &&
                     (ex_frs1[63:32] != 32'hffff_ffff))
                    ? 64'hffff_ffff_7fc0_0000 : ex_frs1;
  // Register-number bits inside a group of 2^log2n registers
  // (none for a single register or a fractional group).
  function automatic logic [4:0] grp_mask(input logic signed [3:0] log2n);
    grp_mask = (log2n == 4'sd1) ? 5'b00001 :
               (log2n == 4'sd2) ? 5'b00011 :
               (log2n >= 4'sd3) ? 5'b00111 : 5'b00000;
  endfunction
  function automatic logic align_bad(
      input logic [4:0] regno, input logic signed [3:0] log2n);
    align_bad = |(regno & grp_mask(log2n));
  endfunction
  // viota.m: vs2 inside the vd group breaks the overlap rule
  // (RVV 1.0 sec. 15.8 / 5.2: reserved); trapped, as Spike does.
  // vd is LMUL-aligned here (else illegal anyway), so vs2 is in
  // the group iff it equals vd above the in-group bits.
  logic ex_iota_overlap;
  assign ex_iota_overlap = (idex_ctrl_q.bext_op == VOP_IOTA) &&
      (((idex_instr_q[24:20] ^ idex_rd_q) & ~grp_mask(ex_lmul_log2)) == 5'd0);
  // Instructions that raise illegal-instruction when vstart != 0
  // (RVV 1.0): reductions (sec. 14), vcpop.m, vfirst.m, vmsbf.m,
  // vmsif.m, vmsof.m (15.2-15.6), viota.m (15.8), vcompress.vm
  // (16.5). Held in EX while a vector load/store is in MEM (see
  // vec_ex_stall) so the check sees the vstart it leaves behind.
  assign ex_vstart0_op = (idex_ctrl_q.bext_op == VOP_RED) ||
      (idex_ctrl_q.bext_op == VOP_WRED) ||
      (idex_ctrl_q.bext_op == VOP_FRED) ||
      (idex_ctrl_q.bext_op == VOP_FWRED) ||
      (idex_ctrl_q.bext_op == VOP_CPOP) ||
      (idex_ctrl_q.bext_op == VOP_FIRST) ||
      (idex_ctrl_q.bext_op == VOP_MSBIT) ||
      (idex_ctrl_q.bext_op == VOP_IOTA) ||
      (idex_ctrl_q.bext_op == VOP_COMPRESS);
  assign vec_align_bad =
      (idex_ctrl_q.bext_op != VOP_MVSX) &&
      (idex_ctrl_q.bext_op != VOP_MVXS) &&
      (idex_ctrl_q.bext_op != VOP_FMVFS) &&
      (idex_ctrl_q.bext_op != VOP_CPOP) &&
      (idex_ctrl_q.bext_op != VOP_FIRST) &&
      !(idex_ctrl_q.mem_read || idex_ctrl_q.mem_write) &&
      (align_bad(idex_rd_q, ex_vd_log2) ||
       // vs2/vs1 group fields (vs1 only in VV form; the vs2
       // slot holds a stride/index group for LS, excluded)
       align_bad(idex_instr_q[24:20], ex_vs2_log2) ||
       ((idex_ctrl_q.fpu_aux == VFORM_VV) &&
        (idex_ctrl_q.bext_op != VOP_RED) &&
        (idex_ctrl_q.bext_op != VOP_WRED) &&
        (idex_ctrl_q.bext_op != VOP_FRED) &&
        (idex_ctrl_q.bext_op != VOP_FWRED) &&
        (idex_ctrl_q.bext_op != VOP_EXT) &&
        (idex_ctrl_q.bext_op != VOP_MSBIT) &&
        (idex_ctrl_q.bext_op != VOP_MLOG) &&
        (idex_ctrl_q.bext_op != VOP_COMPRESS) &&
        (idex_ctrl_q.bext_op != VOP_IOTA) &&
        // FCVT/FUNARY carry a sub-op in the vs1 field, not
        // a register group.
        (idex_ctrl_q.bext_op != VOP_FCVT) &&
        (idex_ctrl_q.bext_op != VOP_FUNARY) &&
        (idex_ctrl_q.bext_op != VOP_ID) &&
        (idex_ctrl_q.bext_op != VOP_MVR) &&
        align_bad(idex_instr_q[19:15], ex_vs1_log2)) ||
       // Masked destination may not overlap the v0 register,
       // except mask-register destinations (compares and
       // friends), which may write v0 under its own mask.
       (idex_ctrl_q.vec_rd && !idex_instr_q[25] &&
        !ex_is_mask_dest &&
        // Reductions write a single element and may target
        // v0 under a mask.
        (idex_ctrl_q.bext_op != VOP_RED) &&
        (idex_ctrl_q.bext_op != VOP_WRED) &&
        (idex_ctrl_q.bext_op != VOP_FRED) &&
        (idex_ctrl_q.bext_op != VOP_FWRED) &&
        (idex_ctrl_q.bext_op != VOP_ADC) &&
        (idex_ctrl_q.bext_op != VOP_SBC) &&
        (idex_ctrl_q.bext_op != VOP_MERGE) &&
        (idex_ctrl_q.bext_op != VOP_MADC) &&
        (idex_ctrl_q.bext_op != VOP_MSBC) &&
        (idex_rd_q < (5'd1 << ((ex_vd_log2 < 0) ? 3'd0
                                                : ex_vd_log2[2:0])))));
  // Widening needs SEW < ELEN and LMUL < 8; narrowing needs
  // 2*LMUL <= 8; extends need SEW >= 8*ratio.
  logic ex_vec_bad;
  assign ex_vec_bad =
      (ex_is_wide && ((csr_vtype[5:3] == 3'd3) ||
                      (ex_lmul_log2 == 4'sd3))) ||
      // Widening reductions: 2*SEW dest, any LMUL.
      (((idex_ctrl_q.bext_op == VOP_WRED) ||
        (idex_ctrl_q.bext_op == VOP_FWRED)) &&
       (csr_vtype[5:3] == 3'd3)) ||
      (ex_is_narrow && ((csr_vtype[5:3] == 3'd3) ||
                        (ex_lmul_log2 == 4'sd3))) ||
      ((idex_ctrl_q.bext_op == VOP_EXT) &&
       (4'(signed'({1'b0, csr_vtype[5:3]})) <
        (4'sd4 - 4'(signed'({2'b00, idex_imm_q[2:1]})))));
  // FP vector legality (stage 9): FS must be enabled, SEW
  // must name a supported FP width (32/64; no Zvfh/Zvfhmin),
  // and rounding forms need a legal dynamic frm. FPU op codes
  // ride in imm[4:0]: ADD/SUB/MUL/DIV are 0..3. At SEW=16 the
  // int16 <-> f32 conversions are defined by Zve32f/Zve64d
  // (their FP operand is EEW=32): vfwcvt.f.xu.v / f.x.v (sub-op
  // 10/11) and vfncvt.xu.f.w / x.f.w / rtz.xu.f.w / rtz.x.f.w
  // (16/17/22/23).
  logic ex_fp_vec, ex_fp_rounds, ex_fp_bad, ex_fp_cvt16;
  assign ex_fp_cvt16 = (csr_vtype[5:3] == 3'd1) &&
      (idex_ctrl_q.bext_op == VOP_FCVT) &&
      ((idex_imm_q[4:1] == 4'b0101) ||
       (idex_imm_q[4:1] == 4'b1000) ||
       (idex_imm_q[4:1] == 4'b1011));
  assign ex_fp_vec =
      ((idex_ctrl_q.bext_op >= VOP_FBIN) &&
       (idex_ctrl_q.bext_op <= VOP_FMVFS)) ||
      (idex_ctrl_q.vec && idex_ctrl_q.fp_rs1 &&
       !idex_ctrl_q.mem_read && !idex_ctrl_q.mem_write);
  assign ex_fp_rounds =
      (((idex_ctrl_q.bext_op == VOP_FBIN) ||
        (idex_ctrl_q.bext_op == VOP_FBINW)) &&
       (idex_imm_q[4:0] <= 5'd3)) ||
      (idex_ctrl_q.bext_op == VOP_FMACC) ||
      (idex_ctrl_q.bext_op == VOP_FMACCW) ||
      ((idex_ctrl_q.bext_op == VOP_FUNARY) &&
       (idex_imm_q[1:0] != 2'd1)) ||
      (((idex_ctrl_q.bext_op == VOP_FRED) ||
        (idex_ctrl_q.bext_op == VOP_FWRED)) &&
       (idex_imm_q[1:0] < 2'd2)) ||
      ((idex_ctrl_q.bext_op == VOP_FCVT) &&
       (idex_imm_q[2:0] < 3'd6));
  assign ex_fp_bad = ex_fp_vec &&
      ((csr_fs == 2'b00) || ((csr_vtype[5:3] < 3'd2) && !ex_fp_cvt16) ||
       (ex_fp_rounds && (csr_frm > 3'd4)));
  // vmv<nr>r.v register count (log2) for the vector unit.
  assign vec_wlmul = (idex_instr_q[19:15] == 5'd1) ? 3'd1 :
                     (idex_instr_q[19:15] == 5'd3) ? 3'd2 :
                     (idex_instr_q[19:15] == 5'd7) ? 3'd3 : 3'd0;
  // Vector LS legality in EX, by class (bext_op = VLS_*):
  // data EMUL in [1/8, 8] with group alignment; masked loads
  // may not overwrite v0. For indexed forms funct3 is the
  // index EEW and the data EEW is SEW; whole-register forms
  // align to the register count and must be unmasked.
  logic [2:0] ex_eew_code;
  logic signed [3:0] ex_emul_log2, ex_idx_emul_log2;
  logic ex_vls_bad;
  assign ex_eew_code = (idex_ctrl_q.funct3 == 3'b000) ? 3'd0 :
                       (idex_ctrl_q.funct3 == 3'b101) ? 3'd1 :
                       (idex_ctrl_q.funct3 == 3'b110) ? 3'd2 : 3'd3;
  always_comb begin
    ex_emul_log2 = (idex_ctrl_q.bext_op == VLS_INDEXED)
        ? ex_lmul_log2
        : (4'(signed'({1'b0, ex_eew_code})) -
           4'(signed'({1'b0, csr_vtype[5:3]})) + ex_lmul_log2);
    ex_idx_emul_log2 = 4'(signed'({1'b0, ex_eew_code})) -
                       4'(signed'({1'b0, csr_vtype[5:3]})) +
                       ex_lmul_log2;
  end
  always_comb begin
    logic signed [3:0] whole_log2;
    whole_log2 = (idex_instr_q[31:29] == 3'd1) ? 4'sd1 :
                 (idex_instr_q[31:29] == 3'd3) ? 4'sd2 :
                 (idex_instr_q[31:29] == 3'd7) ? 4'sd3 : 4'sd0;
    if (idex_ctrl_q.bext_op == VLS_MASK) begin
      ex_vls_bad = !idex_instr_q[25];  // vlm/vsm are unmasked-only
    end else if (idex_ctrl_q.bext_op == VLS_WHOLE) begin
      ex_vls_bad = !idex_instr_q[25] ||
                   align_bad(idex_rd_q, whole_log2);
    end else begin
      ex_vls_bad = (ex_emul_log2 > 4'sd3) ||
          (ex_emul_log2 < -4'sd3) ||
          // Segment span NFIELDS*EMUL must not exceed 8 regs.
          ((idex_instr_q[31:29] != 3'd0) &&
           (({1'b0, idex_instr_q[31:29]} + 4'd1) <<
            ((ex_emul_log2 < 0) ? 3'd0 : ex_emul_log2[2:0])) > 5'd8) ||
          align_bad(idex_rd_q, ex_emul_log2) ||
          ((idex_ctrl_q.bext_op == VLS_INDEXED) &&
           ((ex_idx_emul_log2 > 4'sd3) ||
            (ex_idx_emul_log2 < -4'sd3) ||
            align_bad(idex_instr_q[24:20], ex_idx_emul_log2))) ||
          (idex_ctrl_q.mem_read && !idex_instr_q[25] &&
           (idex_rd_q < (5'd1 << ((ex_emul_log2 < 0) ? 3'd0
                                                     : ex_emul_log2[2:0]))));
    end
  end
  assign vec_illegal = idex_ctrl_q.vec &&
      ((csr_vec_vs == 2'b00) ||
       // vmv<nr>r.v and whole-register transfers are legal
       // even with vill set.
       (!idex_ctrl_q.vset && csr_vtype[63] &&
        (idex_ctrl_q.bext_op != VOP_MVR) &&
        (idex_ctrl_q.bext_op != VLS_WHOLE)) ||
       (!idex_ctrl_q.vset && vec_align_bad) ||
       (!idex_ctrl_q.vset && ex_vec_bad) ||
       (!idex_ctrl_q.vset && ex_fp_bad) ||
       (!idex_ctrl_q.vset && ex_iota_overlap) ||
       (!idex_ctrl_q.vset && ex_vstart0_op && (csr_vstart != 64'd0)) ||
       ((idex_ctrl_q.mem_read || idex_ctrl_q.mem_write) && ex_vls_bad));
  assign vset_avl = (idex_ctrl_q.fpu_aux == 2'd1)
      ? {59'd0, idex_instr_q[19:15]} : ex_rs1;
  assign vset_vtype_raw = (idex_ctrl_q.fpu_aux == 2'd0)
      ? {53'd0, idex_instr_q[30:20]} :
      (idex_ctrl_q.fpu_aux == 2'd1)
      ? {54'd0, idex_instr_q[29:20]} : ex_rs2;
  assign vset_en = idex_valid_q && idex_ctrl_q.vset && !idex_exc_q &&
                   !vec_illegal && !trap_fire && !mem_exc && !mem_stall &&
                   !vec_ex_stall;

  // Banked VRF: three synchronous-read word ports and one
  // byte-masked write port, owned by the MEM vector LS
  // sequencer while a vector load/store is in MEM and by the
  // vector unit otherwise (the unit never runs then).
  logic          vrf_re_a, vrf_re_b, vrf_re_c, vrf_we;
  logic [7:0]    vrf_ra_a, vrf_ra_b, vrf_ra_c, vrf_wa, vrf_wbe;
  logic [63:0]   vrf_rd_a, vrf_rd_b, vrf_rd_c, vrf_wd;
  logic [511:0]  vec_v0;
  logic          vu_re_a, vu_re_b, vu_re_c, vu_we;
  logic          vu_ld_a, vu_ld_b, vu_ld_c;
  logic [7:0]    vu_ra_a, vu_ra_b, vu_ra_c, vu_wa, vu_wbe;
  logic [63:0]   vu_wd;
  logic          vls_re_a, vls_re_c, vls_vrf_we;
  logic [7:0]    vls_ra_a, vls_ra_c, vls_vrf_wa, vls_vrf_wbe;
  logic [63:0]   vls_vrf_wd;
  assign vrf_re_a = vls_is ? vls_re_a : vu_re_a;
  assign vrf_ra_a = vls_is ? vls_ra_a : vu_ra_a;
  assign vrf_re_b = vls_is ? 1'b0 : vu_re_b;
  assign vrf_ra_b = vu_ra_b;
  assign vrf_re_c = vls_is ? vls_re_c : vu_re_c;
  assign vrf_ra_c = vls_is ? vls_ra_c : vu_ra_c;
  assign vrf_we = vls_is ? vls_vrf_we : vu_we;
  assign vrf_wa = vls_is ? vls_vrf_wa : vu_wa;
  assign vrf_wbe = vls_is ? vls_vrf_wbe : vu_wbe;
  assign vrf_wd = vls_is ? vls_vrf_wd : vu_wd;
  // VRF output-register loads (VRF_OREG): the LS sequencer never
  // stalls a word in flight (it waits in VLS_RW), so it loads every
  // cycle; the vector unit drives its own.

  slop_vregfile u_vregfile (
      .clk_i     (clk_i),
      .re_a_i    (vrf_re_a),
      .raddr_a_i (vrf_ra_a),
      .rdata_a_o (vrf_rd_a),
      .re_b_i    (vrf_re_b),
      .raddr_b_i (vrf_ra_b),
      .rdata_b_o (vrf_rd_b),
      .re_c_i    (vrf_re_c),
      .raddr_c_i (vrf_ra_c),
      .rdata_c_o (vrf_rd_c),
      .ld_a_i    (vls_is || vu_ld_a),
      .ld_b_i    (vls_is || vu_ld_b),
      .ld_c_i    (vls_is || vu_ld_c),
      .v0_o      (vec_v0),
      .we_i      (vrf_we),
      .waddr_i   (vrf_wa),
      .wbe_i     (vrf_wbe),
      .wdata_i   (vrf_wd)
  );

  slop_vec u_vec (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .kill_i    (trap_take),
      .start_i   (vec_start),
      .ack_i     (!freeze && !mem_stall),
      .op_i      (idex_ctrl_q.bext_op),
      .form_i    (idex_ctrl_q.fpu_aux),
      .sew_i     (csr_vtype[5:3]),
      .vl_i      (csr_vl),
      .vstart_i  (csr_vstart),
      .vlmax_i   (vec_vlmax),
      .vta_i     (csr_vtype[6]),
      .vma_i     (csr_vtype[7]),
      .vm_i      (idex_instr_q[25]),
      .vs2_i     (idex_instr_q[24:20]),
      .vs1_i     (idex_instr_q[19:15]),
      .vd_i      (idex_rd_q),
      .nreg_i    (4'd1 << vec_wlmul),
      // FP vector .vf forms read the scalar from the FP
      // register file (NaN-box checked, vec_frs1); integer
      // .vx forms use the GPR value.
      .scalar_i  (idex_ctrl_q.fp_rs1 ? vec_frs1 : ex_rs1),
      .imm_i     (idex_imm_q),
      .vxrm_i    (csr_vxrm),
      .frm_i     (csr_frm),
      .ld_a_o    (vu_ld_a),
      .ld_b_o    (vu_ld_b),
      .ld_c_o    (vu_ld_c),
      .re_a_o    (vu_re_a),
      .raddr_a_o (vu_ra_a),
      .rdata_a_i (vrf_rd_a),
      .re_b_o    (vu_re_b),
      .raddr_b_o (vu_ra_b),
      .rdata_b_i (vrf_rd_b),
      .re_c_o    (vu_re_c),
      .raddr_c_o (vu_ra_c),
      .rdata_c_i (vrf_rd_c),
      .v0_i      (vec_v0),
      .we_o      (vu_we),
      .waddr_o   (vu_wa),
      .wbe_o     (vu_wbe),
      .wdata_o   (vu_wd),
      .busy_o    (vec_busy),
      .done_o    (vec_done),
      .scalar_o  (vec_scalar),
      .sat_o     (vec_sat),
      .fflags_o  (vec_fflags),
      .fpu_req_o    (vfpu_req),
      .fpu_strm_o   (vfpu_strm),
      .fpu_sdone_i  (vfpu_sdone),
      .mul_req_o    (vmul_req),
      .mul_sgn_o    (vmul_sgn),
      .mul_a_o      (vmul_a),
      .mul_b_o      (vmul_b),
      .mul_prod_i   (vmul_prod),
      .fpu_op_o     (vfpu_op),
      .fpu_fmt_d_o  (vfpu_fmt_d),
      .fpu_rm_o     (vfpu_rm),
      .fpu_a_o      (vfpu_a),
      .fpu_b_o      (vfpu_b),
      .fpu_c_o      (vfpu_c),
      .fpu_aux_o    (vfpu_aux),
      .fpu_done_i   (fpu_done),
      .fpu_result_i (fpu_result),
      .fpu_flags_i  (fpu_flags)
  );

  logic [63:0] bext_result;
  slop_bext u_bext (
      .op_i      (idex_ctrl_q.bext_op[5:0]),
      .a_i       (ex_rs1),
      .b_i       (idex_ctrl_q.alu_src_imm ? idex_imm_q : ex_rs2),
      .result_o  (bext_result)
  );

  // Multi-cycle M unit on the generic EX handshake (see
  // ex_mc_busy above); operands are sampled when it accepts.
  slop_muldiv_mc #(.COMB(MuldivComb), .MUL(0)) u_muldiv (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .req_i     (muldiv_req),
      .ack_i     (ex_advance),
      .kill_i    (trap_take),
      .funct3_i  (idex_ctrl_q.funct3),
      .word_op_i (idex_ctrl_q.word_op),
      .a_i       (ex_rs1),
      .b_i       (ex_rs2),
      .done_o    (muldiv_done),
      .result_o  (muldiv_result)
  );

  // While the vector unit holds EX, MEM and WB drain and its integer
  // multiplies use the stages (#112).
  // Multiplies move with the pipeline: sampled here, low half
  // ready in MEM, high half in WB.
  slop_mul_pipe u_mul (
      .clk_i     (clk_i),
      .en_i      (vec_busy || (!freeze && !mem_stall)),
      .mul_i     (vec_busy ? vmul_req : (idex_mul && !ex_hold)),
      .funct3_i  (vec_busy ? vmul_sgn : idex_ctrl_q.funct3[1:0]),
      .word_op_i (!vec_busy && idex_ctrl_q.word_op),
      .a_i       (vec_busy ? vmul_a : ex_rs1),
      .b_i       (vec_busy ? vmul_b : ex_rs2),
      .lo_o      (mul_lo),
      .hi_o      (mul_hi),
      .prod_o    (vmul_prod)
  );

  // Crypto, byte lookup and bit counting, at the same two points.
  slop_crypto_pipe u_crypto (
      .clk_i     (clk_i),
      .en_i      (!freeze && !mem_stall),
      .req_i     (idex_cry),
      .op_i      (idex_ctrl_q.bext_op[5:0]),
      .a_i       (ex_rs1),
      .b_i       (idex_ctrl_q.alu_src_imm ? idex_imm_q : ex_rs2),
      .lo_o      (cry_lo),
      .hi_o      (cry_hi)
  );

  // CSR execution in EX.
  assign csr_addr = idex_imm_q[11:0];
  assign csr_src = idex_ctrl_q.csr_imm ? {59'd0, idex_rs1_addr_q} : ex_rs1;
  always_comb begin
    unique case (idex_ctrl_q.funct3[1:0])
      2'b01:   csr_wdata = csr_src;                       // CSRRW(I)
      2'b10:   csr_wdata = csr_rmw_rdata | csr_src;       // CSRRS(I)
      default: csr_wdata = csr_rmw_rdata & ~csr_src;      // CSRRC(I)
    endcase
  end
  // !mem_stall: a CSR write must not commit while an older
  // instruction is parked in MEM (it could still page-fault).
  assign csr_wr_intent = (idex_ctrl_q.funct3[1:0] == 2'b01) ||
                         (idex_rs1_addr_q != 5'd0);
  assign csr_we = idex_valid_q && idex_ctrl_q.csr && !idex_exc_q &&
                  !trap_fire && !mem_exc && !mem_stall && !vec_ex_stall &&
                  !ex_ir_wait && csr_wr_intent;
  assign ex_csr_write = idex_valid_q && idex_ctrl_q.csr && !idex_exc_q &&
                        csr_wr_intent;
  assign sfence_fire = idex_valid_q &&
                       (idex_ctrl_q.sfence || idex_ctrl_q.hfence) &&
                       !idex_exc_q && !sys_illegal && !mem_stall;
  assign sys_op = idex_ctrl_q.mret   ? 3'd1 :
                  idex_ctrl_q.sret   ? 3'd2 :
                  idex_ctrl_q.wfi    ? 3'd3 :
                  idex_ctrl_q.sfence ? 3'd4 :
                  idex_ctrl_q.hfence ? (idex_ctrl_q.hfence_gvma ? 3'd6 : 3'd5) :
                  idex_ctrl_q.hlv    ? 3'd7 : 3'd0;
  assign ex_ret = idex_valid_q && (idex_ctrl_q.mret || idex_ctrl_q.sret) &&
                  !idex_exc_q && !sys_illegal;
  // FENCE.I (MISC-MEM funct3=001; decodes as a NOP) serializes
  // like SFENCE: younger instructions are refetched after it
  // has cleaned the D$ and invalidated the I$ in MEM.
  logic ex_fencei;
  assign ex_fencei = idex_valid_q && !idex_exc_q && !idex_rvc_q &&
                     (idex_instr_q[6:0] == 7'b0001111) &&
                     (idex_instr_q[14:12] == 3'b001);
  // SFENCE/HFENCE, FENCE.I and xRET serialize: redirect and flush.
  assign ex_serialize = ex_ret || ex_fencei ||
                        (idex_valid_q &&
                         (idex_ctrl_q.sfence || idex_ctrl_q.hfence) &&
                         !idex_exc_q && !sys_illegal);
  assign ex_illegal = (idex_ctrl_q.csr ? csr_illegal :
                      ((idex_ctrl_q.mret || idex_ctrl_q.sret ||
                        idex_ctrl_q.wfi || idex_ctrl_q.sfence ||
                        idex_ctrl_q.hfence || idex_ctrl_q.hlv) && sys_illegal)) ||
                      fp_illegal || vec_illegal;

  always_comb begin
    if (idex_ctrl_q.jal || idex_ctrl_q.jalr) ex_result = idex_pc_q + (idex_rvc_q ? 64'd2 : 64'd4);
    else if (idex_ctrl_q.vset)               ex_result = csr_vset_vl;
    else if (idex_ctrl_q.vec)                ex_result = vec_scalar;
    else if (idex_ctrl_q.csr)                ex_result = csr_rdata;
    else if (idex_ctrl_q.muldiv)             ex_result = muldiv_result;
    else if (idex_ctrl_q.fp_op)              ex_result = fpu_result;
    else if (idex_ctrl_q.bext)               ex_result = bext_result;
    else                                     ex_result = alu_result;
  end

  always_comb begin
    unique case (idex_ctrl_q.funct3)
      3'b000:  branch_taken = (ex_rs1 == ex_rs2);
      3'b001:  branch_taken = (ex_rs1 != ex_rs2);
      3'b100:  branch_taken = ($signed(ex_rs1) < $signed(ex_rs2));
      3'b101:  branch_taken = ($signed(ex_rs1) >= $signed(ex_rs2));
      3'b110:  branch_taken = (ex_rs1 < ex_rs2);
      3'b111:  branch_taken = (ex_rs1 >= ex_rs2);
      default: branch_taken = 1'b0;
    endcase
  end

  // With IALIGN=16 a control target is misaligned only if
  // bit 0 is set, which no encodable target can be (branch
  // and JAL immediates are even, JALR clears bit 0); the
  // check is retained in that form for completeness.
  logic jump_misalign;
  logic [63:0] jalr_target;
  assign jump_misalign = idex_valid_q && !idex_exc_q && !ex_illegal &&
      (idex_ctrl_q.jal || idex_ctrl_q.jalr ||
       (idex_ctrl_q.branch && branch_taken)) && redirect_pc[0];

  // IF went on at idex_ptgt_q (idex_pred_q) or at the next
  // instruction. A direct target cannot differ; a return's can.
  logic ex_taken, ex_mispredict;
  assign ex_taken = idex_ctrl_q.jal || idex_ctrl_q.jalr ||
                    (idex_ctrl_q.branch && branch_taken);
  assign ex_mispredict = (ex_taken != idex_pred_q) ||
                         (idex_ctrl_q.jalr && (jalr_target != idex_ptgt_q));
  assign jalr_target = (ex_rs1 + idex_imm_q) & ~64'd1;
  assign flush = idex_valid_q && !idex_exc_q && !ex_illegal &&
                 !jump_misalign && (ex_mispredict || ex_serialize);
  always_comb begin
    if (ex_ret)                  redirect_pc = xret_pc;
    else if (idex_ctrl_q.sfence || idex_ctrl_q.hfence || ex_fencei)
                                 redirect_pc = idex_pc_q + (idex_rvc_q ? 64'd2 : 64'd4);
    else if (idex_ctrl_q.jalr)   redirect_pc = jalr_target;
    else if (idex_ctrl_q.branch && !branch_taken)   // predicted taken
                                 redirect_pc = idex_pc_q + (idex_rvc_q ? 64'd2 : 64'd4);
    else                         redirect_pc = idex_pc_q + idex_imm_q;
  end

  always_comb begin
    ex_misalign = 1'b0;
    // Vector LS alignment is checked per element in MEM
    // (masked-off and vl=0 forms access nothing).
    if ((idex_ctrl_q.mem_read || idex_ctrl_q.mem_write) &&
        !idex_ctrl_q.vec) begin
      unique case (idex_ctrl_q.funct3[1:0])
        2'b01:   ex_misalign = alu_result[0];
        2'b10:   ex_misalign = |alu_result[1:0];
        2'b11:   ex_misalign = |alu_result[2:0];
        default: ex_misalign = 1'b0;
      endcase
    end
  end

  always_comb begin
    ex_gpa = idex_gpa_q;
    ex_gva = 1'b0;
    if (idex_exc_q) begin
      ex_exc = idex_valid_q;
      ex_cause = idex_cause_q;
      ex_tval = idex_tval_q;
    end else if (ex_illegal) begin
      ex_gpa = 64'd0;
      ex_exc = idex_valid_q;
      ex_cause = csr_virt_inst ? 64'd22 : CAUSE_ILLEGAL_INSTR;
      ex_tval = {32'd0, idex_instr_q};
    end else if (jump_misalign) begin
      ex_exc = 1'b1;
      ex_cause = 64'd0;  // instruction address misaligned
      ex_tval = redirect_pc;
    end else if (ex_misalign) begin
      ex_exc = idex_valid_q;
      ex_gva = idex_valid_q && idex_ctrl_q.hlv;
      ex_cause = idex_ctrl_q.mem_write ? CAUSE_STORE_MISALIGN
                                       : CAUSE_LOAD_MISALIGN;
      ex_tval = alu_result;
    end else begin
      ex_exc = 1'b0;
      ex_cause = 64'd0;
      ex_tval = 64'd0;
    end
  end

  // ------------------------------------------------------------
  // MEM stage
  // ------------------------------------------------------------
  logic [63:0] load_data;
  logic [63:0] mem_result;
  logic        data_access, data_xlate, mem_uses_port;
  logic        mem_pmp_fault, mem_trans_fault;
  logic        mem_gva;
  logic [63:0] mem_cause, mem_tval, mem_gpa;
  // Effective data-translation context in MEM. HLV/HSV run
  // as VS/VU (hstatus.SPVP) under vsatp + hgatp regardless of
  // the executing mode; MPRV does not affect them.
  logic [1:0]  eff_priv_mem;
  logic        eff_virt_mem;
  logic [63:0] d_satp_mux;
  logic        mmu_sum, mmu_mxr;
  assign eff_priv_mem = exmem_ctrl_q.hlv
      ? (csr_spvp ? 2'b01 : 2'b00) : eff_priv_data;
  assign eff_virt_mem = exmem_ctrl_q.hlv ? 1'b1 : dvirt;
  assign d_satp_mux = exmem_ctrl_q.hlv ? csr_vsatp : csr_satp;
  assign mmu_sum = exmem_ctrl_q.hlv ? csr_vs_sum : csr_sum;
  assign mmu_mxr = exmem_ctrl_q.hlv
      ? (csr_vs_mxr || csr_hs_mxr) : csr_mxr;

  // ---- Vector load/store sequencer (MEM) ----
  // All classes (unit-stride, strided, indexed, segment,
  // whole-register, mask, fault-only-first) step one element
  // (one field of a segment) at a time through the existing
  // MMU/PMP/data-port path, with no register-group snapshots:
  // index and store-data elements are read from the VRF word
  // ports in an RD cycle, the access happens in an ACC cycle
  // (held across translation misses), and each completed
  // load element is written straight back to the VRF with
  // byte enables. Segment loads buffer the fields of one
  // element and write them out after the last field, so a
  // fault never leaves a partial segment. Element addresses
  // advance by accumulation (no address multiplier); the
  // loop always starts at element 0 and skips elements below
  // vstart (and masked-off elements) at one cycle each,
  // without an access. On a fault the elements before it
  // are committed and vstart is set to the faulting index
  // (resumable traps); fault-only-first loads instead trim
  // vl and do not trap unless element 0 itself faults
  // (RVV 1.0 7.7). Whole-register transfers iterate bytes;
  // their vstart (in encoded-EEW elements) is scaled to
  // bytes on entry and back to elements on a fault.
  //
  // Packing (#111). A consecutive access (unit-stride, whole-register,
  // mask, fault-only-first; no segments) moves every element that lies
  // in the same 64-bit memory word and the same VRF word at once. The
  // first of them is active, so a page fault is that element's. A
  // packed access needs a cacheable word that the PMP allows as a
  // whole; if not (vls_unpack), nothing is accessed and the rest of
  // the instruction goes element by element, with exact device
  // accesses and exact PMP faults.
  // VLS_RW (VRF_OREG only): the cycle between an element's VRF
  // read in VLS_RD and its use in VLS_ACC (two-cycle VRF reads).
  localparam logic [1:0] VLS_RD = 2'd0, VLS_ACC = 2'd1, VLS_WO = 2'd2,
                         VLS_RW = 2'd3;
  logic        vls_done, vls_elem_done;
  logic        vls_whole, vls_strided, vls_indexed, vls_ff, vls_maskls;
  logic        vls_started_q;
  logic [1:0]  vls_ph_q, vls_ph;
  logic [9:0]  vls_i_q, vls_i, vls_vl10, vls_start10;
  logic [2:0]  vls_f_q, vls_f;
  logic [63:0] vls_ea_q, vls_ea;
  logic [63:0] vls_cur, vls_addr, vls_index, vls_step;
  logic [63:0] vls_vl_eff, vls_start_eff;
  logic        vls_vm_eff, vls_misalign, vls_ff_trim;
  logic        vls_in_range, vls_act, vls_last_field;
  logic [2:0]  vls_eew_code, vls_idx_eew;
  logic [63:0] vls_seg_q [8];
  assign vls_is = exmem_valid_q && !exmem_exc_q && exmem_ctrl_q.vec &&
                  (exmem_ctrl_q.mem_read || exmem_ctrl_q.mem_write);
  assign vls_whole = exmem_ctrl_q.bext_op == VLS_WHOLE;
  assign vls_strided = exmem_ctrl_q.bext_op == VLS_STRIDED;
  assign vls_indexed = exmem_ctrl_q.bext_op == VLS_INDEXED;
  assign vls_ff = exmem_ctrl_q.bext_op == VLS_FF;
  assign vls_maskls = exmem_ctrl_q.bext_op == VLS_MASK;
  assign vls_idx_eew = (exmem_ctrl_q.funct3 == 3'b000) ? 3'd0 :
                       (exmem_ctrl_q.funct3 == 3'b101) ? 3'd1 :
                       (exmem_ctrl_q.funct3 == 3'b110) ? 3'd2 : 3'd3;
  // Data EEW: bytes for whole-register, SEW for indexed.
  assign vls_eew_code = vls_whole ? 3'd0 :
                        vls_indexed ? csr_vtype[5:3] : vls_idx_eew;
  assign vls_vl_eff = vls_whole
      ? {54'd0, ({1'b0, exmem_vec_nf_q} + 4'd1), 6'd0}
      : vls_maskls ? ((csr_vl + 64'd7) >> 3) : csr_vl;
  // Whole-register transfers iterate bytes; vstart counts
  // elements of the encoded EEW, so it is scaled to bytes.
  assign vls_start_eff = !vls_whole ? csr_vstart :
      (csr_vstart >= 64'd512) ? 64'd512 : (csr_vstart << vls_idx_eew);
  assign vls_vm_eff = (vls_whole || vls_maskls) ? 1'b1 : exmem_vm_q;
  assign vls_vl10 = (vls_vl_eff > 64'd512) ? 10'd512 : vls_vl_eff[9:0];
  assign vls_start10 = (vls_start_eff > 64'd512) ? 10'd512
                                                 : vls_start_eff[9:0];
  // Effective sequencer state (initial values before the
  // first cycle of an instruction).
  assign vls_ph = vls_started_q ? vls_ph_q : VLS_RD;
  assign vls_i = vls_started_q ? vls_i_q : 10'd0;
  assign vls_f = vls_started_q ? vls_f_q : 3'd0;
  assign vls_ea = vls_started_q ? vls_ea_q : exmem_addr_q;
  assign vls_cur = {54'd0, vls_i};
  assign vls_in_range = vls_i < vls_vl10;
  assign vls_act = vls_in_range && (vls_i >= vls_start10) &&
                   (vls_vm_eff || vec_v0[vls_i[8:0]]);
  // Segments (nf>0, non-whole classes) iterate fields inside
  // each element; field f of element i lives in memory right
  // after field f-1 and in the register file at register
  // vd + f*EMUL, element i at EEW.
  logic        vls_seg;
  logic [3:0]  vls_nfields, vls_field_stride;
  logic signed [3:0] vls_emul_log2;
  assign vls_seg = !vls_whole && (exmem_vec_nf_q != 3'd0);
  assign vls_nfields = vls_seg
      ? ({1'b0, exmem_vec_nf_q} + 4'd1) : 4'd1;
  // EMUL for the destination group: (EEW/SEW)*LMUL.
  always_comb begin
    logic signed [3:0] lmul_log2;
    unique case (csr_vtype[2:0])
      3'd5: lmul_log2 = -4'sd3;
      3'd6: lmul_log2 = -4'sd2;
      3'd7: lmul_log2 = -4'sd1;
      default: lmul_log2 = 4'(signed'({1'b0, csr_vtype[2:0]}));
    endcase
    vls_emul_log2 = vls_maskls ? 4'sd0
        : (4'(signed'({1'b0, vls_eew_code})) -
           4'(signed'({1'b0, csr_vtype[5:3]})) + lmul_log2);
  end
  assign vls_field_stride =
      4'd1 << ((vls_emul_log2 < 0) ? 3'd0 : vls_emul_log2[2:0]);
  assign vls_last_field = ({1'b0, vls_f} == (vls_nfields - 4'd1));
  // VRF word addressing (element idx at width code w in the
  // group at register r; groups wrap mod 32 registers).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [7:0] vls_el_addr(
      input logic [4:0] r, input logic [9:0] idx, input logic [2:0] w);
    logic [12:0] bo;
    bo = 13'(idx) << w;
    vls_el_addr = {r, 3'b000} + bo[10:3];
  endfunction
  function automatic logic [2:0] vls_el_off(
      input logic [9:0] idx, input logic [2:0] w);
    logic [12:0] bo;
    bo = 13'(idx) << w;
    vls_el_off = bo[2:0];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  // Bytes moved up by n lanes, around the word.
  function automatic logic [63:0] vls_rotl(input logic [63:0] d,
                                           input logic [2:0] n);
    vls_rotl = 64'({d, d} >> (7'd64 - {1'b0, n, 3'b000}));
  endfunction
  function automatic logic [63:0] vls_ones(input logic [2:0] w);
    unique case (w)
      3'd0: vls_ones = 64'h0000_0000_0000_00ff;
      3'd1: vls_ones = 64'h0000_0000_0000_ffff;
      3'd2: vls_ones = 64'h0000_0000_ffff_ffff;
      default: vls_ones = 64'hffff_ffff_ffff_ffff;
    endcase
  endfunction
  logic [4:0] vls_freg;
  assign vls_freg = exmem_rd_q + 5'({1'b0, vls_f} * vls_field_stride);
  assign vls_re_a = vls_is && (vls_ph == VLS_RD) && vls_act && vls_indexed;
  assign vls_ra_a = vls_el_addr(exmem_vs2_q, vls_i, vls_idx_eew);
  assign vls_re_c = vls_is && (vls_ph == VLS_RD) && vls_act &&
                    exmem_ctrl_q.mem_write;
  assign vls_ra_c = vls_el_addr(vls_freg, vls_i, vls_eew_code);
  assign vls_index = (vrf_rd_a >> {vls_el_off(vls_i, vls_idx_eew), 3'b000}) &
                     vls_ones(vls_idx_eew);

  // ---- Element group of the current access ----
  // vls_lanes: VRF byte lanes of the active elements in the group that
  // starts at element vls_i; vls_n: elements it steps over. One element
  // unless the access is packed. Computed in RD, used from ACC on.
  logic        vls_pack, vls_slow_q, vls_pack_q, vls_unpack;
  logic [2:0]  vls_vo, vls_mo;
  logic [3:0]  vls_room, vls_n, vls_n_q, vls_adv;
  logic [7:0]  vls_v0b, vls_slot_act, vls_lanes, vls_lanes_q;
  assign vls_vo = vls_el_off(vls_i, vls_eew_code);
  assign vls_mo = vls_ea[2:0];
  assign vls_pack = !vls_seg && !vls_strided && !vls_indexed &&
                    !(vls_started_q && vls_slow_q) &&
                    (vls_eew_code != 3'd3) &&
                    !((vls_eew_code == 3'd1) && exmem_addr_q[0]) &&
                    !((vls_eew_code == 3'd2) && |exmem_addr_q[1:0]);
  // Bytes up to the end of the memory word or of the VRF word.
  assign vls_room = 4'd8 - {1'b0, (vls_mo > vls_vo) ? vls_mo : vls_vo};
  assign vls_n = vls_pack ? (vls_room >> vls_eew_code) : 4'd1;
  assign vls_v0b = vec_v0[{vls_i[8:3], 3'b000} +: 8];
  always_comb begin
    logic [9:0] idx;
    // Elements of the VRF word that holds element vls_i, by slot.
    for (int k = 0; k < 8; k++) begin
      unique case (vls_eew_code)
        3'd0: idx = {vls_i[9:3], 3'(k)};
        3'd1: idx = {vls_i[9:2], 2'(k)};
        3'd2: idx = {vls_i[9:1], 1'(k)};
        default: idx = vls_i;
      endcase
      vls_slot_act[k] = (idx < vls_vl10) && (idx >= vls_start10) &&
                        (vls_vm_eff || vls_v0b[idx[2:0]]);
    end
    for (int b = 0; b < 8; b++) begin
      vls_lanes[b] = vls_slot_act[3'(b) >> vls_eew_code] &&
          (vls_pack ? ((4'(b) >= {1'b0, vls_vo}) &&
                       (4'(b) < ({1'b0, vls_vo} + vls_room)))
                    : ((3'(b) >> vls_eew_code) == (vls_vo >> vls_eew_code)));
    end
  end
  // Elements passed when this group is done: all of them after an
  // access or if none is active, else one (up to the first active one).
  assign vls_adv = (vls_ph != VLS_RD) ? vls_n_q
                 : (vls_lanes == 8'd0) ? vls_n : 4'd1;
  assign vls_step = vls_strided ? exmem_vec_stride_q
                  : vls_seg ? ({60'd0, vls_nfields} << vls_eew_code)
                            : ({60'd0, vls_adv} << vls_eew_code);
  always_ff @(posedge clk_i) begin
    if (vls_ph == VLS_RD) begin
      vls_lanes_q <= vls_lanes;
      vls_n_q <= vls_n;
      vls_pack_q <= vls_pack;
    end
  end
  assign vls_addr = (vls_indexed ? (exmem_addr_q + vls_index) : vls_ea) +
                    ({61'd0, vls_f} << vls_eew_code);
  logic [63:0] mem_va;
  logic        vls_acc;
  assign vls_acc = vls_is && (vls_ph == VLS_ACC);
  assign mem_va = vls_is ? vls_addr : exmem_addr_q;
  assign vls_misalign = vls_acc &&
      (((vls_eew_code == 3'd1) && vls_addr[0]) ||
       ((vls_eew_code == 3'd2) && |vls_addr[1:0]) ||
       ((vls_eew_code == 3'd3) && |vls_addr[2:0]));
  // VRF lane 0 of the element group is memory lane vls_rot.
  logic [2:0]  vls_rot;
  logic [7:0]  vls_be;
  assign vls_rot = vls_addr[2:0] - vls_vo;
  assign vls_be = 8'({vls_lanes_q, vls_lanes_q} >> (4'd8 - {1'b0, vls_rot}));
  assign vls_unpack = vls_acc && vls_pack_q && mmu_d_ok &&
      (!pmp_allow_data ||
       !pma_cacheable(mmu_d_pa, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE));
  assign vls_elem_done = vls_acc && !vls_misalign && !vls_unpack &&
                         mmu_d_ok && pmp_allow_data &&
                         !(|mmu_d_pa[63:56]) && mem_port_done;
  // Fault-only-first: a fault after at least one completed
  // element trims vl to the faulting index, no trap.
  logic vls_fault_raw;
  assign vls_fault_raw = vls_is &&
      (mem_trans_fault || mem_pmp_fault || vls_misalign);
  // RVV 1.0 7.7: only a fault on element 0 traps; a fault on
  // any later element (even if element 0 was masked off or
  // below vstart) trims vl to that index.
  assign vls_ff_trim = vls_ff && vls_fault_raw && (vls_cur != 64'd0);
  assign vls_done = vls_is &&
                    (vls_ff_trim || ((vls_ph == VLS_RD) && !vls_in_range));
  logic vls_fault;
  assign vls_fault = vls_fault_raw && !vls_ff_trim;
  // Load data write-back: one element group per completed access,
  // or the buffered fields of a segment in the write-out
  // phase. Never while an older instruction traps.
  logic [63:0] vls_ld_wd;
  assign vls_ld_wd = vls_rotl(drsp_rdata_i, 3'd0 - vls_rot);
  always_comb begin
    vls_vrf_we = 1'b0;
    vls_vrf_wd = vls_ld_wd;
    if (vls_is && exmem_ctrl_q.mem_read && !trap_fire) begin
      if (vls_ph == VLS_WO) begin
        vls_vrf_we = 1'b1;
        vls_vrf_wd = vls_seg_q[vls_f];
      end else if (vls_elem_done && !vls_seg) begin
        vls_vrf_we = 1'b1;
      end
    end
    vls_vrf_wa = vls_el_addr(vls_freg, vls_i, vls_eew_code);
    vls_vrf_wbe = vls_lanes_q;
  end

  // The sequence ends with the instruction leaving MEM. FPGA_TIMING
  // (#53): an element can be held in ACC while its translation is
  // looked up (mmu_d_* registered); a fault or trim seen then ends the
  // sequence only once the translation resolves and MEM moves on
  // (main's sequencer would restart at element 0 meanwhile).
  // Off: main's condition as written (same netlist as main).
  logic vls_clear;
  if (FPGA_TIMING) begin : g_vls_end
    logic vls_end;
    assign vls_end = (vls_done || vls_fault) &&
                     !(data_xlate && !mmu_d_ok && !mmu_d_fault);
    assign vls_clear = !vls_is || vls_end || trap_fire;
  end else begin : g_vls_end_off
    assign vls_clear = !vls_is || vls_done || vls_fault || trap_fire;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      vls_started_q <= 1'b0;
      vls_ph_q <= VLS_RD;
      vls_f_q <= 3'd0;
      vls_i_q <= 10'd0;
      vls_ea_q <= 64'd0;
      vls_slow_q <= 1'b0;
    end else if (vls_clear) begin
      vls_started_q <= 1'b0;
      vls_slow_q <= 1'b0;
      vls_ph_q <= VLS_RD;
      vls_f_q <= 3'd0;
    end else begin
      vls_started_q <= 1'b1;
      vls_ph_q <= vls_ph;
      vls_f_q <= vls_f;
      vls_i_q <= vls_i;
      vls_ea_q <= vls_ea;
      unique case (vls_ph)
        VLS_RD: begin
          if (vls_act) begin
            vls_ph_q <= (VRF_OREG && (vls_re_a || vls_re_c)) ? VLS_RW : VLS_ACC;
          end else begin
            vls_i_q <= vls_i + 10'(vls_adv);  // skip
            vls_ea_q <= vls_ea + vls_step;
          end
        end
        VLS_ACC: begin
          if (vls_elem_done) begin
            if (!vls_last_field) begin
              vls_f_q <= vls_f + 3'd1;
              vls_ph_q <= VLS_RD;
            end else if (vls_seg && exmem_ctrl_q.mem_read) begin
              vls_f_q <= 3'd0;
              vls_ph_q <= VLS_WO;
            end else begin
              vls_f_q <= 3'd0;
              vls_ph_q <= VLS_RD;
              vls_i_q <= vls_i + 10'(vls_adv);
              vls_ea_q <= vls_ea + vls_step;
            end
          end else if (vls_unpack) begin
            vls_slow_q <= 1'b1;
            vls_ph_q <= VLS_RD;
          end
        end
        VLS_RW: vls_ph_q <= VLS_ACC;
        default: begin  // VLS_WO
          if (!vls_last_field) begin
            vls_f_q <= vls_f + 3'd1;
          end else begin
            vls_f_q <= 3'd0;
            vls_ph_q <= VLS_RD;
            vls_i_q <= vls_i + 10'd1;
            vls_ea_q <= vls_ea + vls_step;
          end
        end
      endcase
    end
  end
  // Segment field buffer (no reset needed: written before read).
  always_ff @(posedge clk_i) begin
    if (vls_elem_done && vls_seg && exmem_ctrl_q.mem_read) begin
      vls_seg_q[vls_f] <= vls_ld_wd;
    end
  end

  // A translation miss parks the access in MEM (pipeline hold);
  // a translation fault or a PMP denial on the PA excepts it.
  assign data_access = exmem_valid_q && !exmem_exc_q &&
                       (exmem_ctrl_q.mem_read || exmem_ctrl_q.mem_write) &&
                       (!vls_is || vls_acc);
  // Accesses that need their translation. A misaligned vector element
  // traps without it (misaligned ranks above page and access faults):
  // it neither waits for a walk (the off sequencer would restart at
  // element 0 meanwhile and never get there, #79) nor starts one, whose
  // A/D update would mark a page for a store never performed (#80).
  assign data_xlate = data_access && !vls_misalign;
  assign mem_trans_fault = data_access && mmu_d_fault;
  assign mmu_d_ok = mmu_d_xl && pmp_rdy[1];
  // PMP denial, or a physical address outside the 56-bit map.
  assign mem_pmp_fault = data_access && mmu_d_ok &&
                         (!pmp_allow_data || |mmu_d_pa[63:56]) &&
                         !vls_unpack;
  assign mem_uses_port = data_access && mmu_d_ok && !mem_pmp_fault &&
                         !vls_misalign && !vls_unpack;

  // ---- Data-port controller ----
  // One request in flight, owned by MEM or by the page-table
  // walker (dq_walk_q). MEM has priority; the walker only gets
  // the port while MEM does not need it, except for an A/D
  // update (walk_lock: from the leaf PTE read to its write-back
  // the walker keeps the port, so an older store to that PTE
  // cannot land in between and be overwritten). A MEM access issues
  // only when no older instruction is trapping (trap_fire) so it
  // always completes; a walker request abandoned by an MMU
  // flush/abort, or by the MMU itself (walk_abandon: a data miss
  // preempting a fetch walk, a G-stage GPA-width fault), is marked
  // stale (dq_drop_q) and its response is swallowed. AMOs are a
  // LOAD (value saved in amo_rdata_q) then a STORE of the combined
  // value; the port stays MEM's between the two. A failing SC
  // performs no access. FENCE.I issues a CLEAN (D$ write-back) and
  // invalidates the I$ on its response.
  logic        dq_pend_q, dq_walk_q, dq_drop_q;
  logic        amo_wr_q;        // AMO read phase done; write next
  logic [63:0] amo_rdata_q;
  logic        exmem_fencei_q;
  logic        mem_fencei, mem_needs_port, mem_issue, mem_rsp;
  logic        mem_write_phase, walk_issue, walk_skip, walk_rsp;
  logic        sc_success;
  assign mem_fencei = exmem_valid_q && !exmem_exc_q && exmem_fencei_q;
  assign mem_needs_port = (mem_uses_port &&
                           !(exmem_ctrl_q.sc && !sc_success)) ||
                          mem_fencei;
  assign mem_write_phase = exmem_ctrl_q.mem_write &&
                           (!exmem_ctrl_q.amo || amo_wr_q);
  assign mem_issue = mem_needs_port && !walk_lock && !dq_pend_q &&
                     !trap_fire && !freeze;
  // A response with nothing in flight answers the request MEM presents
  // in this very cycle (a look-ahead hit; never the walker's).
  assign mem_rsp = drsp_valid_i && !(dq_pend_q && dq_walk_q);
  // The final (or only) phase of MEM's access responds.
  assign mem_port_done = mem_rsp && (!exmem_ctrl_q.amo || amo_wr_q);
  // Walker: PMP-denied PTE accesses complete at once with no
  // memory access (the MMU turns them into access faults).
  // The data-port payload is MEM's when MEM issues. FPGA_TIMING (#53)
  // step 6: it is MEM's whenever MEM holds a translated data access
  // or FENCE.I (from flops), so the request address no longer waits
  // for MEM's PMP verdict and port arbitration; the walker then waits
  // a cycle while MEM holds an access it does not issue (PMP denial,
  // misaligned element, failing SC), which leaves MEM that cycle.
  // The walker's A/D lock (walk_lock, from MMU state flops) overrides
  // it: MEM waits for the write-back (mem_issue), so the payload is
  // the walker's for the whole lock and the walker never waits on MEM.
  // Unmasked, a FENCE.I in MEM during the lock hangs the core (a
  // translated access leaves the walker the replay cycle after each
  // grant; FENCE.I has no translation): ptw_lock_fencei_directed.
  logic mem_port_sel;
  if (FPGA_TIMING) begin : g_port_sel
    assign mem_port_sel = ((data_access && mmu_d_ok) || mem_fencei) &&
                          !walk_lock;
  end else begin : g_port_sel_off
    assign mem_port_sel = mem_issue;
  end
  assign walk_issue = walk_req && pmp_rdy[2] && pmp_allow_walk && !dq_pend_q &&
                      (!mem_needs_port || walk_lock) && !trap_fire && !freeze &&
                      !(FPGA_TIMING && mem_port_sel);
  assign walk_skip = walk_req && pmp_rdy[2] && !pmp_allow_walk && !dq_pend_q &&
                     (!mem_needs_port || walk_lock) && !trap_fire && !freeze;
  assign walk_rsp = drsp_valid_i && dq_pend_q && dq_walk_q && !dq_drop_q;
  assign walk_grant = walk_skip || walk_rsp;
  assign dreq_valid_o = mem_issue || walk_issue;
  assign dreq_may_o = data_access || mem_fencei || walk_req;
  assign dreq_fast_o = mem_port_sel;

  // D$ look-ahead (#110). Normally EX's access, captured by the D$ as
  // the instruction moves to MEM. While MEM keeps the pipeline for
  // itself it names MEM's own next access: a vector element about to
  // be accessed (RD with elements left, RW), or an AMO's write phase
  // during its read phase. The set index lies inside the page offset,
  // so the virtual address is enough.
  logic        pre_vls, pre_amo;
  logic [11:0] pre_ex_addr;
  assign pre_vls = vls_is && (((vls_ph == VLS_RD) && vls_in_range) ||
                              (vls_ph == VLS_RW));
  assign pre_amo = data_access && exmem_ctrl_q.amo && !amo_wr_q;
  assign pre_ex_addr = ex_rs1[11:0] + idex_imm_q[11:0];
  assign dpre_valid_o = pre_vls || pre_amo ||
                        (idex_valid_q && !idex_exc_q &&
                         (idex_ctrl_q.mem_read || idex_ctrl_q.mem_write));
  assign dpre_load_o = pre_vls ? exmem_ctrl_q.mem_read
                     : !pre_amo && idex_ctrl_q.mem_read && !idex_ctrl_q.sc;
  assign dpre_addr_o = (pre_vls || pre_amo) ? mem_va[11:0] : pre_ex_addr;
  assign fencei_block = mem_fencei;
  assign icache_inval_o = mem_fencei && mem_rsp;

  // MEM stalls on a translation miss, on its own port access
  // until the final response, and while a vector LS sequences.
  assign mem_stall = (data_xlate && !mmu_d_ok && !mmu_d_fault) ||
                     (mem_needs_port && !vls_is && !mem_port_done) ||
                     (vls_is && !vls_done && !vls_fault);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dq_pend_q <= 1'b0;
      dq_walk_q <= 1'b0;
      dq_drop_q <= 1'b0;
      amo_wr_q <= 1'b0;
      amo_rdata_q <= 64'd0;
    end else begin
      if (drsp_valid_i) begin
        dq_pend_q <= 1'b0;
        dq_drop_q <= 1'b0;
      end
      if (dreq_valid_o && dreq_ready_i && !drsp_valid_i) begin
        dq_pend_q <= 1'b1;
        dq_walk_q <= !mem_issue;
        dq_drop_q <= 1'b0;
      end
      // MMU flush/abort kills the walk that owns the port, and the
      // MMU abandons a walk itself (walk_abandon) when a data miss
      // preempts a fetch walk or a G-stage GPA is too wide. A
      // walker read in flight, or issued in this cycle (the data
      // miss frees the port in the cycle it preempts), then belongs
      // to no walk: dropping it keeps the next walk (the preempting
      // data walk) from taking it as its own PTE.
      if ((sfence_fire || trap_take || walk_abandon) &&
          ((dq_pend_q && dq_walk_q && !drsp_valid_i) ||
           (walk_issue && dreq_ready_i))) begin
        dq_drop_q <= 1'b1;
      end
      if (mem_rsp && exmem_ctrl_q.amo && !amo_wr_q) begin
        amo_wr_q <= 1'b1;
        amo_rdata_q <= drsp_rdata_i;
      end else if (mem_port_done) begin
        amo_wr_q <= 1'b0;
      end
    end
  end

  // A MEM access in flight is never abandoned: nothing older can
  // trap while it waits (WB is frozen behind mem_stall).
`ifndef SYNTHESIS
  // Low until reset: pre-reset state is arbitrary under
  // +verilator+rand+reset+2. A plain always, not always_ff, so the
  // initial block may also write it (IEEE 1800 9.2.2.4: an
  // always_ff variable has no other writer; a declaration
  // initialiser trips Verilator's PROCASSINIT instead).
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
  a_mem_kept: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (dq_pend_q && !dq_walk_q) |-> (!trap_take && mem_needs_port))
    else $error("core: MEM data access abandoned in flight");
  a_port_sel: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      dreq_valid_o |-> (mem_port_sel == mem_issue))
    else $error("core: data-port payload owner differs from the issuing side");
  a_drsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      drsp_valid_i |-> (dq_pend_q || (mem_issue && dreq_ready_i)))
    else $error("core: data response with no request");
  a_tb_cached: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      tb_alloc |->
      pma_cacheable(mmu_if_pa, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE))
    else $error("core: uncached code in the target buffer");
  a_vl_max: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (!vls_ff_trim || (vls_cur <= 64'd512)) && (csr_vset_vl <= 64'd512))
    else $error("core: vl above VLMAX");
  a_vmul: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      vmul_req |-> !mem_stall && !exmem_valid_q && !memwb_mulh_q)
    else $error("core: vector multiply while older instructions use the multiplier");
  // No instruction in EX reads a result that is still in slop_mul_pipe
  // or slop_crypto_pipe. chk_uses_q: the registers it reads.
  logic [1:0] chk_uses_q;
  always_ff @(posedge clk_i)
    if (!freeze && !mem_stall && !ex_hold)
      chk_uses_q <= is_from1 ? {id1_uses_rs2, id1_uses_rs1} : {id_uses_rs2, id_uses_rs1};
  a_mul_fwd: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (idex_valid_q && !idex_exc_q) |->
      !((exmem_mul || exmem_cry) &&
        f_hit(chk_uses_q, idex_rs1_addr_q, idex_rs2_addr_q, exmem_rd_q)) &&
      !(wb_write && (memwb_mulh_q || memwb_cryh_q) &&
        f_hit(chk_uses_q, idex_rs1_addr_q, idex_rs2_addr_q, memwb_rd_q)))
    else $error("core: a result still in a pipelined unit was needed in EX");
  a_vls_pack: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (mem_issue && vls_is && vls_pack_q) |->
      ((dreq_be_o != 8'd0) && dreq_be_o[mem_va[2:0]] &&
       pma_cacheable(dreq_addr_o, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE)))
    else $error("core: packed vector access outside cacheable memory or its lanes");
  a_pre_addr: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (idex_valid_q && !idex_exc_q &&
       (idex_ctrl_q.mem_read || idex_ctrl_q.mem_write)) |->
      (pre_ex_addr == alu_result[11:0]))
    else $error("core: look-ahead address differs from EX's");
  a_lane1: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (!ifid1_valid_q || ifid_valid_q) && (!idex1_valid_q || idex_valid_q) &&
      (!exmem1_valid_q || exmem_valid_q) && (!memwb1_valid_q || memwb_valid_q))
    else $error("slop_core: lane 1 valid without lane 0");
  a_lane1_hold: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      idex1_valid_q |-> !ex_hold)
    else $error("slop_core: EX holds with a pair in it");
  a_lane1_waw: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (wb_write && wb1_write && (memwb_rd_q != 5'd0)) |-> (memwb_rd_q != memwb1_rd_q))
    else $error("slop_core: both lanes write one register");
  logic [1:0] chk_uses1;
  assign chk_uses1 = {!idex1_src_imm_q,
                      !idex1_a_pc_q && (idex1_alu_op_q != slop_pkg::ALU_COPY_B)};
  a_lane1_mul: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      idex1_valid_q |->
      !((exmem_mul || exmem_cry) &&
        f_hit(chk_uses1, idex1_rs1_addr_q, idex1_rs2_addr_q, exmem_rd_q)) &&
      !(wb_write && (memwb_mulh_q || memwb_cryh_q) &&
        f_hit(chk_uses1, idex1_rs1_addr_q, idex1_rs2_addr_q, memwb_rd_q)))
    else $error("slop_core: lane 1 reads a result still in a pipelined unit");
  a_page: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (pg_ok && mmu_if_ok && !straddle_q) |-> pmp_allow_fetch)
    else $error("slop_core: page verdict allows a word the PMP refuses");
  a_ireq: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (ireq_valid_o && ireq_ready_i) |-> (!ifq_pend_q || irsp_valid_i))
    else $error("slop_core: fetch request accepted over an unanswered one");
  a_irsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      irsp_valid_i |-> ifq_pend_q)
    else $error("core: fetch response with no request");
  // The walker takes only the response to its own request: when a
  // response reaches it (walk_rsp) it still presents the PTE
  // address and kind it issued. A walk that takes the read of a
  // walk it replaced (issue #73) fails here.
  /* verilator coverage_off */
  logic [63:0] chk_walk_addr_q;
  logic        chk_walk_we_q;
  always_ff @(posedge clk_i) begin
    if (walk_issue && dreq_ready_i) begin
      chk_walk_addr_q <= walk_addr;
      chk_walk_we_q <= walk_we;
    end
  end
  /* verilator coverage_on */
  a_walk_rsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      walk_rsp |-> ((walk_addr == chk_walk_addr_q) &&
                    (walk_we == chk_walk_we_q)))
    else $error("core: walker took the response to another walk's request");
  // Stronger, at every cycle: a walker request still live on the
  // port (in flight, not dropped) belongs to the walk the walker
  // is doing now. A walk that moves off its PTE without arming
  // dq_drop_q fails here at once, whether or not a later walk
  // takes the response.
  a_walk_live: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (dq_pend_q && dq_walk_q && !dq_drop_q) |->
      (walk_req && (walk_addr == chk_walk_addr_q) &&
       (walk_we == chk_walk_we_q)))
    else $error("core: walker left a live PTE request without dropping it");
  // The A/D lock never splits an AMO's read and write.
  a_walk_lock_amo: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      walk_lock |-> !amo_wr_q)
    else $error("core: walker A/D lock inside an AMO");
`endif

  logic [63:0] mem_rdata;  // (load_shifted is forward-declared)
  logic        res_valid_q;
  logic [63:0] res_pa_q;
  logic        res_is_d_q;  // reserved access size: 1 = 8B, 0 = 4B
  assign mem_rdata = amo_wr_q ? amo_rdata_q : drsp_rdata_i;
  assign load_shifted = mem_rdata >> {mem_va[2:0], 3'b000};

  // AMO read-modify-write in MEM: the write phase combines the
  // value saved from the read phase with rs2.
  logic [63:0] eff_store_data, amo_old;
  assign amo_old = amo_rdata_q >> {mem_va[2:0], 3'b000};
  always_comb begin
    logic [31:0] a32, b32, r32;
    logic [63:0] r64;
    a32 = amo_old[31:0];
    b32 = exmem_store_data_q[31:0];
    unique case (exmem_ctrl_q.amo_op)
      5'b00000: begin  // AMOADD
        r32 = a32 + b32;
        r64 = amo_old + exmem_store_data_q;
      end
      5'b00100: begin  // AMOXOR
        r32 = a32 ^ b32;
        r64 = amo_old ^ exmem_store_data_q;
      end
      5'b01000: begin  // AMOOR
        r32 = a32 | b32;
        r64 = amo_old | exmem_store_data_q;
      end
      5'b01100: begin  // AMOAND
        r32 = a32 & b32;
        r64 = amo_old & exmem_store_data_q;
      end
      5'b10000: begin  // AMOMIN
        r32 = ($signed(a32) < $signed(b32)) ? a32 : b32;
        r64 = ($signed(amo_old) < $signed(exmem_store_data_q))
              ? amo_old : exmem_store_data_q;
      end
      5'b10100: begin  // AMOMAX
        r32 = ($signed(a32) > $signed(b32)) ? a32 : b32;
        r64 = ($signed(amo_old) > $signed(exmem_store_data_q))
              ? amo_old : exmem_store_data_q;
      end
      5'b11000: begin  // AMOMINU
        r32 = (a32 < b32) ? a32 : b32;
        r64 = (amo_old < exmem_store_data_q)
              ? amo_old : exmem_store_data_q;
      end
      5'b11100: begin  // AMOMAXU
        r32 = (a32 > b32) ? a32 : b32;
        r64 = (amo_old > exmem_store_data_q)
              ? amo_old : exmem_store_data_q;
      end
      default: begin  // AMOSWAP
        r32 = b32;
        r64 = exmem_store_data_q;
      end
    endcase
    eff_store_data = exmem_ctrl_q.amo
        ? ((exmem_ctrl_q.funct3 == 3'b010) ? {32'd0, r32} : r64)
        : exmem_store_data_q;
  end
  // "Reserve exactly enough to cover the access": an SC
  // succeeds iff its whole access lies within the LR's range.
  assign sc_success = res_valid_q && (res_pa_q == mmu_d_pa) &&
                      (res_is_d_q || (exmem_ctrl_q.funct3 == 3'b010));

  // Size of the MEM access (0: 1 byte .. 3: 8 bytes): the vector
  // element width or the scalar funct3; also the PMP check width.
  logic [1:0] mem_size_code;
  assign mem_size_code = vls_is ? vls_eew_code[1:0] : exmem_ctrl_q.funct3[1:0];
  // PMP checks both words of an 8-byte access. Whole-register loads
  // with EEW=64 move bytes but their elements are 8-byte accesses: the
  // first byte of each element (base 8-byte aligned) is checked as the
  // whole element, so a split element faults there (tval = element
  // address, vstart = its index), as on Spike and Sail. A misaligned
  // base keeps per-byte checks (a misaligned element may be split).
  // FPGA_TIMING (#53): the element's byte offset comes from mmu_d_pa
  // (mt_q, flops) instead of mem_va (the vls_addr adder), so the PMP
  // check still starts from flops. The page offset is the same in the
  // VA and the PA, and the PMP verdict is only used with mmu_d_ok, when
  // mt_q is MEM's own translation (g_dreg's check).
  logic pmp_wide_data, pmp_el_off0;
  if (FPGA_TIMING) begin : g_pmp_wide
    assign pmp_el_off0 = (mmu_d_pa[2:0] == 3'd0);
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
      if (chk_armed && data_access && mmu_d_ok && (mmu_d_pa[2:0] != mem_va[2:0]))
        $error("slop_core: registered PA byte offset differs from MEM's VA");
    end
`endif
  end else begin : g_pmp_wide_off
    assign pmp_el_off0 = (mem_va[2:0] == 3'd0);
  end
  // A packed access is checked as the 8-byte word it reads or writes.
  assign pmp_wide_data = (mem_size_code == 2'b11) || (vls_acc && vls_pack_q) ||
      (vls_is && vls_whole && (vls_idx_eew == 3'd3) &&
       (exmem_addr_q[2:0] == 3'd0) && pmp_el_off0);

  // Data-port request payload. be names the accessed lanes for
  // loads too (an uncached I/O load sees its exact width).
  always_comb begin
    logic [7:0]  be;
    logic [63:0] wdata;
    unique case (mem_size_code)
      2'b00: begin
        be = 8'h01 << mem_va[2:0];
        wdata = {8{eff_store_data[7:0]}};
      end
      2'b01: begin
        be = 8'h03 << {mem_va[2:1], 1'b0};
        wdata = {4{eff_store_data[15:0]}};
      end
      2'b10: begin
        be = 8'h0F << {mem_va[2], 2'b00};
        wdata = {2{eff_store_data[31:0]}};
      end
      default: begin
        be = 8'hFF;
        wdata = eff_store_data;
      end
    endcase
    if (vls_is) begin
      // Store data read from the VRF in RD.
      be = vls_be;
      wdata = vls_rotl(vrf_rd_c, vls_rot);
    end
    if (!mem_port_sel) begin
      // PTE read, or A/D writeback of the leaf PTE.
      dreq_addr_o = walk_addr;
      dreq_op_o = walk_we ? DOP_STORE : DOP_LOAD;
      dreq_be_o = 8'hFF;
      dreq_wdata_o = walk_wdata;
    end else if (mem_fencei) begin
      dreq_addr_o = 64'd0;
      dreq_op_o = DOP_CLEAN;
      dreq_be_o = 8'h00;
      dreq_wdata_o = 64'd0;
    end else begin
      dreq_addr_o = mmu_d_pa;
      dreq_op_o = mem_write_phase ? DOP_STORE : DOP_LOAD;
      dreq_be_o = be;
      dreq_wdata_o = wdata;
    end
  end

  always_comb begin
    unique case (exmem_ctrl_q.funct3)
      3'b000:  load_data = {{56{load_shifted[7]}}, load_shifted[7:0]};
      3'b001:  load_data = {{48{load_shifted[15]}}, load_shifted[15:0]};
      3'b010:  load_data = {{32{load_shifted[31]}}, load_shifted[31:0]};
      3'b011:  load_data = load_shifted;
      3'b100:  load_data = {56'd0, load_shifted[7:0]};
      3'b101:  load_data = {48'd0, load_shifted[15:0]};
      3'b110:  load_data = {32'd0, load_shifted[31:0]};
      default: load_data = 64'd0;
    endcase
  end

  assign mem_result = exmem_ctrl_q.sc ? (sc_success ? 64'd0 : 64'd1)
                    : exmem_ctrl_q.mem_read ?
                        ((exmem_ctrl_q.fp_rd && !exmem_ctrl_q.fmt_d) ?
                            {32'hFFFF_FFFF, load_shifted[31:0]} :
                            load_data)
                    : exmem_result_q;

  // LR/SC reservation (physical address + access size). Set
  // by a completing LR; cleared by any SC attempt, by a
  // store/AMO overlapping the reserved bytes, and on traps.
  logic        mem_completes;
  logic [63:0] store_end, res_end;
  assign mem_completes = data_access && !mem_stall && !mem_exc && !freeze;
  assign store_end = mmu_d_pa + (64'd1 << exmem_ctrl_q.funct3[1:0]);
  assign res_end = res_pa_q + (res_is_d_q ? 64'd8 : 64'd4);
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      res_valid_q <= 1'b0;
      res_pa_q <= 64'd0;
      res_is_d_q <= 1'b0;
    end else if (trap_take) begin
      res_valid_q <= 1'b0;
    end else if (mem_completes) begin
      if (exmem_ctrl_q.lr) begin
        res_valid_q <= 1'b1;
        res_pa_q <= mmu_d_pa;
        res_is_d_q <= (exmem_ctrl_q.funct3 == 3'b011);
      end else if (exmem_ctrl_q.sc) begin
        res_valid_q <= 1'b0;
      end else if (exmem_ctrl_q.mem_write && res_valid_q &&
                   (mmu_d_pa < res_end) && (res_pa_q < store_end)) begin
        res_valid_q <= 1'b0;
      end
    end
  end
  always_comb begin
    if (exmem_exc_q) begin
      mem_exc = exmem_valid_q;
      mem_gva = exmem_gva_q;
      mem_cause = exmem_cause_q;
      mem_tval = exmem_tval_q;
      mem_gpa = exmem_gpa_q;
    end else if (vls_misalign && !vls_ff_trim) begin
      mem_exc = 1'b1;
      mem_gva = 1'b0;
      mem_cause = exmem_ctrl_q.mem_write ? 64'd6 : 64'd4;
      mem_tval = mem_va;
      mem_gpa = 64'd0;
    end else if (mem_trans_fault && !vls_ff_trim) begin
      mem_exc = 1'b1;
      mem_gva = exmem_ctrl_q.hlv;
      mem_cause = exmem_ctrl_q.mem_write
          ? (mmu_d_fault_guest ? 64'd23 :
             mmu_d_fault_page ? 64'd15 : 64'd7)
          : (mmu_d_fault_guest ? 64'd21 :
             mmu_d_fault_page ? 64'd13 : 64'd5);
      mem_tval = mem_va;  // faulting VA (element addr for VLS)
      mem_gpa = mmu_d_fault_gpa;
    end else if (mem_pmp_fault && !vls_ff_trim) begin
      mem_exc = 1'b1;
      mem_gva = exmem_ctrl_q.hlv;
      mem_cause = exmem_ctrl_q.mem_write ? 64'd7 : 64'd5;
      mem_tval = mem_va;
      mem_gpa = 64'd0;
    end else begin
      mem_exc = 1'b0;
      mem_gva = 1'b0;
      mem_cause = 64'd0;
      mem_tval = 64'd0;
      mem_gpa = 64'd0;
    end
  end

  // ------------------------------------------------------------
  // CSR / privileged unit
  // ------------------------------------------------------------
  // ---- events for mhpmcounter3-10 (#161) ----
  // Registered: a counter sees an event a few cycles late. The numbers
  // are the mhpmevent values (regs/slop_csrs.rdl). slop_perf.svh compares
  // the pulses with its own counters' in simulation.
  logic [5:0]  exmem_ev, memwb_ev_q;  // what retires: vec fp store load jump branch
  logic [24:1] ev_q, ev;
  logic        itlb_wait, dtlb_wait, itlb_wait_q, dtlb_wait_q;
  logic ev_ls;
  assign ev_ls = !(exmem_ctrl_q.vec || exmem_ctrl_q.amo || exmem_ctrl_q.lr || exmem_ctrl_q.sc);
  assign exmem_ev = {exmem_ctrl_q.vec,
                     exmem_ctrl_q.fp_op && !exmem_ctrl_q.vec,
                     ev_ls && exmem_ctrl_q.mem_write && !exmem_ctrl_q.mem_read,
                     ev_ls && exmem_ctrl_q.mem_read,
                     exmem_ctrl_q.jal || exmem_ctrl_q.jalr,
                     exmem_ctrl_q.branch};
  assign itlb_wait = !mmu_if_xl && !mmu_if_fault;
  assign dtlb_wait = data_access && !mmu_d_xl && !mmu_d_fault;
  logic ev_move;  // the pipeline moves
  assign ev_move = !trap_fire && !mem_stall;
  always_comb begin
    ev = '0;
    ev[1] = retire0 && memwb_ev_q[0];                            // branches
    ev[2] = ev_move && flush && idex_ctrl_q.branch;              // wrong guesses
    ev[3] = retire0 && memwb_ev_q[1];                            // jumps
    ev[4] = ev_move && flush && (idex_ctrl_q.jal || idex_ctrl_q.jalr);
    ev[5] = retire0 && memwb_ev_q[2];                            // loads
    ev[6] = retire0 && memwb_ev_q[3];                            // stores
    ev[7] = retire0 && memwb_ev_q[4];                            // FP
    ev[8] = retire0 && memwb_ev_q[5];                            // vector
    ev[9] = retire1;                                             // second lane
    ev[10] = fetch_stall;
    ev[11] = mem_stall;
    ev[12] = ev_move && lu_stall && !ex_hold;
    ev[13] = muldiv_req && !muldiv_done;
    ev[14] = fpu_req && !fpu_done;
    ev[15] = vec_ex_stall;
    ev[16] = ireq_valid_o && ireq_ready_i;
    ev[18] = dreq_valid_o && dreq_ready_i && (dreq_op_o == DOP_LOAD);
    ev[19] = dreq_valid_o && dreq_ready_i && (dreq_op_o == DOP_STORE);
    ev[21] = itlb_wait && !itlb_wait_q;                          // TLB misses
    ev[22] = dtlb_wait && !dtlb_wait_q;
    ev[23] = trap_take && !memwb_cause_q[63];
    ev[24] = trap_take && memwb_cause_q[63];
    // 17 and 20, cache misses, come registered from the caches.
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ev_q <= '0;
      itlb_wait_q <= 1'b0;
      dtlb_wait_q <= 1'b0;
    end else begin
      ev_q <= ev;
      itlb_wait_q <= itlb_wait;
      dtlb_wait_q <= dtlb_wait;
    end
  end
  logic [24:0] hw_ev;
  assign hw_ev = {ev_q, 1'b0} | (25'(ev_imiss_i) << 17) | (25'(ev_dmiss_i) << 20);

  slop_csr #(.FPGA_TIMING(FPGA_TIMING)) u_csr (
      .ev_i          (hw_ev),
      .clk_i         (clk_i),
      .rst_ni        (rst_ni),
      .addr_i        (csr_addr),
      .rdata_o       (csr_rdata),
      .rmw_rdata_o   (csr_rmw_rdata),
      .illegal_o     (csr_illegal),
      .wr_en_i       (csr_we),  // module itself suppresses illegal writes
      .wr_intent_i   (csr_wr_intent),
      .frm_o         (csr_frm),
      .fs_o          (csr_fs),
      .fflags_we_i   (csr_fflags_we || vec_fflags_we),
      .fflags_i      (vec_fflags_we ? vec_fflags : fpu_flags),
      .fp_dirty_i    (fp_dirty),
      .fp_load_pend_i(fp_load_pend),
      .vec_vs_o      (csr_vec_vs),
      .vtype_o       (csr_vtype),
      .vl_o          (csr_vl),
      .vstart_o      (csr_vstart),
      .vset_vl_o     (csr_vset_vl),
      .vset_en_i     (vset_en),
      .vset_avl_i    (vset_avl),
      .vset_vtype_i  (vset_vtype_raw),
      .vset_keep_vl_i(idex_ctrl_q.vset &&
                      (idex_ctrl_q.fpu_aux != 2'd1) &&
                      (idex_rd_q == 5'd0) &&
                      (idex_rs1_addr_q == 5'd0)),
      .vset_vlmax_i  (idex_ctrl_q.vset &&
                      (idex_ctrl_q.fpu_aux != 2'd1) &&
                      (idex_rd_q != 5'd0) &&
                      (idex_rs1_addr_q == 5'd0)),
      .vec_dirty_i   ((vec_commit && (idex_ctrl_q.vec_rd ||
                                     (csr_vstart != 64'd0))) ||
                      (vls_is && exmem_ctrl_q.mem_read && !trap_fire &&
                       (vls_done || vls_fault))),
      // Every vector instruction resets vstart when it
      // completes; a faulting vector load/store sets it to
      // the faulting element index.
      .vstart_we_i   (vec_commit ||
                      (vls_is && !trap_fire && (vls_done || vls_fault))),
      .vstart_wdata_i(!vls_fault ? 64'd0 :
                      vls_whole ? (vls_cur >> vls_idx_eew) : vls_cur),
      .vl_we_i       (vls_ff_trim && !trap_fire),
      .vl_wdata_i    (vls_cur[9:0]),
      .vxrm_o        (csr_vxrm),
      .vxsat_set_i   (vec_sat && vec_commit),
      .wdata_i       (csr_wdata),
      .sys_illegal_o (sys_illegal),
      .sys_op_i      (sys_op),
      .ret_en_i      (ex_ret && !trap_fire && !mem_exc && !mem_stall),
      .trap_take_i   (trap_take),
      .trap_cause_i  (memwb_cause_q),
      .trap_pc_i     (memwb_pc_q),
      .trap_tval_i   (memwb_tval_q),
      .trap_gpa_i    (memwb_gpa_q),
      .trap_gva_i    (memwb_gva_q),
      .trap_tinst_i  (64'd0),  // zero is a legal htinst/mtinst value
      .trap_target_o (trap_target),
      .trap_priv_o   (trap_priv_unused),
      .irq_valid_o   (irq_valid),
      .irq_cause_o   (irq_cause),
      .time_i        (time_i),
      .irq_m_timer_i (irq_m_timer_i),
      .irq_m_soft_i  (irq_m_soft_i),
      .irq_m_ext_i   (irq_m_ext_i),
      .irq_s_timer_i (irq_s_timer_i),
      .irq_s_ext_i   (irq_s_ext_i),
      .priv_o        (priv),
      .virt_o        (virt),
      .dvirt_o       (dvirt),
      .virt_inst_o   (csr_virt_inst),
      .sum_o         (csr_sum),
      .mxr_o         (csr_mxr),
      .hs_mxr_o      (csr_hs_mxr),
      .satp_o        (csr_satp),
      .fsatp_o       (csr_fsatp),
      .vsatp_o       (csr_vsatp),
      .spvp_o        (csr_spvp),
      .vs_sum_o      (csr_vs_sum),
      .vs_mxr_o      (csr_vs_mxr),
      .hgatp_o       (csr_hgatp),
      .mstatus_o     (csr_mstatus),
      .xret_pc_o     (xret_pc),
      .retire_i      ({retire1, retire0}),
      .pmp_vld_i     ({walk_req, data_access && mmu_d_xl, mmu_if_xl}),
      .pmp_rdy_o     (pmp_rdy),
      .pmp_addr_a_i  (mmu_if_pa),
      .pmp_acc_a_i   (2'd2),
      .pmp_priv_a_i  (priv),
      .pmp_allow_a_o (pmp_allow_fetch),
      .pmp_page_d_i  (fpa_q),
      .pmp_allow_d_o (fpa_allow),
      .pmp_addr_b_i  (mmu_d_pa),
      .pmp_acc_b_i   (exmem_ctrl_q.hlvx ? 2'd3 :
                      exmem_ctrl_q.mem_write ? 2'd1 : 2'd0),
      .pmp_priv_b_i  (eff_priv_mem),
      .pmp_wide_b_i  (pmp_wide_data),
      .pmp_allow_b_o (pmp_allow_data),
      .pmp_addr_c_i  (walk_addr),
      .pmp_acc_c_i   (walk_acc),
      .pmp_priv_c_i  (2'b01),  // implicit PTE accesses check as S
      .pmp_wide_c_i  (1'b1),   // 8-byte PTE read / A/D write-back
      .pmp_allow_c_o (pmp_allow_walk)
  );

  // ------------------------------------------------------------
  // MMU (Sv39 + Svnapot TLB and walker)
  // ------------------------------------------------------------
  // FPGA_TIMING (#53) step 5: registered data translation. The MMU's
  // D outputs (mmu_d_*) are its register of a lookup on the dl_* port,
  // so MEM's PMP check, request and exception logic start from flops.
  // The port serves, by a select from flops only:
  // - MEM, while its access waits for a usable translation (miss,
  //   walk in progress, or a capture invalidated by a TLB update):
  //   the register reloads with MEM's own lookup every cycle (replay;
  //   +1 cycle per data walk);
  // - MEM, for a vector load/store element about to be accessed (RD
  //   with elements left, RW): the element address comes from flops,
  //   so non-indexed elements cost no cycle. An indexed element's
  //   address needs the index read, so its RD/RW capture is not
  //   valid and ACC replays once (+1 cycle per active element);
  // - otherwise EX: its address from a dedicated adder (equal to
  //   alu_result for every memory op) in EX's translation context,
  //   captured on the EX->MEM edge. Context is unchanged until MEM
  //   is done with it: CSR writes (EX) wait for !mem_stall, xRET and
  //   SFENCE flush younger instructions, and traps flush everything.
  // A port that served MEM always holds MEM (mem_stall), so the EX
  // capture is never lost.
  if (FPGA_TIMING) begin : g_dl
    logic        dl_hlv;
    logic [63:0] agu;
    assign agu = ex_rs1 + idex_imm_q;
    assign dl_mem = (data_xlate && !mmu_d_ok && !mmu_d_fault) ||
                    (vls_is && (((vls_ph == VLS_RD) && vls_in_range) ||
                                (vls_ph == VLS_RW)));
    assign dl_hlv = dl_mem ? exmem_ctrl_q.hlv : idex_ctrl_q.hlv;
    assign dl_va = dl_mem ? mem_va : agu;
    assign dl_write = dl_mem ? exmem_ctrl_q.mem_write : idex_ctrl_q.mem_write;
    assign dl_exec = dl_mem ? exmem_ctrl_q.hlvx : idex_ctrl_q.hlvx;
    assign dl_priv = dl_hlv ? (csr_spvp ? 2'b01 : 2'b00) : eff_priv_data;
    assign dl_virt = dl_hlv ? 1'b1 : dvirt;
    assign dl_satp = dl_hlv ? csr_vsatp : csr_satp;
    assign dl_sum = dl_hlv ? csr_vs_sum : csr_sum;
    assign dl_mxr = dl_hlv ? (csr_vs_mxr || csr_hs_mxr) : csr_mxr;
    assign dl_ld = dl_mem || (!trap_take && !freeze && !mem_stall);
    assign dl_vld = !(dl_mem && vls_is && vls_indexed && (vls_ph != VLS_ACC));
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
      if (chk_armed && idex_valid_q &&
          (idex_ctrl_q.mem_read || idex_ctrl_q.mem_write) &&
          (agu != alu_result))
        $error("slop_core: memory-op AGU differs from alu_result");
      if (chk_armed && dl_mem && !trap_take && !freeze && !mem_stall)
        $error("slop_core: MEM moved on while the D port served it");
    end
`endif
  end else begin : g_dl_off
    assign dl_va = 64'd0;
    assign dl_write = 1'b0;
    assign dl_exec = 1'b0;
    assign dl_priv = 2'd0;
    assign dl_virt = 1'b0;
    assign dl_satp = 64'd0;
    assign dl_sum = 1'b0;
    assign dl_mxr = 1'b0;
    assign dl_mem = 1'b0;
    assign dl_ld = 1'b0;
    assign dl_vld = 1'b0;
  end

  slop_mmu #(.FPGA_TIMING(FPGA_TIMING)) u_mmu (
      .clk_i            (clk_i),
      .rst_ni           (rst_ni),
      .satp_i           (csr_fsatp),
      .d_satp_i         (d_satp_mux),
      .hgatp_i          (csr_hgatp),
      .sum_i            (mmu_sum),
      .mxr_i            (mmu_mxr),
      .hs_mxr_i         (csr_hs_mxr),
      .flush_i          (sfence_fire),
      .abort_i          (trap_take),
      .if_va_i          (fetch_va),
      .if_priv_i        (priv),
      .if_virt_i        (virt),
      .if_pa_o          (mmu_if_pa),
      .if_ok_o          (mmu_if_xl),
      .if_fault_o       (mmu_if_fault),
      .if_fault_page_o  (mmu_if_fault_page),
      .if_fault_guest_o (mmu_if_fault_guest),
      .if_fault_gpa_o   (mmu_if_fault_gpa),
      .d_va_i           (mem_va),
      .d_write_i        (exmem_ctrl_q.mem_write),
      .d_exec_i         (exmem_ctrl_q.hlvx),
      .d_priv_i         (eff_priv_mem),
      .d_virt_i         (eff_virt_mem),
      .d_valid_i        (data_xlate),
      .d_done_i         (!freeze && !mem_stall),
      .d_pa_o           (mmu_d_pa),
      .d_ok_o           (mmu_d_xl),
      .d_fault_o        (mmu_d_fault),
      .d_fault_page_o   (mmu_d_fault_page),
      .d_fault_guest_o  (mmu_d_fault_guest),
      .d_fault_gpa_o    (mmu_d_fault_gpa),
      .dl_va_i          (dl_va),
      .dl_write_i       (dl_write),
      .dl_exec_i        (dl_exec),
      .dl_priv_i        (dl_priv),
      .dl_virt_i        (dl_virt),
      .dl_satp_i        (dl_satp),
      .dl_sum_i         (dl_sum),
      .dl_mxr_i         (dl_mxr),
      .dl_mem_i         (dl_mem),
      .dl_ld_i          (dl_ld),
      .dl_vld_i         (dl_vld),
      .walk_req_o       (walk_req),
      .walk_abandon_o   (walk_abandon),
      .walk_lock_o      (walk_lock),
      .walk_addr_o      (walk_addr),
      .walk_we_o        (walk_we),
      .walk_wdata_o     (walk_wdata),
      .walk_acc_o       (walk_acc),
      .walk_grant_i     (walk_grant),
      .walk_rdata_i     (drsp_rdata_i),
      // A read that comes back was allowed when it was sent.
      .walk_pmp_allow_i (pmp_allow_walk || !pmp_rdy[2])
  );

  // ------------------------------------------------------------
  // PC and pipeline registers
  // ------------------------------------------------------------
  always_comb begin
    if (flush)                             pc_d = redirect_pc;
    else if (!if_room || freeze || fetch_stall || straddle_enter)
                                           pc_d = pc_q;
    else if (fetch_fault)                  pc_d = pc_q + 64'd4;
    else if (f2_v && !rem0)                pc_d = f2_taken ? f2_target : f2_seq;
    else                                   pc_d = bp_taken ? bp_target : bp_seq;
  end

  // Predictor state. The counters learn when a branch leaves EX. IF
  // pushes and pops the return stack ahead of EX; after a flush or a
  // trap its pointer restarts from EX's, which only counts calls and
  // returns that were really executed.
  logic       ex_done, ex_link_rd, ex_link_rs1, ex_call, ex_ret_jalr;
  logic [1:0] ras_arch_d;
  assign ex_done = idex_valid_q && !idex_exc_q && !ex_illegal && !trap_take &&
                   !freeze && !mem_stall && !ex_hold;
  assign ex_link_rd  = (idex_rd_q == 5'd1) || (idex_rd_q == 5'd5);
  assign ex_link_rs1 = (idex_rs1_addr_q == 5'd1) || (idex_rs1_addr_q == 5'd5);
  assign ex_call = ex_done && (idex_ctrl_q.jal || idex_ctrl_q.jalr) && ex_link_rd;
  assign ex_ret_jalr = ex_done && idex_ctrl_q.jalr && ex_link_rs1 && !ex_link_rd;
  assign ras_arch_d = ras_arch_q + 2'(ex_call) - 2'(ex_ret_jalr);
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int i = 0; i < 64; i++) bht_q[i] <= 2'b01;
      for (int i = 0; i < int'(RAS); i++) ras_q[i] <= 64'd0;
      ras_sp_q <= 2'd0;
      ras_arch_q <= 2'd0;
    end else begin
      if (ex_done && idex_ctrl_q.branch) begin
        if (branch_taken) begin
          if (bht_q[idex_pc_q[6:1]] != 2'b11) bht_q[idex_pc_q[6:1]] <= bht_q[idex_pc_q[6:1]] + 2'd1;
        end else begin
          if (bht_q[idex_pc_q[6:1]] != 2'b00) bht_q[idex_pc_q[6:1]] <= bht_q[idex_pc_q[6:1]] - 2'd1;
        end
      end
      ras_arch_q <= ras_arch_d;
      if (if_redirect) begin
        ras_sp_q <= ras_arch_d;
      end else if (if_give1 && !fetch_fault) begin
        // (No second instruction behind a call or return.)
        if (bp_call || (if_give2 && f2_call)) begin
          ras_q[ras_sp_q] <= bp_call ? bp_seq : f2_seq;
          ras_sp_q <= ras_sp_q + 2'd1;
        end else if (bp_ret || (if_give2 && f2_ret)) begin
          ras_sp_q <= ras_sp_q - 2'd1;
        end
      end
    end
  end

  // FENCE.I marker travelling with EX/MEM (qualified by
  // exmem_valid_q; same update condition as the EX/MEM register).
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      exmem_fencei_q <= 1'b0;
    end else if (!trap_take && !freeze && !mem_stall) begin
      exmem_fencei_q <= ex_fencei;
    end
  end

  // Fetch-buffer bookkeeping (see fetch_word_ok above). IF
  // consumes on the same condition that loads IF/ID (or enters a
  // straddle) below; when pc_q moves into the next doubleword, slot
  // 1 becomes slot 0 (if_shift). A flush or trap empties the
  // buffer, and so does a CSR write that can change the translation
  // or the PMP (no flush follows it): the buffer holds data fetched,
  // and verdicts reached, under the old state.
  logic if_redirect, if_consume, if_jump, ifq_issue, ifq_left, csr_fetch_ctx;
  assign if_redirect = trap_take || (flush && !freeze && !mem_stall);
  assign if_consume = !trap_take && !freeze && !mem_stall && !flush &&
                      !fetch_stall && if_room;
  assign if_give1 = if_consume && !straddle_enter;
  assign if_give2 = if_give1 && f2_v && !rem0;
  assign if_shift = if_give1 && !bp_taken && !(if_give2 && f2_taken) &&
                    (pc_d[3] != pc_q[3]);
  // A predicted jump leaves the buffer like a flush does.
  assign if_jump = if_give1 && (bp_taken || (if_give2 && f2_taken));
  // An uncacheable fetch may have side effects, so it is only made
  // for an instruction that will execute: it waits (slop_icache)
  // until no older instruction is left that could redirect or trap.
  assign ireq_spec_o = ifid_valid_q || idex_valid_q || exmem_valid_q || memwb_valid_q;
  assign csr_fetch_ctx = (idex_imm_q[11:0] == 12'h180) ||       // satp
                         (idex_imm_q[11:0] == 12'h280) ||       // vsatp
                         (idex_imm_q[11:0] == 12'h680) ||       // hgatp
                         (idex_imm_q[11:7] == 5'b00111);        // 380-3FF: PMP
  assign fb_kill = if_redirect || if_jump || (csr_we && csr_fetch_ctx);
  assign ifq_issue = ireq_valid_o && ireq_ready_i;
  assign ifq_left = ifq_pend_q && !irsp_valid_i;  // stays outstanding
  // Target buffer upkeep. Slot 0 is stored while it still holds the
  // doubleword of the last jump's target (tb_tgt_q).
  assign tb_kill = trap_take || icache_inval_o || (csr_we && csr_fetch_ctx) ||
                   (if_redirect && !(idex_ctrl_q.branch || idex_ctrl_q.jal ||
                                     idex_ctrl_q.jalr));
  assign tb_alloc = tb_tgt_q && !tb_hit && mmu_if_ok && !fetch_fault &&
                    (fb_v[0] == 2'b11) && pg_ok &&
                    (fb_wide_q || (rsp_ok && !ifq_slot_q && irsp_wide_i));
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      tb_v_q <= '0;
      tb_tgt_q <= 1'b0;
    end else begin
      if (tb_alloc) tb_v_q[tb_idx] <= 1'b1;
      if (tb_kill) tb_v_q <= '0;
      if (if_redirect || if_jump) tb_tgt_q <= 1'b1;
      else if (if_shift) tb_tgt_q <= 1'b0;
    end
  end
  always_ff @(posedge clk_i) begin
    if (tb_alloc) begin
      tb_tag_q[tb_idx] <= pc_q[63:7];
      tb_d_q[tb_idx] <= fb_d[0];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int s = 0; s < 2; s++) begin
        fb_v_q[s] <= 2'b00;
        fb_q[s] <= 64'd0;
      end
      fb_wide_q <= 1'b0;
      fb_wide1_q <= 1'b0;
      ifq_pend_q <= 1'b0;
      ifq_drop_q <= 1'b0;
      ifq_slot_q <= 1'b0;
      ifq_w1_q <= 1'b0;
      fpa_q <= 44'd0;
      fpa_v_q <= 1'b0;
      pgv_vpn_q <= 52'd0;
      pgv_v_q <= 1'b0;
      pgv_ok_q <= 1'b0;
    end else begin
      // Data. Slot 1 is prefetched only behind a cacheable slot 0, or
      // fetched on demand for a straddle into the next page.
      fb_v_q[0] <= if_shift ? fb_v[1] : fb_v[0];
      fb_q[0]   <= if_shift ? fb_d[1] : fb_d[0];
      fb_v_q[1] <= if_shift ? 2'b00 : fb_v[1];
      fb_q[1]   <= fb_d[1];
      fb_wide_q <= if_shift ? (fb_wide1_q || (rsp_ok && ifq_slot_q && irsp_wide_i))
                            : (fb_wide_q || tb_use ||
                               (rsp_ok && !ifq_slot_q && irsp_wide_i));
      fb_wide1_q <= !if_shift && (fb_wide1_q || (rsp_ok && ifq_slot_q && irsp_wide_i));
      // Outstanding request.
      if (irsp_valid_i) ifq_pend_q <= 1'b0;
      if (ifq_issue) begin
        ifq_pend_q <= 1'b1;
        ifq_drop_q <= 1'b0;
        ifq_slot_q <= need_cov || need_slot;
        ifq_w1_q <= ireq_addr_o[2];
      end
      if (if_shift && (ifq_left || ifq_issue)) begin
        // Its slot moves down; a request for the doubleword IF just
        // left (a fetch fault was consumed over it) is stale.
        if (ifq_issue ? (need_cov || need_slot) : ifq_slot_q) ifq_slot_q <= 1'b0;
        else ifq_drop_q <= 1'b1;
      end
      // PMP verdict.
      fpa_v_q <= fpa_set && !tb_kill;
      if (fpa_set) begin
        fpa_q <= mmu_if_pa[55:12];
        pgv_vpn_q <= pc_q[63:12];
      end
      if (FPGA_TIMING ? fpa_set : fpa_v_q) pgv_ok_q <= fpa_allow;
      if (tb_kill || fpa_set) pgv_v_q <= 1'b0;
      else if (fpa_v_q) pgv_v_q <= 1'b1;
      if (fb_kill) begin
        fb_v_q[0] <= 2'b00;
        fb_v_q[1] <= 2'b00;
        fb_wide_q <= 1'b0;
        fb_wide1_q <= 1'b0;
        if (ifq_left || ifq_issue) ifq_drop_q <= 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pc_r <= 64'd0;
      boot_q <= 1'b1;
      ifid_valid_q <= 1'b0;
      idex_valid_q <= 1'b0;
      exmem_valid_q <= 1'b0;
      memwb_valid_q <= 1'b0;
      ifid1_valid_q <= 1'b0;
      idex1_valid_q <= 1'b0;
      exmem1_valid_q <= 1'b0;
      memwb1_valid_q <= 1'b0;
      ifid_pc_q <= 64'd0;
      ifid_pred_q <= 1'b0;
      ifid_ptgt_q <= 64'd0;
      ifid_instr_q <= 32'd0;
      ifid_exc_q <= 1'b0;
      ifid_cause_q <= 64'd0;
      ifid_rvc_q <= 1'b0;
      ifid_parcel_q <= 16'd0;
      ifid_tval_q <= 64'd0;
      ifid_gpa_q <= 64'd0;
      straddle_q <= 1'b0;
      straddle_lo_q <= 16'd0;
      idex_rvc_q <= 1'b0;
      idex_pc_q <= 64'd0;
      idex_pred_q <= 1'b0;
      idex_ptgt_q <= 64'd0;
      idex_ctrl_q <= '0;
      idex_imm_q <= 64'd0;
      idex_instr_q <= 32'd0;
      idex_rs1_q <= 64'd0;
      idex_rs2_q <= 64'd0;
      idex_rs1_addr_q <= 5'd0;
      idex_rs2_addr_q <= 5'd0;
      idex_rd_q <= 5'd0;
      idex_exc_q <= 1'b0;
      idex_cause_q <= 64'd0;
      idex_tval_q <= 64'd0;
      idex_gpa_q <= 64'd0;
      exmem_pc_q <= 64'd0;
      exmem_ctrl_q <= '0;
      exmem_result_q <= 64'd0;
      exmem_addr_q <= 64'd0;
      exmem_store_data_q <= 64'd0;
      exmem_rd_q <= 5'd0;
      exmem_exc_q <= 1'b0;
      exmem_gva_q <= 1'b0;
      exmem_cause_q <= 64'd0;
      exmem_tval_q <= 64'd0;
      exmem_gpa_q <= 64'd0;
      memwb_pc_q <= 64'd0;
      memwb_result_q <= 64'd0;
      memwb_rd_q <= 5'd0;
      memwb_mulh_q <= 1'b0;
      memwb_cryh_q <= 1'b0;
      memwb_reg_write_q <= 1'b0;
      memwb_exc_q <= 1'b0;
      memwb_gva_q <= 1'b0;
      memwb_cause_q <= 64'd0;
      memwb_tval_q <= 64'd0;
      memwb_gpa_q <= 64'd0;
      ifid1_pc_q <= 64'd0;
      ifid1_instr_q <= 32'd0;
      ifid1_rvc_q <= 1'b0;
      ifid1_parcel_q <= 16'd0;
      ifid1_pred_q <= 1'b0;
      ifid1_ptgt_q <= 64'd0;
      idex1_old_q <= 1'b0;
      idex1_pc_q <= 64'd0;
      idex1_imm_q <= 64'd0;
      idex1_rs1_q <= 64'd0;
      idex1_rs2_q <= 64'd0;
      idex1_rs1_addr_q <= 5'd0;
      idex1_rs2_addr_q <= 5'd0;
      idex1_rd_q <= 5'd0;
      idex1_alu_op_q <= slop_pkg::ALU_ADD;
      idex1_word_q <= 1'b0;
      idex1_src_imm_q <= 1'b0;
      idex1_a_pc_q <= 1'b0;
      exmem1_old_q <= 1'b0;
      exmem1_result_q <= 64'd0;
      exmem1_rd_q <= 5'd0;
      memwb1_old_q <= 1'b0;
      memwb1_result_q <= 64'd0;
      memwb1_rd_q <= 5'd0;
    end else if (trap_take) begin
      // Precise trap entry: redirect and empty the pipeline,
      // including any half-fetched straddled instruction.
      boot_q <= 1'b0;
      pc_r <= trap_target;
      straddle_q <= 1'b0;
      ifid_valid_q <= 1'b0;
      idex_valid_q <= 1'b0;
      exmem_valid_q <= 1'b0;
      memwb_valid_q <= 1'b0;
      ifid1_valid_q <= 1'b0;
      idex1_valid_q <= 1'b0;
      exmem1_valid_q <= 1'b0;
      memwb1_valid_q <= 1'b0;
      ifid_exc_q <= 1'b0;
    end else if (!freeze && !mem_stall) begin
      // (mem_stall holds every pipeline register; the parked
      // MEM access retries once its translation resolves.)
      boot_q <= 1'b0;
      pc_r <= pc_d;

      memwb_valid_q <= exmem_valid_q;
      memwb_pc_q <= exmem_pc_q;
      memwb_result_q <= exmem_mul ? mul_lo : exmem_cry ? cry_lo : mem_result;
      memwb_rd_q <= exmem_rd_q;
      memwb_mulh_q <= exmem_mulh;
      memwb_cryh_q <= exmem_cryh;
      memwb_reg_write_q <= exmem_ctrl_q.reg_write;
      memwb_ev_q <= exmem_ev;
      memwb_fp_write_q <= exmem_ctrl_q.fp_rd;
      memwb_exc_q <= mem_exc;
      memwb_gva_q <= mem_gva;
      memwb_cause_q <= mem_cause;
      memwb_tval_q <= mem_tval;
      memwb_gpa_q <= mem_gpa;

      memwb1_valid_q <= exmem1_valid_q;
      memwb1_old_q <= exmem1_old_q;
      memwb1_result_q <= exmem1_result_q;
      memwb1_rd_q <= exmem1_rd_q;
      // A redirect by lane 0 squashes lane 1 if that is the younger.
      exmem1_valid_q <= idex1_valid_q && !(flush && !idex1_old_q);
      exmem1_old_q <= idex1_old_q;
      exmem1_result_q <= alu1_result;
      exmem1_rd_q <= idex1_rd_q;

      exmem_valid_q <= idex_valid_q && !ex_hold;
      exmem_pc_q <= idex_pc_q;
      exmem_ctrl_q <= idex_ctrl_q;
      exmem_result_q <= ex_result;
      exmem_addr_q <= alu_result;
      exmem_store_data_q <= idex_ctrl_q.fp_rs2 ? ex_frs2 : ex_rs2;
      exmem_vm_q <= idex_instr_q[25];
      exmem_vs2_q <= idex_instr_q[24:20];
      exmem_vec_stride_q <= ex_rs2;
      exmem_vec_nf_q <= idex_instr_q[31:29];
      exmem_rd_q <= idex_rd_q;
      exmem_exc_q <= ex_exc;
      exmem_gva_q <= ex_gva;
      exmem_cause_q <= ex_cause;
      exmem_tval_q <= ex_tval;
      exmem_gpa_q <= ex_gpa;

      if (ex_hold) begin
        // Hold the EX instruction (a vector op re-executes next
        // cycle against the updated VRF; a multi-cycle unit keeps
        // working). Refresh its source operands with this
        // cycle's forwarded values: the producers keep draining
        // through MEM/WB and would fall out of forwarding range.
        idex_rs1_q <= ex_rs1;
        idex_rs2_q <= ex_rs2;
        idex_frs1_q <= ex_frs1;
        idex_frs2_q <= ex_frs2;
        idex_frs3_q <= ex_frs3;
      end else if (stall || flush) begin
        idex_valid_q <= 1'b0;
        idex1_valid_q <= 1'b0;
      end else if (irq_inject) begin
        idex1_valid_q <= 1'b0;
        // The fetched instruction has not executed; epc will
        // point at it so it re-executes after the handler.
        idex_valid_q <= 1'b1;
        idex_pc_q <= ifid_pc_q;
        idex_ctrl_q <= '0;
        idex_imm_q <= 64'd0;
        idex_instr_q <= 32'd0;
        idex_rvc_q <= 1'b0;
        idex_pred_q <= 1'b0;
        idex_rs1_q <= 64'd0;
        idex_rs2_q <= 64'd0;
        idex_rs1_addr_q <= 5'd0;
        idex_rs2_addr_q <= 5'd0;
        idex_rd_q <= 5'd0;
        idex_exc_q <= 1'b1;
        idex_cause_q <= irq_cause;
        idex_tval_q <= 64'd0;
        idex_gpa_q <= 64'd0;
      end else begin
        idex_valid_q <= ifid_valid_q;
        idex_pc_q <= is_from1 ? ifid1_pc_q : ifid_pc_q;
        idex_ctrl_q <= ifid_exc_q ? '0 : is_ctrl;
        idex_imm_q <= is_imm;
        idex_instr_q <= is_from1 ? (ifid1_rvc_q ? {16'b0, ifid1_parcel_q} : ifid1_instr_q)
                                 : (ifid_rvc_q ? {16'b0, ifid_parcel_q} : ifid_instr_q);
        idex_rvc_q <= is_from1 ? ifid1_rvc_q : ifid_rvc_q;
        idex_pred_q <= is_from1 ? ifid1_pred_q : ifid_pred_q;
        idex_ptgt_q <= is_from1 ? ifid1_ptgt_q : ifid_ptgt_q;
        idex_rs1_q <= is_rs1_val;
        idex_rs2_q <= is_rs2_val;
        idex_frs1_q <= id_frs1_val;
        idex_frs2_q <= id_frs2_val;
        idex_frs3_q <= id_frs3_val;
        idex_rs3_addr_q <= is_rs3;
        idex_rs1_addr_q <= is_rs1;
        idex_rs2_addr_q <= is_rs2;
        idex_rd_q <= is_rd;
        idex_exc_q <= id_exc;
        idex_cause_q <= id_cause;
        idex_tval_q <= id_tval;
        idex_gpa_q <= id_gpa;
        // Lane 1: the older instruction if id_swap, else the younger
        // (contents do not matter without a pair).
        idex1_valid_q <= pair;
        idex1_old_q <= id_swap;
        idex1_pc_q <= id_swap ? ifid_pc_q : ifid1_pc_q;
        idex1_imm_q <= id_swap ? id_imm : id1_imm;
        idex1_rs1_q <= id_swap ? rf_byp[0] : rf_byp[2];
        idex1_rs2_q <= id_swap ? rf_byp[1] : rf_byp[3];
        idex1_rs1_addr_q <= id_swap ? id_rs1 : id1_rs1;
        idex1_rs2_addr_q <= id_swap ? id_rs2 : id1_rs2;
        idex1_rd_q <= id_swap ? id_rd : id1_rd;
        idex1_alu_op_q <= id_swap ? id_ctrl.alu_op : id1_ctrl.alu_op;
        idex1_word_q <= id_swap ? id_ctrl.word_op : id1_ctrl.word_op;
        idex1_src_imm_q <= id_swap ? id_ctrl.alu_src_imm : id1_ctrl.alu_src_imm;
        idex1_a_pc_q <= id_swap ? id_ctrl.alu_a_pc : id1_ctrl.alu_a_pc;
      end

      // IF/ID (the queue of two).
      if (flush) begin
        ifid_valid_q <= 1'b0;
        ifid1_valid_q <= 1'b0;
        ifid_exc_q <= 1'b0;
        straddle_q <= 1'b0;
      end else begin
        if (!rem0) begin
          ifid_valid_q <= if_give1;
          ifid_exc_q <= if_give1 && fetch_fault;
          if (if_give1) begin
            ifid_pc_q <= pc_q;
            ifid_instr_q <= fetch_fault ? 32'd0 : fetch_instr;
            ifid_cause_q <= fetch_cause;
            ifid_rvc_q <= fetch_rvc && !fetch_fault;
            ifid_pred_q <= bp_taken;
            ifid_ptgt_q <= bp_target;
            ifid_parcel_q <= parcel16;
            ifid_tval_q <= fetch_tval;
            ifid_gpa_q <= mmu_if_fault_guest ? mmu_if_fault_gpa : 64'd0;
          end
        end else if (id_go) begin
          // The younger one moves up.
          ifid_exc_q <= 1'b0;
          ifid_pc_q <= ifid1_pc_q;
          ifid_instr_q <= ifid1_instr_q;
          ifid_rvc_q <= ifid1_rvc_q;
          ifid_pred_q <= ifid1_pred_q;
          ifid_ptgt_q <= ifid1_ptgt_q;
          ifid_parcel_q <= ifid1_parcel_q;
        end
        if (!rem1) begin
          ifid1_valid_q <= rem0 ? if_give1 : if_give2;
          ifid1_pc_q <= rem0 ? pc_q : f2_pc;
          ifid1_instr_q <= rem0 ? fetch_instr : f2_instr;
          ifid1_rvc_q <= rem0 ? fetch_rvc : f2_rvc;
          ifid1_pred_q <= rem0 ? bp_taken : f2_taken;
          ifid1_ptgt_q <= rem0 ? bp_target : f2_target;
          ifid1_parcel_q <= rem0 ? parcel16 : f2_parcel;
        end
        if (if_consume) begin
          // A straddle holds the low parcel and completes next cycle.
          straddle_q <= straddle_enter;
          if (straddle_enter) straddle_lo_q <= parcel16;
        end
      end
    end
  end

`ifndef SYNTHESIS
  // ------------------------------------------------------------
  // Commit trace (simulation only, issue #8)
  // ------------------------------------------------------------
  // With the plusarg +slop_trace=<file>, every retired
  // instruction and every trap taken is written to <file>, one
  // line each (the DUT side of the riscv-dv regression,
  // scripts/riscv_dv_regress.sh; format in docs/VERIFICATION.md):
  //   I <cycle> <priv> <pc> <insn> [x<n>=<v>] [f<n>=<v>]
  //     [c<csr>=<v>] [m<va>:<bytes>=<v>] [v<n>=<VLEN bits>]...
  //   E <cycle> <priv> <epc> <cause> <tval>
  // An instruction retires in WB on the minstret condition
  // (memwb_valid_q && !memwb_exc_q && !mem_stall). What MEM/WB
  // does not carry (instruction bits, privilege, and the CSR,
  // fflags, store and VRF side effects) rides along in shadow
  // registers loaded under the pipeline registers' own update
  // conditions. Nothing here feeds back into the design; without
  // the plusarg nothing is written. The plusarg is read only in builds
  // with +define+SLOP_COMMIT_TRACE (core_tb, sim/Makefile): Verilator
  // aborts a $value$plusargs call in a harness that never called
  // commandArgs (e.g. fpga_ocl_tb).
  int          tr_fd;
  initial begin
    tr_fd = 0;
`ifdef SLOP_COMMIT_TRACE
    begin
      string path;
      if ($value$plusargs("slop_trace=%s", path)) begin
        tr_fd = $fopen(path, "w");
        if (tr_fd == 0) $error("slop_core: cannot open trace file %s", path);
      end
    end
`endif
  end
  final if (tr_fd != 0) $fclose(tr_fd);

  logic [63:0] tr_cycle_q;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) tr_cycle_q <= 64'd0;
    else         tr_cycle_q <= tr_cycle_q + 64'd1;
  end

  // Shadow of the VRF: every write (vector unit or MEM
  // sequencer), byte-masked, so a retiring vector instruction
  // can log the whole registers it wrote.
  logic [63:0] tr_vrf_q [256];
  initial for (int i = 0; i < 256; i++) tr_vrf_q[i] = 64'd0;
  always @(posedge clk_i) begin
    if (vrf_we) begin
      for (int b = 0; b < 8; b++) begin
        if (vrf_wbe[b]) tr_vrf_q[vrf_wa][b*8 +: 8] <= vrf_wd[b*8 +: 8];
      end
    end
  end
  // VRF rows (registers) written this cycle, by owner: the
  // vector unit serves the instruction in EX, the load/store
  // sequencer the one in MEM (never both in one cycle).
  logic [31:0] tr_vu_row, tr_vls_row;
  assign tr_vu_row = (vrf_we && !vls_is) ? (32'd1 << vrf_wa[7:3]) : 32'd0;
  assign tr_vls_row = (vrf_we && vls_is) ? (32'd1 << vrf_wa[7:3]) : 32'd0;

  // Scalar store issued by the instruction in MEM (its final,
  // write phase for an AMO; a failing SC issues none).
  logic tr_st_fire;
  assign tr_st_fire = mem_issue && dreq_ready_i && mem_write_phase &&
                      !mem_fencei && !vls_is;
  logic [4:0] tr_ff_flags;
  assign tr_ff_flags = vec_fflags_we ? vec_fflags : fpu_flags;
  // The pipeline registers advance (EX->MEM->WB) at this edge.
  logic tr_adv;
  assign tr_adv = !trap_take && !freeze && !mem_stall;

  // Lane 1: pc and raw instruction (rd and result are in MEM/WB).
  logic [63:0] tr1_m_pc_q, tr1_w_pc_q;
  logic [31:0] tr1_x_instr_q, tr1_m_instr_q, tr1_w_instr_q;
  logic        tr1_x_rvc_q, tr1_m_rvc_q, tr1_w_rvc_q;
  always @(posedge clk_i) begin
    if (tr_adv) begin
      tr1_w_pc_q <= tr1_m_pc_q;
      tr1_w_instr_q <= tr1_m_instr_q;
      tr1_w_rvc_q <= tr1_m_rvc_q;
      tr1_m_pc_q <= idex1_pc_q;
      tr1_m_instr_q <= tr1_x_instr_q;
      tr1_m_rvc_q <= tr1_x_rvc_q;
      if (!ex_hold) begin
        tr1_x_rvc_q <= id_swap ? ifid_rvc_q : ifid1_rvc_q;
        tr1_x_instr_q <= id_swap
            ? (ifid_rvc_q ? {16'b0, ifid_parcel_q} : ifid_instr_q)
            : (ifid1_rvc_q ? {16'b0, ifid1_parcel_q} : ifid1_instr_q);
      end
    end
  end
  task automatic tr1_write;
    if (tr1_w_rvc_q)
      $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q, tr1_w_pc_q,
              tr1_w_instr_q[15:0]);
    else
      $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q, tr1_w_pc_q, tr1_w_instr_q);
    if (memwb1_rd_q != 5'd0) $fwrite(tr_fd, " x%0d=%h", memwb1_rd_q, memwb1_result_q);
    $fwrite(tr_fd, "\n");
  endtask

  logic [31:0] tr_x_vregs_q;  // rows the EX instruction wrote so far
  logic [31:0] tr_m_instr_q, tr_w_instr_q;
  logic        tr_m_rvc_q, tr_w_rvc_q;
  logic [1:0]  tr_m_priv_q, tr_w_priv_q;
  logic        tr_m_csr_q, tr_w_csr_q;
  logic [11:0] tr_w_csr_addr_q;
  logic [63:0] tr_w_csr_val_q;
  logic        tr_m_ff_q, tr_w_ff_q;
  logic [4:0]  tr_m_ffv_q, tr_w_ffv_q;
  logic [31:0] tr_m_vregs_q, tr_w_vregs_q;
  logic        tr_m_st_q, tr_w_st_q;
  logic [63:0] tr_m_st_addr_q, tr_w_st_addr_q;
  logic [63:0] tr_m_st_data_q, tr_w_st_data_q;
  logic [1:0]  tr_m_st_size_q, tr_w_st_size_q;
  always @(posedge clk_i) begin
    if (trap_take || ex_advance) tr_x_vregs_q <= 32'd0;
    else                         tr_x_vregs_q <= tr_x_vregs_q | tr_vu_row;
    if (tr_adv) begin
      // MEM -> WB. A CSR write committed at the previous edge
      // (EX->MEM), so the CSR unit's trace read mux now shows
      // the written CSR's new value.
      tr_w_instr_q <= tr_m_instr_q;
      tr_w_rvc_q <= tr_m_rvc_q;
      tr_w_priv_q <= tr_m_priv_q;
      tr_w_csr_q <= tr_m_csr_q;
      tr_w_csr_addr_q <= u_csr.trace_waddr_q;
      tr_w_csr_val_q <= u_csr.trace_wval;
      tr_w_ff_q <= tr_m_ff_q;
      tr_w_ffv_q <= tr_m_ffv_q;
      tr_w_vregs_q <= tr_m_vregs_q | tr_vls_row;
      // (A store that hits issues and leaves MEM in the same cycle.)
      tr_w_st_q <= tr_m_st_q || tr_st_fire;
      tr_w_st_addr_q <= tr_st_fire ? mem_va : tr_m_st_addr_q;
      tr_w_st_data_q <= tr_st_fire ? eff_store_data : tr_m_st_data_q;
      tr_w_st_size_q <= tr_st_fire ? exmem_ctrl_q.funct3[1:0] : tr_m_st_size_q;
      // EX -> MEM (privilege as executed: xRET changes it at
      // this very edge).
      tr_m_instr_q <= idex_instr_q;
      tr_m_rvc_q <= idex_rvc_q;
      tr_m_priv_q <= priv;
      tr_m_csr_q <= csr_we;
      tr_m_ff_q <= (csr_fflags_we || vec_fflags_we) && (tr_ff_flags != 5'd0);
      tr_m_ffv_q <= u_csr.fflags_q | tr_ff_flags;
      tr_m_vregs_q <= tr_x_vregs_q | tr_vu_row;
      tr_m_st_q <= 1'b0;
    end else begin
      // MEM holds (its access is in flight): collect its effects.
      tr_m_vregs_q <= tr_m_vregs_q | tr_vls_row;
      if (tr_st_fire) begin
        tr_m_st_q <= 1'b1;
        tr_m_st_addr_q <= mem_va;
        tr_m_st_data_q <= eff_store_data;
        tr_m_st_size_q <= exmem_ctrl_q.funct3[1:0];
      end
    end
  end

  // The rows the WB instruction wrote, captured as it enters WB
  // (with this edge's VRF write merged in). The shadow itself can
  // change before the instruction retires: a younger vector load
  // in MEM stalls retirement while it writes the VRF, possibly the
  // same registers.
  function automatic logic [63:0] tr_merge(input logic [63:0] old_w,
                                           input logic [63:0] wd,
                                           input logic [7:0] be);
    logic [63:0] w;
    w = old_w;
    for (int b = 0; b < 8; b++) if (be[b]) w[b*8 +: 8] = wd[b*8 +: 8];
    return w;
  endfunction
  logic [31:0] tr_w_rows_next;
  assign tr_w_rows_next = tr_m_vregs_q | tr_vls_row;
  // Packed: Verilator 5.020 rejects delayed assignments to an
  // unpacked array inside a for loop (BLKLOOPINIT).
  logic [255:0][63:0] tr_w_vsnap_q;
  initial for (int i = 0; i < 256; i++) tr_w_vsnap_q[i] = 64'd0;
  always @(posedge clk_i) begin
    if (tr_adv && (tr_w_rows_next != 32'd0)) begin
      for (int i = 0; i < 256; i++) begin
        if (tr_w_rows_next[i / 8]) begin
          tr_w_vsnap_q[i] <= (vrf_we && (vrf_wa == 8'(i)))
                             ? tr_merge(tr_vrf_q[i], vrf_wd, vrf_wbe)
                             : tr_vrf_q[i];
        end
      end
    end
  end

  always @(posedge clk_i) begin
    if ((tr_fd != 0) && chk_live_q) begin
      if (retire1 && memwb1_old_q) tr1_write();
      if (memwb_valid_q && !memwb_exc_q && !mem_stall && !freeze) begin
        if (tr_w_rvc_q) begin
          $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q,
                  memwb_pc_q, tr_w_instr_q[15:0]);
        end else begin
          $fwrite(tr_fd, "I %0d %0d %h %h", tr_cycle_q, tr_w_priv_q,
                  memwb_pc_q, tr_w_instr_q);
        end
        if (memwb_reg_write_q && (memwb_rd_q != 5'd0))
          $fwrite(tr_fd, " x%0d=%h", memwb_rd_q, wb_result);
        if (memwb_fp_write_q)
          $fwrite(tr_fd, " f%0d=%h", memwb_rd_q, memwb_result_q);
        if (tr_w_csr_q)
          $fwrite(tr_fd, " c%h=%h", tr_w_csr_addr_q, tr_w_csr_val_q);
        if (tr_w_ff_q)
          $fwrite(tr_fd, " c001=%h", {59'd0, tr_w_ffv_q});
        if (tr_w_st_q)
          $fwrite(tr_fd, " m%h:%0d=%h", tr_w_st_addr_q,
                  4'd1 << tr_w_st_size_q, tr_w_st_data_q);
        for (int r = 0; r < 32; r++) begin
          if (tr_w_vregs_q[r]) begin
            $fwrite(tr_fd, " v%0d=", r);
            for (int w = 7; w >= 0; w--) begin
              $fwrite(tr_fd, "%h", tr_w_vsnap_q[8'(r * 8 + w)]);
            end
          end
        end
        $fwrite(tr_fd, "\n");
      end
      if (retire1 && !memwb1_old_q) tr1_write();
      if (trap_take) begin
        $fwrite(tr_fd, "E %0d %0d %h %h %h\n", tr_cycle_q, tr_w_priv_q,
                memwb_pc_q, memwb_cause_q, memwb_tval_q);
      end
    end
  end
`endif
endmodule
`default_nettype wire
