// Privileged state for the in-house core (issue #18 stage 3):
// M/S/U CSRs, precise trap entry/return, interrupt selection with
// delegation, cycle/instret counters, and 16 PMP entries.
//
// Contract with the pipeline (docs/CORE.md):
// - CSR reads are combinational in EX; writes commit on the
//   EX->MEM edge (wr_en_i), so a following instruction in EX reads
//   the new value next cycle. xRET side effects apply on the same
//   edge; trap entry applies on the WB edge (trap_take_i).
// - Current privilege changes only through trap entry / xRET,
//   both of which flush the pipeline, so priv_o always names the
//   privilege of every instruction currently in flight.
// - satp is stored here; translation itself lives in the MMU.
`default_nettype none
module slop_csr #(
    // FPGA timing structures (#53, slop_cache_pkg::FPGA_TIMING):
    // read-only check from the write intent, parallel PMP.
    parameter bit FPGA_TIMING = 1'b0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    // CSR read/write port (EX)
    input  wire [11:0] addr_i,
    output logic [63:0] rdata_o,
    // Old value for CSRRS/CSRRC read-modify-write. Equals rdata_o
    // except for mip, where SEIP/STIP are the software-writable
    // bits only: the external pins must not be latched into them
    // (priv spec, mip: RMW uses the software SEIP bit).
    output logic [63:0] rmw_rdata_o,
    output logic       illegal_o,     // access faults as illegal-instr
    input  wire        wr_en_i,       // commit wdata_i at the next edge
    // The EX op writes if it commits (CSRRW, or a nonzero source):
    // wr_en_i without its commit conditions. Read with FPGA_TIMING.
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire        wr_intent_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [63:0] wdata_i,
    // Privileged-instruction legality helpers (EX)
    output logic       sys_illegal_o, // mret/sret/wfi/sfence not allowed now
    input  wire [2:0]  sys_op_i,      // 0 none 1 mret 2 sret 3 wfi 4 sfence
    input  wire        ret_en_i,      // xRET takes effect at the next edge
    // Trap entry (WB)
    input  wire        trap_take_i,
    input  wire [63:0] trap_cause_i,  // full xcause value (bit63 = interrupt)
    input  wire [63:0] trap_pc_i,
    input  wire [63:0] trap_tval_i,
    output logic [63:0] trap_target_o,
    output logic [1:0] trap_priv_o,   // privilege the trap is taken to
    // Interrupt injection (sampled in ID)
    output logic       irq_valid_o,
    output logic [63:0] irq_cause_o,  // full xcause value (interrupt bit set)
    // External interrupt pins
    // Platform time (CLINT mtime); the time CSR reads it one cycle later.
    input  wire [63:0] time_i,
    input  wire        irq_m_timer_i,
    input  wire        irq_m_soft_i,
    input  wire        irq_m_ext_i,
    input  wire        irq_s_timer_i,
    input  wire        irq_s_ext_i,
    // State outputs
    output logic [1:0] priv_o,
    output logic       sum_o,
    output logic       mxr_o,
    output logic [63:0] satp_o,
    output logic [63:0] mstatus_o,
    output logic [63:0] xret_pc_o,    // mepc or sepc per sys_op_i
    input  wire [1:0]  retire_i,      // instructions retiring in WB, one bit per lane
    input  wire [24:0] ev_i,          // events for mhpmcounter3-10, by mhpmevent value
    output logic [2:0] frm_o,
    output logic [1:0] fs_o,
    input  wire        fflags_we_i,   // OR flags from the FPU
    input  wire [4:0]  fflags_i,
    input  wire        fp_dirty_i,    // an FP reg write commits
    // An older FP load is in MEM: FS goes Dirty (fp_dirty_i) on the edge
    // it leaves, which is the edge the CSR op in EX commits on. The CSR
    // op reads FS (and SD) as Dirty already, so it neither misses the
    // Dirty nor writes the old FS back over it (#82).
    input  wire        fp_load_pend_i,
    // Vector state (stage 8)
    output logic [1:0] vec_vs_o,      // effective mstatus.VS
    output logic [63:0] vtype_o,
    output logic [63:0] vl_o,
    output logic [63:0] vstart_o,
    output logic [63:0] vset_vl_o,    // vl result of a vset in EX
    input  wire        vset_en_i,     // a vset instruction commits
    input  wire [63:0] vset_avl_i,
    input  wire [63:0] vset_vtype_i,  // raw requested vtype value
    input  wire        vset_keep_vl_i, // rd==x0 && rs1==x0 form
    input  wire        vset_vlmax_i,  // rs1==x0 && rd!=x0 form
    input  wire        vec_dirty_i,   // a vector reg write commits
    input  wire        vstart_we_i,   // faulting vector LS sets vstart
    input  wire [63:0] vstart_wdata_i,
    input  wire        vl_we_i,       // fault-only-first trims vl
    input  wire [9:0]  vl_wdata_i,
    output logic [1:0] vxrm_o,        // fixed-point rounding mode
    input  wire        vxsat_set_i,   // a fixed-point op saturated
    // PMP checks (physical addresses). A verdict counts with its
    // pmp_rdy_o bit (0 port a, 1 port b, 2 port c): always set without
    // FPGA_TIMING; with it, pmp_vld_i asks for a verdict not known yet.
    input  wire [2:0]  pmp_vld_i,
    output logic [2:0] pmp_rdy_o,
    input  wire [63:0] pmp_addr_a_i,
    input  wire [1:0]  pmp_acc_a_i,   // 0 read 1 write 2 exec
    input  wire [1:0]  pmp_priv_a_i,
    output logic       pmp_allow_a_o,
    // Fetch, whole 4 KiB page (prefetch and one-cycle assembly of an
    // instruction across two fetch words): PA[55:12].
    input  wire [43:0] pmp_page_d_i,
    output logic       pmp_allow_d_o,
    input  wire [63:0] pmp_addr_b_i,
    input  wire [1:0]  pmp_acc_b_i,
    input  wire [1:0]  pmp_priv_b_i,
    input  wire        pmp_wide_b_i,  // 8-byte access: two 4-byte PMP words
    output logic       pmp_allow_b_o,
    input  wire [63:0] pmp_addr_c_i,
    input  wire [1:0]  pmp_acc_c_i,
    input  wire [1:0]  pmp_priv_c_i,
    input  wire        pmp_wide_c_i,
    output logic       pmp_allow_c_o
);
  localparam logic [1:0] PRIV_U = 2'b00, PRIV_S = 2'b01, PRIV_M = 2'b11;

  // ------------------------------------------------------------
  // Architectural state
  // ------------------------------------------------------------
  logic [1:0]  priv_q;
  // mstatus fields actually stored
  logic mstatus_mie_q, mstatus_sie_q, mstatus_mpie_q, mstatus_spie_q;
  logic mstatus_spp_q;
  logic [1:0] mstatus_mpp_q;
  logic mstatus_mprv_q, mstatus_sum_q, mstatus_mxr_q;
  logic mstatus_tvm_q, mstatus_tw_q, mstatus_tsr_q;
  logic [63:0] medeleg_q, mideleg_q, mie_q, mtvec_q, mcounteren_q;
  logic [4:0]  fflags_q;
  logic [2:0]  frm_q;
  logic [1:0]  mstatus_fs_q, mstatus_vs_q;
  // Vector architectural state.
  logic        vtype_vill_q, vtype_vma_q, vtype_vta_q;
  logic [2:0]  vtype_vsew_q, vtype_vlmul_q;
  // vl never exceeds VLMAX = 512 (SEW=8, LMUL=8). Ten bits keep 64-bit
  // compares out of the vector load/store address path.
  logic [9:0]  vl_q;
  logic [63:0] vstart_q;
  logic        vxsat_q;
  logic [1:0]  vxrm_q;
  logic [63:0] mscratch_q, mepc_q, mcause_q, mtval_q;
  logic        mip_ssip_q, mip_seip_q, mip_stip_q;
  logic [63:0] menvcfg_q, mcountinhibit_q;
  logic [63:0] stvec_q, scounteren_q, sscratch_q, sepc_q, scause_q;
  logic [63:0] stval_q, senvcfg_q, satp_q;
  logic [63:0] mcycle_q, minstret_q, mtime_q;
  // Block timer (#115): clock cycles since reset, and how often a trap
  // was taken. Read-only at every privilege level, never stopped.
  logic [63:0] tmr_q;
  logic [31:0] tmr_irqs_q, tmr_excs_q;
  logic [7:0]  pmpcfg_q [0:15];
  logic [63:0] pmpaddr_q [0:15];

  assign priv_o = priv_q;
  assign satp_o = satp_q;
  assign sum_o = mstatus_sum_q;
  assign mxr_o = mstatus_mxr_q;

  // mstatus assembly (unlisted fields read zero).
  always_comb begin
    mstatus_o = 64'd0;
    mstatus_o[1]     = mstatus_sie_q;
    mstatus_o[3]     = mstatus_mie_q;
    mstatus_o[5]     = mstatus_spie_q;
    mstatus_o[7]     = mstatus_mpie_q;
    mstatus_o[8]     = mstatus_spp_q;
    mstatus_o[12:11] = mstatus_mpp_q;
    mstatus_o[17]    = mstatus_mprv_q;
    mstatus_o[18]    = mstatus_sum_q;
    mstatus_o[19]    = mstatus_mxr_q;
    mstatus_o[20]    = mstatus_tvm_q;
    mstatus_o[21]    = mstatus_tw_q;
    mstatus_o[22]    = mstatus_tsr_q;
    mstatus_o[10:9]  = mstatus_vs_q;
    mstatus_o[14:13] = mstatus_fs_q;
    mstatus_o[63]    = (mstatus_fs_q == 2'b11) ||
                       (mstatus_vs_q == 2'b11);  // SD
    mstatus_o[35:34] = 2'b10;  // SXL = 64-bit
    mstatus_o[33:32] = 2'b10;  // UXL = 64-bit
  end

  localparam logic [63:0] SSTATUS_MASK =
      (64'd1 << 1) | (64'd1 << 5) | (64'd1 << 8) |
      (64'd3 << 9) | (64'd3 << 13) | (64'd1 << 18) | (64'd1 << 19) |
      (64'd3 << 32) | (64'd1 << 63);

  assign frm_o = frm_q;
  assign fs_o = mstatus_fs_q;
  assign vec_vs_o = mstatus_vs_q;
  assign vtype_o = {vtype_vill_q, 55'd0, vtype_vma_q, vtype_vta_q,
                    vtype_vsew_q, vtype_vlmul_q};
  assign vl_o = {54'd0, vl_q};
  assign vstart_o = vstart_q;
  assign vxrm_o = vxrm_q;

  // vsetvl* next-state computation (combinational; committed
  // in EX like other CSR writes). VLEN=512, ELEN=64.
  logic        vset_vill;
  logic [63:0] vset_vlmax;
  always_comb begin
    logic [12:0] group_bits;
    // VLMAX = LMUL*VLEN/SEW. Both factors are powers of two,
    // so the quotient is a right shift by log2(SEW) = vsew+3
    // (a division here synthesizes to a 64-bit divider).
    unique case (vset_vtype_i[2:0])
      3'd0: group_bits = 13'd512;
      3'd1: group_bits = 13'd1024;
      3'd2: group_bits = 13'd2048;
      3'd3: group_bits = 13'd4096;
      3'd5: group_bits = 13'd64;
      3'd6: group_bits = 13'd128;
      3'd7: group_bits = 13'd256;
      default: group_bits = 13'd0;
    endcase
    vset_vlmax = {51'd0, group_bits >> ({1'b0, vset_vtype_i[5:3]} + 4'd3)};
    // vill: reserved fields or SEW > ELEN. Fractional LMUL
    // with SEW/LMUL > ELEN (VLMAX < 8) is also supported.
    vset_vill = (vset_vtype_i[5:3] > 3'd3) ||
                (vset_vtype_i[2:0] == 3'd4) ||
                (vset_vtype_i[63:8] != 56'd0) || (vset_vlmax == 64'd0);
    if (vset_vill) begin
      vset_vl_o = 64'd0;
    end else if (vset_keep_vl_i) begin
      vset_vl_o = (vl_o < vset_vlmax) ? vl_o : vset_vlmax;
    end else if (vset_vlmax_i) begin
      vset_vl_o = vset_vlmax;
    end else begin
      vset_vl_o = (vset_avl_i < vset_vlmax) ? vset_avl_i : vset_vlmax;
    end
  end

  // mip assembly: pin-driven fields plus software SSIP/SEIP.
  logic [63:0] mip_val;
  always_comb begin
    mip_val = 64'd0;
    mip_val[1]  = mip_ssip_q;
    mip_val[3]  = irq_m_soft_i;
    mip_val[5]  = irq_s_timer_i | mip_stip_q;
    mip_val[7]  = irq_m_timer_i;
    mip_val[9]  = irq_s_ext_i | mip_seip_q;
    mip_val[11] = irq_m_ext_i;
  end

  // ------------------------------------------------------------
  // Read mux + legality
  // ------------------------------------------------------------
  logic        csr_exists;
  logic [63:0] csr_rdata;
  // Composed pmpcfg views (RV64: cfg0 holds entries 0-7, cfg2 8-15).
  logic [63:0] pmpcfg0_val, pmpcfg2_val;
  always_comb begin
    for (int i = 0; i < 8; i++) begin
      pmpcfg0_val[i*8 +: 8] = pmpcfg_q[i];
      pmpcfg2_val[i*8 +: 8] = pmpcfg_q[i+8];
    end
  end

  // ---- event counters: mhpmcounter3-10, mhpmevent3-10 (#161) ----
  // The chosen event is registered per counter, so a count is up to
  // three cycles old when it is read. Counters 11-31 read 0.
  localparam logic [4:0] HPM_LAST_EV = 5'd24;
  logic [7:0][63:0] hpm_cnt_q;
  logic [7:0][4:0]  hpm_sel_q;
  logic [7:0]       hpm_ev_q;
  for (genvar g = 0; g < 8; g++) begin : g_hpm
    logic cnt_we, sel_we;
    assign cnt_we = wr_en_i && (addr_i == 12'hB03 + 12'(g));
    assign sel_we = wr_en_i && (addr_i == 12'h323 + 12'(g));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        hpm_cnt_q[g] <= 64'd0;
        hpm_sel_q[g] <= 5'd0;
        hpm_ev_q[g] <= 1'b0;
      end else begin
        hpm_ev_q[g] <= (hpm_sel_q[g] <= HPM_LAST_EV) && ev_i[hpm_sel_q[g]];
        if (sel_we) begin
          hpm_sel_q[g] <= (wdata_i[4:0] <= HPM_LAST_EV) ? wdata_i[4:0] : 5'd0;
        end
        if (cnt_we) hpm_cnt_q[g] <= wdata_i;
        else if (hpm_ev_q[g] && !mcountinhibit_q[3 + g]) hpm_cnt_q[g] <= hpm_cnt_q[g] + 64'd1;
      end
    end
  end
  // Bits 4:0 of a counter's or a selector's number: 3 to 10 exist.
  function automatic logic hpm_exists(input logic [4:0] n);
    return (n >= 5'd3) && (n <= 5'd10);
  endfunction
  logic [2:0]  hpm_idx;
  logic [63:0] hpm_cnt;
  logic [4:0]  hpm_sel;
  assign hpm_idx = addr_i[2:0] - 3'd3;
  assign hpm_cnt = hpm_exists(addr_i[4:0]) ? hpm_cnt_q[hpm_idx] : 64'd0;
  assign hpm_sel = hpm_exists(addr_i[4:0]) ? hpm_sel_q[hpm_idx] : 5'd0;

  // FS = Dirty and SD, ORed into the status reads below (#82).
  logic [63:0] fs_pend;
  assign fs_pend = fp_load_pend_i ? ((64'd3 << 13) | (64'd1 << 63)) : 64'd0;

  always_comb begin
    csr_exists = 1'b1;
    csr_rdata = 64'd0;
    unique case (addr_i)
      12'h001: csr_rdata = {59'd0, fflags_q};                     // fflags
      12'h002: csr_rdata = {61'd0, frm_q};                        // frm
      12'h003: csr_rdata = {56'd0, frm_q, fflags_q};              // fcsr
      12'h008: csr_rdata = vstart_q;                              // vstart
      12'h009: csr_rdata = {63'd0, vxsat_q};                      // vxsat
      12'h00A: csr_rdata = {62'd0, vxrm_q};                       // vxrm
      12'h00F: csr_rdata = {61'd0, vxrm_q, vxsat_q};              // vcsr
      12'h100: csr_rdata = (mstatus_o & SSTATUS_MASK) | fs_pend;  // sstatus
      12'h104: csr_rdata = mie_q & mideleg_q;                     // sie
      12'h105: csr_rdata = stvec_q;                               // stvec
      12'h106: csr_rdata = scounteren_q;                          // scounteren
      12'h10A: csr_rdata = senvcfg_q;                             // senvcfg
      12'h140: csr_rdata = sscratch_q;                            // sscratch
      12'h141: csr_rdata = sepc_q;                                // sepc
      12'h142: csr_rdata = scause_q;                              // scause
      12'h143: csr_rdata = stval_q;                               // stval
      12'h144: csr_rdata = mip_val & mideleg_q;                   // sip
      12'h180: csr_rdata = satp_q;                                // satp
      12'h300: csr_rdata = mstatus_o | fs_pend;                   // mstatus
      12'h301: csr_rdata = 64'h8000_0000_0034_112F;               // misa: RV64 IMABC FDV SU
      12'h302: csr_rdata = medeleg_q;                             // medeleg
      12'h303: csr_rdata = mideleg_q;                             // mideleg
      12'h304: csr_rdata = mie_q;                                 // mie
      12'h305: csr_rdata = mtvec_q;                               // mtvec
      12'h306: csr_rdata = mcounteren_q;                          // mcounteren
      12'h30A: csr_rdata = menvcfg_q;                             // menvcfg
      12'h320: csr_rdata = mcountinhibit_q;                       // mcountinhibit
      12'h340: csr_rdata = mscratch_q;                            // mscratch
      12'h341: csr_rdata = mepc_q;                                // mepc
      12'h342: csr_rdata = mcause_q;                              // mcause
      12'h343: csr_rdata = mtval_q;                               // mtval
      12'h344: csr_rdata = mip_val;                               // mip
      12'h3A0: csr_rdata = pmpcfg0_val;                           // pmpcfg0
      12'h3A2: csr_rdata = pmpcfg2_val;                           // pmpcfg2
      12'hB00: csr_rdata = mcycle_q;                              // mcycle
      12'hB02: csr_rdata = minstret_q;                            // minstret
      12'hC00: csr_rdata = mcycle_q;                              // cycle
      12'hC01: csr_rdata = mtime_q;                               // time
      12'hC02: csr_rdata = minstret_q;                            // instret
      12'hC20: csr_rdata = vl_o;                                  // vl
      12'hCC0: csr_rdata = tmr_q;                                 // sloptime (custom)
      12'hCC1: csr_rdata = {tmr_excs_q, tmr_irqs_q};              // sloptraps (custom)
      12'hC21: csr_rdata = vtype_o;                               // vtype
      12'hC22: csr_rdata = 64'd64;                                // vlenb
      12'hF11: csr_rdata = 64'd0;                                 // mvendorid
      12'hF12: csr_rdata = 64'h534C_4F50;                         // marchid "SLOP"
      12'hF13: csr_rdata = 64'h0003_0000;                         // mimpid
      12'hF14: csr_rdata = 64'd0;                                 // mhartid
      12'hF15: csr_rdata = 64'd0;                                 // mconfigptr
      default: begin
        if ((addr_i >= 12'h3B0) && (addr_i <= 12'h3BF)) begin
          csr_rdata = pmpaddr_q[addr_i[3:0]];
        end else if ((addr_i >= 12'hB03) && (addr_i <= 12'hB1F)) begin
          csr_rdata = hpm_cnt;                                    // mhpmcounter3-31
        end else if ((addr_i >= 12'hC03) && (addr_i <= 12'hC1F)) begin
          csr_rdata = hpm_cnt;                                    // hpmcounter3-31
        end else if ((addr_i >= 12'h323) && (addr_i <= 12'h33F)) begin
          csr_rdata = {59'd0, hpm_sel};                           // mhpmevent3-31
        end else if (((addr_i >= 12'h7A0) && (addr_i <= 12'h7A5)) ||
                     (addr_i == 12'h7A8) || (addr_i == 12'h7AA) ||
                     (addr_i == 12'h5A8)) begin
          // Sdtrig trigger CSRs, zero triggers implemented:
          // tselect/tdata*/tinfo/tcontrol/context all read 0
          // (tinfo.type = none), writes are ignored.
          csr_rdata = 64'd0;
        end else begin
          csr_exists = 1'b0;
        end
      end
    endcase
  end

  logic csr_priv_ok, csr_write_attempt;
  assign csr_priv_ok = (priv_q >= addr_i[9:8]);
  // The core only asserts wr_en_i for actual writes; read-only
  // CSRs (addr[11:10]==2'b11) fault on any write attempt.
  // FPGA_TIMING (#53): the attempt is the static write intent, so
  // illegal_o no longer waits for wr_en_i's commit conditions (MEM's
  // exception/stall verdict). The two differ only while the op
  // cannot leave EX or is flushed by an older trap; the write itself
  // still commits on wr_en_i.
  if (FPGA_TIMING) begin : g_wr_attempt
    assign csr_write_attempt = wr_intent_i;
  end else begin : g_wr_attempt_off
    assign csr_write_attempt = wr_en_i;
  end
  // Counter access control: mcounteren gates S and U reads of
  // the unprivileged counters (0xC00-0xC1F), scounteren gates U.
  // The block timer (0xCC0, 0xCC1) goes by the bit for `time`.
  logic counter_blocked;
  logic [5:0] counter_bit;
  assign counter_bit = (addr_i[11:5] == 7'h60) ? {1'b0, addr_i[4:0]} : 6'd1;
  always_comb begin
    counter_blocked = 1'b0;
    if (((addr_i[11:5] == 7'h60) || (addr_i[11:1] == 11'h660)) &&
        (priv_q != PRIV_M)) begin
      counter_blocked = !mcounteren_q[counter_bit] ||
                        ((priv_q == PRIV_U) && !scounteren_q[counter_bit]);
    end
  end
  // TVM: satp access from S-mode is illegal while TVM=1.
  assign illegal_o = !csr_exists || !csr_priv_ok || counter_blocked ||
                     (((addr_i == 12'h001) || (addr_i == 12'h002) ||
                       (addr_i == 12'h003)) && (fs_o == 2'b00)) ||
                     (((addr_i == 12'h008) || (addr_i == 12'h009) ||
                       (addr_i == 12'h00A) || (addr_i == 12'h00F) ||
                       (addr_i == 12'hC20) || (addr_i == 12'hC21) ||
                       (addr_i == 12'hC22)) && (vec_vs_o == 2'b00)) ||
                     ((addr_i == 12'h180) && (priv_q == PRIV_S) && mstatus_tvm_q) ||
                     (csr_write_attempt && (addr_i[11:10] == 2'b11));
  assign rdata_o = csr_rdata;
  assign rmw_rdata_o = (addr_i == 12'h344)
      ? {csr_rdata[63:10], mip_seip_q, csr_rdata[8:6], mip_stip_q,
         csr_rdata[4:0]}
      : csr_rdata;

`ifndef SYNTHESIS
  // ------------------------------------------------------------
  // Commit-trace support (simulation only, issue #8)
  // ------------------------------------------------------------
  // slop_core's retire trace (+slop_trace=<file>) logs every
  // explicit CSR write with the value the CSR reads back after the
  // write, as the reference model (Spike --log-commits) does. It
  // reads trace_wval hierarchically in the cycle after the write
  // edge: a copy of the read mux above, addressed by the last
  // written CSR. The assertion below keeps the copy honest: any
  // read of the same CSR through the real port must agree.
  logic [11:0] trace_waddr_q;
  logic [63:0] trace_wval;
  logic [2:0]  hpm_tr_idx;
  logic [63:0] hpm_tr_cnt;
  logic [4:0]  hpm_tr_sel;
  assign hpm_tr_idx = trace_waddr_q[2:0] - 3'd3;
  assign hpm_tr_cnt = hpm_exists(trace_waddr_q[4:0]) ? hpm_cnt_q[hpm_tr_idx] : 64'd0;
  assign hpm_tr_sel = hpm_exists(trace_waddr_q[4:0]) ? hpm_sel_q[hpm_tr_idx] : 5'd0;
  always_ff @(posedge clk_i) if (wr_en_i) trace_waddr_q <= addr_i;
  always_comb begin : trace_rd_mux
    trace_wval = 64'd0;
    unique case (trace_waddr_q)
      12'h001: trace_wval = {59'd0, fflags_q};                     // fflags
      12'h002: trace_wval = {61'd0, frm_q};                        // frm
      12'h003: trace_wval = {56'd0, frm_q, fflags_q};              // fcsr
      12'h008: trace_wval = vstart_q;                              // vstart
      12'h009: trace_wval = {63'd0, vxsat_q};                      // vxsat
      12'h00A: trace_wval = {62'd0, vxrm_q};                       // vxrm
      12'h00F: trace_wval = {61'd0, vxrm_q, vxsat_q};              // vcsr
      12'h100: trace_wval = mstatus_o & SSTATUS_MASK;              // sstatus
      12'h104: trace_wval = mie_q & mideleg_q;                     // sie
      12'h105: trace_wval = stvec_q;                               // stvec
      12'h106: trace_wval = scounteren_q;                          // scounteren
      12'h10A: trace_wval = senvcfg_q;                             // senvcfg
      12'h140: trace_wval = sscratch_q;                            // sscratch
      12'h141: trace_wval = sepc_q;                                // sepc
      12'h142: trace_wval = scause_q;                              // scause
      12'h143: trace_wval = stval_q;                               // stval
      12'h144: trace_wval = mip_val & mideleg_q;                   // sip
      12'h180: trace_wval = satp_q;                                // satp
      12'h300: trace_wval = mstatus_o;                             // mstatus
      12'h301: trace_wval = 64'h8000_0000_0034_112F;               // misa: RV64 IMABC FDV SU
      12'h302: trace_wval = medeleg_q;                             // medeleg
      12'h303: trace_wval = mideleg_q;                             // mideleg
      12'h304: trace_wval = mie_q;                                 // mie
      12'h305: trace_wval = mtvec_q;                               // mtvec
      12'h306: trace_wval = mcounteren_q;                          // mcounteren
      12'h30A: trace_wval = menvcfg_q;                             // menvcfg
      12'h320: trace_wval = mcountinhibit_q;                       // mcountinhibit
      12'h340: trace_wval = mscratch_q;                            // mscratch
      12'h341: trace_wval = mepc_q;                                // mepc
      12'h342: trace_wval = mcause_q;                              // mcause
      12'h343: trace_wval = mtval_q;                               // mtval
      12'h344: trace_wval = mip_val;                               // mip
      12'h3A0: trace_wval = pmpcfg0_val;                           // pmpcfg0
      12'h3A2: trace_wval = pmpcfg2_val;                           // pmpcfg2
      12'hB00: trace_wval = mcycle_q;                              // mcycle
      12'hB02: trace_wval = minstret_q;                            // minstret
      12'hC00: trace_wval = mcycle_q;                              // cycle
      12'hC01: trace_wval = mtime_q;                               // time
      12'hC02: trace_wval = minstret_q;                            // instret
      12'hC20: trace_wval = vl_o;                                  // vl
      12'hCC0: trace_wval = tmr_q;                                 // sloptime
      12'hCC1: trace_wval = {tmr_excs_q, tmr_irqs_q};              // sloptraps
      12'hC21: trace_wval = vtype_o;                               // vtype
      12'hC22: trace_wval = 64'd64;                                // vlenb
      12'hF11: trace_wval = 64'd0;                                 // mvendorid
      12'hF12: trace_wval = 64'h534C_4F50;                         // marchid "SLOP"
      12'hF13: trace_wval = 64'h0003_0000;                         // mimpid
      12'hF14: trace_wval = 64'd0;                                 // mhartid
      12'hF15: trace_wval = 64'd0;                                 // mconfigptr
      default: begin
        if ((trace_waddr_q >= 12'h3B0) && (trace_waddr_q <= 12'h3BF)) begin
          trace_wval = pmpaddr_q[trace_waddr_q[3:0]];
        end else if ((trace_waddr_q >= 12'hB03) && (trace_waddr_q <= 12'hB1F)) begin
          trace_wval = hpm_tr_cnt;                                 // mhpmcounter3-31
        end else if ((trace_waddr_q >= 12'hC03) && (trace_waddr_q <= 12'hC1F)) begin
          trace_wval = hpm_tr_cnt;                                 // hpmcounter3-31
        end else if ((trace_waddr_q >= 12'h323) && (trace_waddr_q <= 12'h33F)) begin
          trace_wval = {59'd0, hpm_tr_sel};                        // mhpmevent3-31
        end else if (((trace_waddr_q >= 12'h7A0) && (trace_waddr_q <= 12'h7A5)) ||
                     (trace_waddr_q == 12'h7A8) || (trace_waddr_q == 12'h7AA) ||
                     (trace_waddr_q == 12'h5A8)) begin
          // Sdtrig trigger CSRs, zero triggers implemented:
          // tselect/tdata*/tinfo/tcontrol/context all read 0
          // (tinfo.type = none), writes are ignored.
          trace_wval = 64'd0;
        end
      end
    endcase
  end
  logic trace_chk_q;
  initial trace_chk_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) trace_chk_q <= 1'b0;
    else if (wr_en_i) trace_chk_q <= 1'b1;
  end
  always_ff @(posedge clk_i) begin
    // The read port alone shows an FP load still in MEM as FS = Dirty.
    if (trace_chk_q && (addr_i == trace_waddr_q) &&
        ((((addr_i == 12'h100) || (addr_i == 12'h300)) ? (trace_wval | fs_pend)
                                                      : trace_wval) != csr_rdata))
      $error("slop_csr: trace read mux disagrees with the read port for CSR %03h", addr_i);
  end
`endif

  // xRET/WFI/SFENCE legality by mode.
  always_comb begin
    unique case (sys_op_i)
      3'd1: sys_illegal_o = (priv_q != PRIV_M);                             // MRET
      3'd2: sys_illegal_o = (priv_q == PRIV_U) ||
                            ((priv_q == PRIV_S) && mstatus_tsr_q);          // SRET
      3'd3: sys_illegal_o = (priv_q != PRIV_M) && mstatus_tw_q;             // WFI
      3'd4: sys_illegal_o = (priv_q == PRIV_U) ||
                            ((priv_q == PRIV_S) && mstatus_tvm_q);          // SFENCE
      default: sys_illegal_o = 1'b0;
    endcase
  end

  assign xret_pc_o = (sys_op_i == 3'd2) ? sepc_q : mepc_q;

  // ------------------------------------------------------------
  // Interrupt selection
  // ------------------------------------------------------------
  logic [63:0] pend_m, pend_s;
  assign pend_m = mip_val & mie_q & ~mideleg_q;
  assign pend_s = mip_val & mie_q & mideleg_q;

  /* verilator lint_off UNUSEDSIGNAL */  // pend uses the low 12 bits
  function automatic logic [63:0] pick_irq(input logic [63:0] pend);
    if (pend[11])      pick_irq = 64'd11;
    else if (pend[3])  pick_irq = 64'd3;
    else if (pend[7])  pick_irq = 64'd7;
    else if (pend[9])  pick_irq = 64'd9;
    else if (pend[1])  pick_irq = 64'd1;
    else if (pend[5])  pick_irq = 64'd5;
    else               pick_irq = 64'd0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic take_m, take_s;
  assign take_m = (pend_m != 64'd0) &&
                  ((priv_q < PRIV_M) || mstatus_mie_q);
  assign take_s = !take_m && (pend_s != 64'd0) &&
                  ((priv_q == PRIV_U) ||
                   ((priv_q == PRIV_S) && mstatus_sie_q));
  assign irq_valid_o = take_m || take_s;
  assign irq_cause_o = {1'b1, 63'd0} | pick_irq(take_m ? pend_m : pend_s);

  // ------------------------------------------------------------
  // Trap target (delegated traps go to S when taken from S/U)
  // ------------------------------------------------------------
  logic        trap_is_irq;
  logic [5:0]  trap_code;
  logic        trap_to_s;
  assign trap_is_irq = trap_cause_i[63];
  assign trap_code = trap_cause_i[5:0];
  assign trap_to_s = (priv_q != PRIV_M) &&
                     (trap_is_irq ? mideleg_q[trap_code] : medeleg_q[trap_code]);
  assign trap_priv_o = trap_to_s ? PRIV_S : PRIV_M;
  always_comb begin
    if (trap_to_s) begin
      trap_target_o = {stvec_q[63:2], 2'b00} +
          ((stvec_q[1:0] == 2'b01) && trap_is_irq
               ? {56'd0, trap_code, 2'b00} : 64'd0);
    end else begin
      trap_target_o = {mtvec_q[63:2], 2'b00} +
          ((mtvec_q[1:0] == 2'b01) && trap_is_irq
               ? {56'd0, trap_code, 2'b00} : 64'd0);
    end
  end

  // ------------------------------------------------------------
  // PMP (16 entries, grain 4 bytes)
  // ------------------------------------------------------------
  // PMP compares in the pmpaddr domain (PA[55:2], 54 bits); the
  // unused input bits (byte offsets, cfg permission bits consumed
  // by the caller) are inherent to the interface.
  // Returns {m1, m0}: whether the entry matches the 4-byte word at
  // addr (m0) and the word after it (m1). Only 8-byte accesses use
  // m1, and they are 8-byte aligned (misaligned accesses trap), so
  // the second word is {addr[55:3], 1}. A NAPOT region (at least 8
  // bytes, naturally aligned) matches both words or neither; NA4
  // and TOR boundaries can split an 8-byte access.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [1:0] pmp_match(
      input logic [63:0] addr,
      input logic [7:0]  cfg,
      input logic [63:0] pmpaddr,
      input logic [63:0] prev_pmpaddr);
    logic [53:0] a54, a54o, enc, prev, napot_mask;
    logic lo, hi, m;
    a54 = addr[55:2];
    a54o = {addr[55:3], 1'b1};
    enc = pmpaddr[53:0];
    prev = prev_pmpaddr[53:0];
    napot_mask = enc ^ (enc + 54'd1);  // trailing-ones span, incl. the 0 above
    unique case (cfg[4:3])
      2'b00:   pmp_match = 2'b00;                                   // OFF
      2'b01: begin                                                  // TOR
        lo = (a54 >= prev);
        hi = (a54 < enc);
        // a54o = a54 + 1: a54o >= prev iff lo or prev == a54o, and
        // a54o < enc iff hi and enc != a54o.
        pmp_match = {(lo || (prev == a54o)) && hi && (enc != a54o), lo && hi};
      end
      2'b10:   pmp_match = {a54o == enc, a54 == enc};               // NA4
      default: begin                                                // NAPOT
        m = ((a54 ^ enc) & ~napot_mask) == 54'd0;
        pmp_match = {m, m};
      end
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // The lowest-numbered entry that matches any byte of the access
  // decides; if it does not match all of its bytes, the access
  // fails whatever the privilege, L, R, W and X (priv. spec,
  // "Priority and Matching Logic").
  function automatic logic pmp_check(
      input logic [63:0] addr,
      input logic [1:0]  acc,
      input logic [1:0]  priv,
      input logic        wide);
    logic allow;
    logic [1:0] m;
    allow = (priv == PRIV_M);
    for (int i = 15; i >= 0; i--) begin
      m = pmp_match(addr, pmpcfg_q[i], pmpaddr_q[i],
                    (i == 0) ? 64'd0 : pmpaddr_q[i-1]);
      if (m[0] || (wide && m[1])) begin
        if (wide && (m[0] != m[1])) begin
          allow = 1'b0;
        end else if ((priv == PRIV_M) && !pmpcfg_q[i][7]) begin
          allow = 1'b1;
        end else if (acc == 2'd0) begin
          allow = pmpcfg_q[i][0];
        end else if (acc == 2'd1) begin
          allow = pmpcfg_q[i][1];
        end else begin
          allow = pmpcfg_q[i][2];
        end
      end
    end
    return allow;
  endfunction

  // Whether the PMP allows instruction fetch from all of a page. The
  // lowest-numbered entry that matches any byte of the page must match
  // all of it and permit. An entry may be taken to match when it does
  // not (a TOR entry whose bounds cross inside the page): that only
  // refuses, and a refused page is fetched word by word under the
  // exact check above.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic pmp_page_ok(
      input logic [43:0] page,
      input logic [1:0]  priv);
    logic [53:0] enc, napot_mask;
    logic [15:0] gt, eq, lo0, any, full, perm, first;
    logic        same;
    for (int i = 0; i < 16; i++) begin
      gt[i] = (pmpaddr_q[i][53:10] > page);
      eq[i] = (pmpaddr_q[i][53:10] == page);
      lo0[i] = (pmpaddr_q[i][9:0] == 10'd0);
    end
    for (int i = 0; i < 16; i++) begin
      enc = pmpaddr_q[i][53:0];
      napot_mask = enc ^ (enc + 54'd1);
      same = ((page ^ enc[53:10]) & ~napot_mask[53:10]) == 44'd0;
      unique case (pmpcfg_q[i][4:3])
        2'b00: begin                                                // OFF
          any[i] = 1'b0;
          full[i] = 1'b0;
        end
        2'b01: begin                                                // TOR
          any[i] = ((i == 0) || !gt[(i + 15) % 16]) && (gt[i] || (eq[i] && !lo0[i]));
          full[i] = ((i == 0) || (!gt[(i + 15) % 16] &&
                                  (!eq[(i + 15) % 16] || lo0[(i + 15) % 16]))) && gt[i];
        end
        2'b10: begin                                                // NA4
          any[i] = eq[i];
          full[i] = 1'b0;
        end
        default: begin                                              // NAPOT
          any[i] = same;
          full[i] = same && (&enc[8:0]);                            // at least 4 KiB
        end
      endcase
      perm[i] = ((priv == PRIV_M) && !pmpcfg_q[i][7]) || pmpcfg_q[i][2];
    end
    for (int i = 0; i < 16; i++) begin
      first[i] = any[i] && ((any & ((16'd1 << i) - 16'd1)) == 16'd0);
    end
    return ((priv == PRIV_M) && (any == 16'd0)) || |(first & perm & full);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  // FPGA_TIMING: the verdicts come from a table (slop_pmp, #151), and
  // pmp_rdy_o says when. Off: worked out in the cycle of the access.
  if (FPGA_TIMING) begin : g_pmp_tab
    logic [15:0][7:0]  cfgs;
    logic [15:0][53:0] addrs;
    for (genvar i = 0; i < 16; i++) begin : g_e
      assign cfgs[i] = pmpcfg_q[i];
      assign addrs[i] = pmpaddr_q[i][53:0];
    end
    logic [2:0] block;
    // Data first, then the page-table walker, then fetch.
    slop_pmp u_pmp (
        .clk_i, .rst_ni, .cfg_i(cfgs), .addr_i(addrs),
        .kill_i(wr_en_i && (addr_i[11:7] == 5'b00111)),
        .vld_i({pmp_vld_i[0], pmp_vld_i[2], pmp_vld_i[1]}),
        .pa_i({pmp_addr_a_i[55:2], pmp_addr_c_i[55:2], pmp_addr_b_i[55:2]}),
        .acc_i({pmp_acc_a_i, pmp_acc_c_i, pmp_acc_b_i}),
        .m_i({pmp_priv_a_i == PRIV_M, pmp_priv_c_i == PRIV_M, pmp_priv_b_i == PRIV_M}),
        .wide_i({1'b0, pmp_wide_c_i, pmp_wide_b_i}),
        .rdy_o({pmp_rdy_o[0], pmp_rdy_o[2], pmp_rdy_o[1]}),
        .allow_o({pmp_allow_a_o, pmp_allow_c_o, pmp_allow_b_o}),
        .block_o(block));
    assign pmp_allow_d_o = block[2];
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_pmp;
    assign unused_pmp = ^{pmp_page_d_i, block[1:0]};
    /* verilator lint_on UNUSEDSIGNAL */
`ifndef SYNTHESIS
    // Every verdict handed out equals the one worked out in the cycle.
    logic pmp_chk_q;
    initial pmp_chk_q = 1'b0;
    always @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) pmp_chk_q <= 1'b0;
      else pmp_chk_q <= 1'b1;
    end
    always_ff @(posedge clk_i) begin
      if (pmp_chk_q &&
          ((pmp_rdy_o[0] && (pmp_allow_a_o != pmp_check(pmp_addr_a_i, pmp_acc_a_i, pmp_priv_a_i, 1'b0))) ||
           (pmp_rdy_o[1] && (pmp_allow_b_o != pmp_check(pmp_addr_b_i, pmp_acc_b_i, pmp_priv_b_i, pmp_wide_b_i))) ||
           (pmp_rdy_o[2] && (pmp_allow_c_o != pmp_check(pmp_addr_c_i, pmp_acc_c_i, pmp_priv_c_i, pmp_wide_c_i)))))
        $error("slop_csr: PMP table differs from pmp_check");
    end
`endif
  end else begin : g_pmp_tab_off
    // Fetch: one 4-byte word per check.
    assign pmp_allow_a_o = pmp_check(pmp_addr_a_i, pmp_acc_a_i, pmp_priv_a_i, 1'b0);
    assign pmp_allow_b_o = pmp_check(pmp_addr_b_i, pmp_acc_b_i, pmp_priv_b_i, pmp_wide_b_i);
    assign pmp_allow_c_o = pmp_check(pmp_addr_c_i, pmp_acc_c_i, pmp_priv_c_i, pmp_wide_c_i);
    assign pmp_allow_d_o = pmp_page_ok(pmp_page_d_i, pmp_priv_a_i);
    assign pmp_rdy_o = 3'b111;
    logic unused_pmp;
    assign unused_pmp = ^pmp_vld_i;
  end

  // PMP write locking: an entry is locked by its own L bit, and
  // pmpaddr[i] is also locked when entry i+1 is a locked TOR entry
  // (pmpaddr[i] forms its lower bound).
  function automatic logic pmp_locked(input int idx);
    pmp_locked = pmpcfg_q[idx][7] ||
        ((idx < 15) && pmpcfg_q[idx+1][7] &&
         (pmpcfg_q[idx+1][4:3] == 2'b01));
  endfunction

  // ------------------------------------------------------------
  // Sequential updates: CSR writes, xRET, trap entry, counters
  // ------------------------------------------------------------
  logic [1:0] ret_priv;
  assign ret_priv = (sys_op_i == 3'd2) ? {1'b0, mstatus_spp_q} : mstatus_mpp_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      priv_q <= PRIV_M;
      mstatus_mie_q <= 1'b0;
      mstatus_sie_q <= 1'b0;
      mstatus_mpie_q <= 1'b0;
      mstatus_spie_q <= 1'b0;
      mstatus_spp_q <= 1'b0;
      mstatus_mpp_q <= 2'b00;
      mstatus_mprv_q <= 1'b0;
      mstatus_sum_q <= 1'b0;
      mstatus_mxr_q <= 1'b0;
      mstatus_tvm_q <= 1'b0;
      mstatus_tw_q <= 1'b0;
      mstatus_tsr_q <= 1'b0;
      medeleg_q <= 64'd0;
      mideleg_q <= 64'd0;
      mie_q <= 64'd0;
      mtvec_q <= 64'd0;
      mcounteren_q <= 64'd0;
      fflags_q <= 5'd0;
      frm_q <= 3'd0;
      mstatus_fs_q <= 2'd0;
      mstatus_vs_q <= 2'd0;
      vtype_vill_q <= 1'b1;
      vtype_vma_q <= 1'b0;
      vtype_vta_q <= 1'b0;
      vtype_vsew_q <= 3'd0;
      vtype_vlmul_q <= 3'd0;
      vl_q <= 10'd0;
      vstart_q <= 64'd0;
      vxsat_q <= 1'b0;
      vxrm_q <= 2'd0;
      mscratch_q <= 64'd0;
      mepc_q <= 64'd0;
      mcause_q <= 64'd0;
      mtval_q <= 64'd0;
      mip_ssip_q <= 1'b0;
      mip_seip_q <= 1'b0;
      mip_stip_q <= 1'b0;
      menvcfg_q <= 64'd0;
      mcountinhibit_q <= 64'd0;
      stvec_q <= 64'd0;
      scounteren_q <= 64'd0;
      sscratch_q <= 64'd0;
      sepc_q <= 64'd0;
      scause_q <= 64'd0;
      stval_q <= 64'd0;
      senvcfg_q <= 64'd0;
      satp_q <= 64'd0;
      mcycle_q <= 64'd0;
      minstret_q <= 64'd0;
      mtime_q <= 64'd0;
      tmr_q <= 64'd0;
      tmr_irqs_q <= 32'd0;
      tmr_excs_q <= 32'd0;
      for (int i = 0; i < 16; i++) begin
        pmpcfg_q[i] <= 8'd0;
        pmpaddr_q[i] <= 64'd0;
      end
    end else begin
      // Free-running counters. CY/IR inhibit mcycle/minstret
      // only: `time` is a real-time counter and must advance
      // even while CY is inhibited (OpenSBI PMU stop-all relies
      // on this distinction; Linux takes its clocksource here).
      mtime_q <= time_i;
      tmr_q <= tmr_q + 64'd1;
      if (trap_take_i) begin
        if (trap_is_irq) tmr_irqs_q <= tmr_irqs_q + 32'd1;
        else             tmr_excs_q <= tmr_excs_q + 32'd1;
      end
      if (!mcountinhibit_q[0]) mcycle_q <= mcycle_q + 64'd1;
      if ((retire_i != 2'd0) && !mcountinhibit_q[2]) begin
        minstret_q <= minstret_q + ((retire_i == 2'b11) ? 64'd2 : 64'd1);
      end
      // FPU side effects (explicit CSR writes in the chain
      // below win on the same edge by statement order).
      if (fflags_we_i) fflags_q <= fflags_q | fflags_i;
      if (fp_dirty_i) mstatus_fs_q <= 2'b11;
      if (vec_dirty_i) mstatus_vs_q <= 2'b11;
      if (vxsat_set_i) vxsat_q <= 1'b1;
      if (vl_we_i) vl_q <= vl_wdata_i;
      if (vstart_we_i) vstart_q <= vstart_wdata_i;
      // vsetvl* commit (EX). Setting vill zeroes vl and the
      // remaining vtype fields; vstart always clears.
      if (vset_en_i) begin
        vtype_vill_q <= vset_vill;
        vtype_vma_q <= !vset_vill && vset_vtype_i[7];
        vtype_vta_q <= !vset_vill && vset_vtype_i[6];
        vtype_vsew_q <= vset_vill ? 3'd0 : vset_vtype_i[5:3];
        vtype_vlmul_q <= vset_vill ? 3'd0 : vset_vtype_i[2:0];
        vl_q <= vset_vl_o[9:0];
        vstart_q <= 64'd0;
        mstatus_vs_q <= 2'b11;
      end

      if (trap_take_i) begin
        priv_q <= trap_priv_o;
        if (trap_to_s) begin
          sepc_q <= trap_pc_i;
          scause_q <= trap_cause_i;
          stval_q <= trap_tval_i;
          mstatus_spie_q <= mstatus_sie_q;
          mstatus_sie_q <= 1'b0;
          mstatus_spp_q <= priv_q[0];
        end else begin
          mepc_q <= trap_pc_i;
          mcause_q <= trap_cause_i;
          mtval_q <= trap_tval_i;
          mstatus_mpie_q <= mstatus_mie_q;
          mstatus_mie_q <= 1'b0;
          mstatus_mpp_q <= priv_q;
        end
        // MPRV is NOT cleared by trap entry (only by an xRET
        // returning to a non-M mode, below).
      end else if (ret_en_i) begin
        // xRET (sys_op 1 = MRET, 2 = SRET)
        priv_q <= ret_priv;
        if (sys_op_i == 3'd1) begin
          mstatus_mie_q <= mstatus_mpie_q;
          mstatus_mpie_q <= 1'b1;
          mstatus_mpp_q <= 2'b00;
          if (ret_priv != PRIV_M) mstatus_mprv_q <= 1'b0;
        end else begin
          mstatus_sie_q <= mstatus_spie_q;
          mstatus_spie_q <= 1'b1;
          mstatus_spp_q <= 1'b0;
        end
      end else if (wr_en_i && !illegal_o) begin
        unique case (addr_i)
          12'h001: fflags_q <= wdata_i[4:0];
          12'h002: frm_q <= wdata_i[2:0];
          12'h003: begin
            fflags_q <= wdata_i[4:0];
            frm_q <= wdata_i[7:5];
          end
          12'h008: vstart_q <= wdata_i;
          12'h009: vxsat_q <= wdata_i[0];
          12'h00A: vxrm_q <= wdata_i[1:0];
          12'h00F: begin
            vxsat_q <= wdata_i[0];
            vxrm_q <= wdata_i[2:1];
          end
          12'h100: begin  // sstatus
            mstatus_sie_q <= wdata_i[1];
            mstatus_spie_q <= wdata_i[5];
            mstatus_spp_q <= wdata_i[8];
            mstatus_sum_q <= wdata_i[18];
            mstatus_mxr_q <= wdata_i[19];
            mstatus_fs_q <= wdata_i[14:13];
            mstatus_vs_q <= wdata_i[10:9];
          end
          12'h104: mie_q <= (mie_q & ~mideleg_q) | (wdata_i & mideleg_q);
          12'h105: stvec_q <= {wdata_i[63:2], (wdata_i[1:0] < 2'd2) ? wdata_i[1:0] : 2'd0};
          12'h106: scounteren_q <= wdata_i & 64'h7FF;  // CY|TM|IR|HPM3-10 exist
          12'h10A: senvcfg_q <= wdata_i;
          12'h140: sscratch_q <= wdata_i;
          12'h141: sepc_q <= {wdata_i[63:1], 1'b0};
          12'h142: scause_q <= wdata_i;
          12'h143: stval_q <= wdata_i;
          12'h144: if (mideleg_q[1]) mip_ssip_q <= wdata_i[1];
          12'h180: begin  // satp MODE is WARL: only Bare/Sv39 stick
            if ((wdata_i[63:60] == 4'd0) || (wdata_i[63:60] == 4'd8)) begin
              satp_q <= wdata_i;
            end
          end
          12'h300: begin  // mstatus
            mstatus_sie_q <= wdata_i[1];
            mstatus_mie_q <= wdata_i[3];
            mstatus_spie_q <= wdata_i[5];
            mstatus_mpie_q <= wdata_i[7];
            mstatus_spp_q <= wdata_i[8];
            mstatus_mpp_q <= (wdata_i[12:11] == 2'b10) ? 2'b00 : wdata_i[12:11];
            mstatus_mprv_q <= wdata_i[17];
            mstatus_sum_q <= wdata_i[18];
            mstatus_mxr_q <= wdata_i[19];
            mstatus_tvm_q <= wdata_i[20];
            mstatus_tw_q <= wdata_i[21];
            mstatus_tsr_q <= wdata_i[22];
            mstatus_fs_q <= wdata_i[14:13];
            mstatus_vs_q <= wdata_i[10:9];
          end
          12'h302: medeleg_q <= wdata_i & 64'hB35D;
          12'h303: mideleg_q <= wdata_i & 64'h222;
          12'h304: mie_q <= wdata_i & 64'hAAA;
          12'h305: mtvec_q <= {wdata_i[63:2], (wdata_i[1:0] < 2'd2) ? wdata_i[1:0] : 2'd0};
          12'h306: mcounteren_q <= wdata_i & 64'h7FF;  // CY|TM|IR|HPM3-10 exist
          12'h30A: menvcfg_q <= wdata_i;
          12'h320: mcountinhibit_q <= wdata_i & 64'h7FD;  // CY|IR|HPM3-10 exist
          12'h340: mscratch_q <= wdata_i;
          12'h341: mepc_q <= {wdata_i[63:1], 1'b0};
          12'h342: mcause_q <= wdata_i;
          12'h343: mtval_q <= wdata_i;
          12'h344: begin
            mip_ssip_q <= wdata_i[1];
            mip_stip_q <= wdata_i[5];
            mip_seip_q <= wdata_i[9];
          end
          12'h3A0: begin
            for (int i = 0; i < 8; i++) begin
              if (!pmpcfg_q[i][7]) begin
                // Bits 6:5 are reserved (read zero); W without R
                // is reserved: clear W and X (WARL, matching
                // Sail's PMP_ClearPermissions).
                pmpcfg_q[i] <= wdata_i[i*8 +: 8] &
                               ((wdata_i[i*8+1] && (wdata_i[i*8] == 1'b0)) ? 8'h99 : 8'h9F);
              end
            end
          end
          12'h3A2: begin
            for (int i = 0; i < 8; i++) begin
              if (!pmpcfg_q[i+8][7]) begin
                pmpcfg_q[i+8] <= wdata_i[i*8 +: 8] &
                                 ((wdata_i[i*8+1] && (wdata_i[i*8] == 1'b0)) ? 8'h99 : 8'h9F);
              end
            end
          end
          12'hB00: mcycle_q <= wdata_i;
          // Its own retirement, still to come, brings it to wdata_i.
          12'hB02: minstret_q <= wdata_i - 64'(!mcountinhibit_q[2]);
          default: begin
            if ((addr_i >= 12'h3B0) && (addr_i <= 12'h3BF)) begin
              if (!pmp_locked(int'(addr_i[3:0]))) begin
                pmpaddr_q[addr_i[3:0]] <= {10'd0, wdata_i[53:0]};
              end
            end
            // mhpmcounter/mhpmevent: below. Read-only CSRs: already
            // faulted via illegal_o.
          end
        endcase
      end
    end
  end
endmodule
`default_nettype wire
