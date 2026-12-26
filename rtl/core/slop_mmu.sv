// Sv39 + Svnapot MMU for the in-house core (issue #18 stage 3b).
//
// One unified 32-entry fully-associative TLB with two
// combinational lookup ports (fetch and data) and a single
// page-table walker that borrows the core's data-memory port.
// Data misses preempt fetch walks (the MEM instruction is older
// and stalls the whole pipeline); fetch walks yield the port
// to MEM accesses cycle by cycle via walk_grant_i. A walk that
// ends without consuming its PTE read (walk_abandon_o) leaves
// that read's response to the core to drop.
//
// Policies:
// - Translation is on iff satp.MODE == Sv39 and the effective
//   privilege is S or U; otherwise VA passes as PA.
// - Hardware A/D update (Svadu semantics): the walker writes
//   the leaf PTE back with A (and D for stores) set. A TLB hit
//   with A=0 — impossible after a fill — or a store hit with
//   D=0 re-enters the walker to perform the update. The read
//   and the write-back are atomic: from the leaf read to its
//   write-back the walker keeps the data port (walk_lock_o), so
//   no store can reach that PTE in between and be overwritten.
// - SFENCE.VMA flushes the whole TLB (operands ignored; a full
//   flush is always a legal implementation of any SFENCE).
// - Faults are reported as page faults or access faults
//   (PTE-access PMP denial); the core picks the cause code
//   from the access type. The physical-address PMP check on
//   the translated address itself stays in the core.
`default_nettype none
module slop_mmu #(
    // FPGA timing structures (#53, slop_cache_pkg::FPGA_TIMING):
    // one-hot port lookups; registered data translation (the dl_*
    // lookup port below); fetch page register (g_ireg).
    parameter bit FPGA_TIMING = 1'b0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire [63:0] satp_i,
    input  wire        sum_i,
    input  wire        mxr_i,
    input  wire        flush_i,        // SFENCE commits: clear TLB + walk
    input  wire        abort_i,        // trap taken: kill walk + fault state
    // Fetch lookup (priv = current privilege, access = execute)
    input  wire [63:0] if_va_i,
    input  wire [1:0]  if_priv_i,
    output logic [63:0] if_pa_o,
    output logic       if_ok_o,        // PA usable this cycle
    output logic       if_fault_o,     // definitive fault this cycle
    output logic       if_fault_page_o, // 1 page, 0 access
    // Data lookup
    input  wire [63:0] d_va_i,
    input  wire        d_write_i,
    input  wire [1:0]  d_priv_i,
    input  wire        d_valid_i,
    input  wire        d_done_i,       // MEM moves on: drop its walk fault
    output logic [63:0] d_pa_o,
    output logic       d_ok_o,
    output logic       d_fault_o,
    output logic       d_fault_page_o,
    // Registered data translation (FPGA_TIMING only, #53). The d_*
    // inputs above stay MEM's access (walk requests, A/D class) and
    // d_valid_i its data_access, but the d_* outputs become a
    // register: the lookup of the dl_* port (EX's access, or MEM's
    // own while it waits for a translation or sequences a vector
    // load/store) captured when dl_ld_i, usable when dl_vld_i was
    // set with it and no TLB or walk-fault update has landed since.
    // dl_mem_i: the access is MEM's own (not EX's).
    // A data walk then starts from that register (miss) instead of
    // the combinational lookup, and a walk end costs a replay cycle.
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [63:0] dl_va_i,
    input  wire        dl_write_i,
    input  wire        dl_mem_i,
    input  wire        dl_ld_i,
    input  wire        dl_vld_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // Walker memory port (muxed onto the core data port)
    output logic       walk_req_o,     // wants the port this cycle
    output logic       walk_abandon_o, // walk ends without its PTE read
    output logic       walk_lock_o,    // A/D read-modify-write: keep the port
    output logic [63:0] walk_addr_o,
    output logic       walk_we_o,      // A/D writeback (8-byte store)
    output logic [63:0] walk_wdata_o,
    output logic [1:0]  walk_acc_o,    // PMP access class: 0 read, 1 write
    input  wire        walk_grant_i,   // port granted: consume rdata
    input  wire [63:0] walk_rdata_i,
    input  wire        walk_pmp_allow_i
);
  // ------------------------------------------------------------
  // TLB (32 entries, fully associative, round-robin fill)
  // ------------------------------------------------------------
  typedef struct packed {
    logic        valid;
    logic [15:0] asid;    // satp ASID
    logic [26:0] vpn;     // VA[38:12]
    logic [43:0] ppn;     // PA[55:12]
    logic [1:0]  level;   // leaf level: 0 = 4K, 1 = 2M, 2 = 1G
    logic        napot;   // 64K contiguous (level 0 only)
    logic        r, w, x, u, g, a, d;
  } tlb_entry_t;

  tlb_entry_t tlb_q [0:31];
  logic [4:0]  fill_ptr_q;

  logic        satp_sv39;
  logic [15:0] satp_asid;
  assign satp_sv39 = (satp_i[63:60] == 4'd8);
  assign satp_asid = satp_i[59:44];

  /* verilator lint_off UNUSEDSIGNAL */  // low VA bits pass through PA muxes
  // (Expression form, no early returns: Verilator attributes no
  // coverage to return statements in inlined functions.)
  function automatic logic entry_match(
      input tlb_entry_t e, input logic [63:0] va, input logic [15:0] asid);
    logic [26:0] vpn;
    vpn = va[38:12];
    entry_match = e.valid && (e.g || (e.asid == asid)) &&
        ((e.level == 2'd2) ? (vpn[26:18] == e.vpn[26:18]) :
         (e.level == 2'd1) ? (vpn[26:9] == e.vpn[26:9]) :
         e.napot           ? (vpn[26:4] == e.vpn[26:4]) :
                             (vpn == e.vpn));
  endfunction

  function automatic logic [63:0] entry_pa(
      input tlb_entry_t e, input logic [63:0] va);
    entry_pa = (e.level == 2'd2) ? {8'd0, e.ppn[43:18], va[29:0]} :
               (e.level == 2'd1) ? {8'd0, e.ppn[43:9], va[20:0]} :
               e.napot           ? {8'd0, e.ppn[43:4], va[15:0]} :
                                   {8'd0, e.ppn, va[11:0]};
  endfunction

  // Permission of an access against one leaf/TLB entry.
  // acc: 0 read, 1 write, 2 execute.
  function automatic logic perm_ok(
      input tlb_entry_t e, input logic [1:0] priv,
      input logic [1:0] acc, input logic sum, input logic mxr);
    logic u_ok, rwx_ok;
    if (priv == 2'b00)      u_ok = e.u;                 // U needs U=1
    else if (acc == 2'd2)   u_ok = !e.u;                // S fetch: U=0
    else                    u_ok = !e.u || sum;         // S data
    if (acc == 2'd2)        rwx_ok = e.x;
    else if (acc == 2'd1)   rwx_ok = e.w;
    else                    rwx_ok = e.r || (mxr && e.x);
    return u_ok && rwx_ok;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */  // only the VPN slices are inputs
  function automatic logic canonical(input logic [63:0] va);
    return (va[63:39] == {25{va[38]}});
  endfunction

  // Find a matching entry; returns its index (valid bit = bit 5).
  function automatic logic [5:0] find_entry(
      input logic [63:0] va, input logic [15:0] asid);
    find_entry = 6'd0;
    for (int i = 0; i < 32; i++) begin
      if (entry_match(tlb_q[i], va, asid)) begin
        find_entry = {1'b1, 5'(i)};
      end
    end
  endfunction

  // A port lookup: hit, the selected entry, and that entry's
  // verdicts for the access (perm_ok; A, and D for a store). Index
  // form, main's find_entry: the reference the FPGA_TIMING one-hot
  // form is checked against in simulation.
  typedef struct packed {
    logic       hit;
    logic       perm;
    logic       ad_ok;
    tlb_entry_t e;
  } lookup_t;

  function automatic lookup_t lookup_idx(
      input logic [63:0] va, input logic [15:0] asid,
      input logic [1:0] priv, input logic [1:0] acc,
      input logic sum, input logic mxr);
    logic [5:0] f;
    lookup_t    r;
    f = find_entry(va, asid);
    r.hit = f[5];
    r.e = tlb_q[f[4:0]];
    r.perm = perm_ok(r.e, priv, acc, sum, mxr);
    r.ad_ok = r.e.a && ((acc != 2'd1) || r.e.d);
    return r;
  endfunction

  // One-hot form of lookup_idx (FPGA_TIMING, #53), same result on a
  // hit: the match bits, the highest matching index kept by a mask
  // (no match above it: find_entry's rule), and an AND-OR select of
  // the entry and of per-entry verdicts computed beside the match,
  // instead of a priority encoder feeding a 32:1 entry mux and the
  // verdicts. Written as vector reductions: an accumulating loop
  // synthesizes back into a chain.
  function automatic lookup_t lookup_1h(
      input logic [63:0] va, input logic [15:0] asid,
      input logic [1:0] priv, input logic [1:0] acc,
      input logic sum, input logic mxr);
    logic [31:0] m, sel, perm_v, ad_v, col;
    logic [$bits(tlb_entry_t)-1:0] e;
    lookup_t     r;
    for (int i = 0; i < 32; i++) begin
      m[i] = entry_match(tlb_q[i], va, asid);
      perm_v[i] = perm_ok(tlb_q[i], priv, acc, sum, mxr);
      ad_v[i] = tlb_q[i].a && ((acc != 2'd1) || tlb_q[i].d);
    end
    for (int i = 0; i < 32; i++) sel[i] = m[i] && ((m >> (i + 1)) == 32'd0);
    for (int b = 0; b < $bits(tlb_entry_t); b++) begin
      for (int i = 0; i < 32; i++) col[i] = tlb_q[i][b];
      e[b] = |(sel & col);
    end
    r.hit = |m;
    r.perm = |(sel & perm_v);
    r.ad_ok = |(sel & ad_v);
    r.e = e;
    return r;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------------------
  // Lookups
  // ------------------------------------------------------------
  // Recorded walk fault (held until the core consumes it; killed
  // by abort/flush, and only ever matched against the faulting VA).
  logic        wf_valid_q, wf_is_data_q, wf_page_q;
  logic [63:0] wf_va_q;

  logic        if_trans, d_trans;
  assign if_trans = satp_sv39 && (if_priv_i != 2'b11);
  assign d_trans  = satp_sv39 && (d_priv_i != 2'b11);

  // A port's verdict for one access (FPGA_TIMING; fault gated by
  // valid): main's fetch and data port logic as a function of a
  // lookup, the port (data) choosing which recorded walk fault
  // applies.
  typedef struct packed {
    logic [63:0] pa;
    logic        ok, fault, page;
  } dres_t;

  /* verilator lint_off UNUSEDSIGNAL */  // only the PA fields of .e are read
  function automatic dres_t port_result(
      input logic [63:0] va, input logic valid, input logic data,
      input logic trans, input lookup_t lk);
    dres_t r;
    r.pa = va;
    r.ok = 1'b0;
    r.fault = 1'b0;
    r.page = 1'b1;
    if (!trans) begin
      r.ok = 1'b1;
    end else if (!canonical(va)) begin
      r.fault = valid;
    end else if (wf_valid_q && (wf_is_data_q == data) && (wf_va_q == va)) begin
      // A recorded walk fault supersedes a stale TLB hit that
      // triggered the re-walk (a store with D=0 whose PTE changed).
      r.fault = valid;
      r.page = wf_page_q;
    end else if (lk.hit) begin
      r.pa = entry_pa(lk.e, va);
      if (!lk.perm) begin
        r.fault = valid;
      end else if (lk.ad_ok) begin
        r.ok = 1'b1;  // A=0, or a store with D=0, is walked again
      end
    end
    return r;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic miss_f, miss_d;
  logic [1:0]  d_acc;
  assign d_acc = d_write_i ? 2'd1 : 2'd0;

  // ------------------------------------------------------------
  // Page-table walker
  // ------------------------------------------------------------
  typedef enum logic [1:0] {W_IDLE, W_READ, W_UPD} walk_state_e;
  walk_state_e state_q;
  logic        req_is_data_q;
  logic [63:0] req_va_q;
  logic [1:0]  req_acc_q, req_priv_q, level_q;
  logic [15:0] req_asid_q;
  logic [63:0] pte_addr_q, pte_q;

  assign walk_req_o = (state_q != W_IDLE);
  assign walk_addr_o = pte_addr_q;
  assign walk_we_o = (state_q == W_UPD);
  assign walk_acc_o = walk_we_o ? 2'd1 : 2'd0;

  // Combinational leaf evaluation of the PTE on the port.
  // (PTE RSW bits [9:8] are software's; the walker ignores them.)
  /* verilator lint_off UNUSEDSIGNAL */
  logic        pte_leaf, pte_fault, pte_needs_upd;
  tlb_entry_t  fill_entry;
  always_comb begin
    logic [63:0] pte;
    pte = walk_rdata_i;
    pte_leaf = pte[1] || pte[3];                       // R or X
    pte_fault = 1'b0;
    if (!pte[0] || (!pte[1] && pte[2])) pte_fault = 1'b1;   // !V, W w/o R
    if (pte[62:54] != 9'd0) pte_fault = 1'b1;               // PBMT/reserved
    if (!pte_leaf && (pte[7] || pte[6] || pte[4])) begin
      pte_fault = 1'b1;                                     // non-leaf D/A/U
    end
    if (!pte_leaf && (level_q == 2'd0)) pte_fault = 1'b1;
    if (pte[63] && !(pte_leaf && (level_q == 2'd0) &&
                     (pte[13:10] == 4'b1000))) begin
      pte_fault = 1'b1;                                     // bad NAPOT use of N
    end
    if (pte_leaf && (level_q == 2'd2) && (pte[27:10] != 18'd0)) begin
      pte_fault = 1'b1;                                     // misaligned 1G
    end
    if (pte_leaf && (level_q == 2'd1) && (pte[18:10] != 9'd0)) begin
      pte_fault = 1'b1;                                     // misaligned 2M
    end
    // Candidate TLB entry (also used for the permission check).
    fill_entry = '0;
    fill_entry.valid = 1'b1;
    fill_entry.asid = req_asid_q;
    fill_entry.vpn = req_va_q[38:12];
    fill_entry.ppn = pte[53:10];
    fill_entry.level = level_q;
    fill_entry.napot = pte[63];
    fill_entry.r = pte[1];
    fill_entry.w = pte[2];
    fill_entry.x = pte[3];
    fill_entry.u = pte[4];
    fill_entry.g = pte[5];
    fill_entry.a = 1'b1;  // walker guarantees A/D before filling
    fill_entry.d = pte[7] || (req_acc_q == 2'd1);
    if (pte_leaf && !pte_fault &&
        !perm_ok(fill_entry, req_priv_q, req_acc_q, sum_i, mxr_i)) begin
      pte_fault = 1'b1;
    end
    pte_needs_upd = !pte[6] || ((req_acc_q == 2'd1) && !pte[7]);
  end
  assign walk_wdata_o = pte_q | (64'd1 << 6) |
                        ((req_acc_q == 2'd1) ? (64'd1 << 7) : 64'd0);

  // Walk abandonment. An older data miss preempts a fetch walk in
  // W_READ, which then does not consume its PTE read. That read may
  // already be on the port, or be issued in this very cycle (a data
  // miss in MEM leaves the port to the walker), and its response
  // would otherwise be taken as the next walk's PTE (issue #73: the
  // preempting data walk took the fetch walk's root entry).
  // walk_abandon_o makes the core drop that response.
  assign walk_abandon_o = (state_q == W_READ) && !req_is_data_q && miss_d;

  // A/D update atomicity. A leaf PTE that needs A/D was read in
  // the walker's last port access; MEM going before the write-back
  // could store to that PTE (an older store, under a fetch walk)
  // and then be overwritten by the stale pte_q|A. walk_lock_o
  // gives the walker the port in W_UPD. The port is free when the
  // lock starts (the leaf read just completed), so nothing gets in
  // between.
  assign walk_lock_o = (state_q == W_UPD);

`ifndef SYNTHESIS
  // Simulation checks are armed by the first reset edge (pre-reset
  // state is arbitrary under +verilator+rand+reset+2).
  logic chk_live_q;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_live_q <= 1'b0;
    else chk_live_q <= 1'b1;
  end
`endif

  // Fetch port. Main: the if_* outputs are the combinational lookup
  // of the fetch VA. FPGA_TIMING (#53) step 7: IF translates from
  // it_q, the last OK translated fetch page and the context it was
  // looked up in (privilege, satp mode and ASID: the TLB's own match
  // key), so fetch_stall, the I$ request and fetch PMP start from a
  // page compare. A fetch outside it waits a cycle while the full
  // lookup is registered in ir_q (tagged with its VA and context): an
  // OK result loads it_q, a fault is delivered from ir_q, and a miss
  // starts the walk from ir_q. ir_q is not used in the cycle after a
  // walk end, flush or abort (ichg_q), so a just-filled entry never
  // starts a second walk; it_q is dropped by SFENCE and traps. A TLB
  // fill keeps it_q: a cached OK translation stays usable until SFENCE.
  if (FPGA_TIMING) begin : g_ireg
    logic         ichg_d, ichg_q, it_valid_q, it_hit, ir_live;
    logic [21:0]  ctx, it_ctx_q, ir_ctx_q;
    logic [63:12] it_va_q, it_pa_q;
    logic [63:0]  ir_va_q;
    dres_t        if_res, ir_q;
    /* verilator lint_off UNUSEDSIGNAL */  // only the PA fields of .e are read
    lookup_t      if_lk;
    /* verilator lint_on UNUSEDSIGNAL */
    assign if_lk = lookup_1h(if_va_i, satp_asid, if_priv_i, 2'd2, sum_i, mxr_i);
    assign ctx = {if_priv_i, satp_i[63:60], satp_asid};
    assign if_res = port_result(if_va_i, 1'b1, 1'b0, if_trans, if_lk);
    assign ichg_d = flush_i || abort_i ||
                    ((state_q != W_IDLE) && walk_grant_i);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ichg_q <= 1'b0;
        it_valid_q <= 1'b0;
        it_va_q <= '0;
        it_pa_q <= '0;
        it_ctx_q <= '0;
        ir_q <= '0;
        ir_va_q <= 64'd0;
        ir_ctx_q <= '0;
      end else begin
        ichg_q <= ichg_d;
        ir_q <= if_res;
        ir_va_q <= if_va_i;
        ir_ctx_q <= ctx;
        if (flush_i || abort_i) begin
          it_valid_q <= 1'b0;
        end else if (if_trans && if_res.ok) begin
          it_valid_q <= 1'b1;
          it_va_q <= if_va_i[63:12];
          it_pa_q <= if_res.pa[63:12];
          it_ctx_q <= ctx;
        end
      end
    end
    assign it_hit = it_valid_q && (it_va_q == if_va_i[63:12]) &&
                    (it_ctx_q == ctx);
    assign ir_live = !ichg_q && (ir_va_q == if_va_i) && (ir_ctx_q == ctx);
    assign if_pa_o = if_trans ? {it_pa_q, if_va_i[11:0]} : if_va_i;
    assign if_ok_o = !if_trans || it_hit;
    assign if_fault_o = if_trans && !it_hit && ir_live && ir_q.fault;
    assign if_fault_page_o = ir_q.page;
    assign miss_f = if_trans && !it_hit && ir_live && !ir_q.ok && !ir_q.fault;
`ifndef SYNTHESIS
    // Every cycle: a one-hot hit is an index hit with the same entry
    // and verdicts (the D port's check is in g_dreg). Every cycle IF
    // uses it_q, the full lookup of the fetch VA is a miss or the same
    // page (no SFENCE since), unless it_q was loaded before the last
    // TLB write: a re-walk may have re-read a PTE changed without
    // SFENCE, and either translation is then legal.
    lookup_t if_ref;
    logic    it_old_q;
    assign if_ref = lookup_idx(if_va_i, satp_asid, if_priv_i, 2'd2, sum_i, mxr_i);
    always_ff @(posedge clk_i) begin
      if (ichg_d) it_old_q <= 1'b1;
      else if (if_trans && if_res.ok) it_old_q <= 1'b0;
      if ((if_lk.hit != if_ref.hit) || (if_lk.hit && (if_lk != if_ref)))
        $error("slop_mmu: one-hot TLB lookup differs from find_entry");
      if (chk_live_q && if_trans && it_hit && !it_old_q &&
          (if_res.fault || (if_res.ok && (if_res.pa[63:12] != it_pa_q))))
        $error("slop_mmu: fetch page register differs from the I-port lookup");
    end
`endif
  end else begin : g_ireg_off
    always_comb begin
      logic [5:0] f;
      tlb_entry_t e;
      if_pa_o = if_va_i;
      if_ok_o = 1'b0;
      if_fault_o = 1'b0;
      if_fault_page_o = 1'b1;
      f = find_entry(if_va_i, satp_asid);
      e = tlb_q[f[4:0]];
      if (!if_trans) begin
        if_ok_o = 1'b1;
      end else if (!canonical(if_va_i)) begin
        if_fault_o = 1'b1;
      end else if (wf_valid_q && !wf_is_data_q && (wf_va_q == if_va_i)) begin
        // A recorded walk fault supersedes a stale TLB hit that
        // triggered the re-walk.
        if_fault_o = 1'b1;
        if_fault_page_o = wf_page_q;
      end else if (f[5]) begin
        if_pa_o = entry_pa(e, if_va_i);
        if (!perm_ok(e, if_priv_i, 2'd2, sum_i, mxr_i)) begin
          if_fault_o = 1'b1;
        end else if (e.a) begin
          if_ok_o = 1'b1;  // A=0 is walked again
        end
      end
    end
    assign miss_f = if_trans && !if_ok_o && !if_fault_o;
  end

  // Data port. Main: the d_* outputs are the combinational lookup of
  // MEM's access. FPGA_TIMING (#53): they are mt_q, the lookup of the
  // dl_* port registered on dl_ld_i, so MEM's PMP check, request and
  // exception logic start from flops. mt_q is live while dl_vld_i was
  // set with it and no update that can change a data lookup (TLB
  // write, flush, abort, data walk fault: chg_q) has landed since its
  // capture; otherwise the core replays MEM's access on the port. A
  // data walk starts from a live miss in mt_q, so a just-filled entry
  // or a just-recorded fault never starts a second walk. A capture of
  // EX's access that matches the recorded walk fault is not valid:
  // main applies the record to MEM's access only while MEM presents
  // its VA, so MEM replays its own lookup then (+1 cycle).
  if (FPGA_TIMING) begin : g_dreg
    logic  dl_wf, chg_d, chg_q, mt_valid_q, mt_live;
    logic [1:0] dl_acc;
    dres_t dl_res, mt_q;
    /* verilator lint_off UNUSEDSIGNAL */  // only the PA fields of .e are read
    lookup_t d_lk;
    /* verilator lint_on UNUSEDSIGNAL */
    assign dl_acc = dl_write_i ? 2'd1 : 2'd0;
    assign d_lk = lookup_1h(dl_va_i, satp_asid, d_priv_i, dl_acc, sum_i, mxr_i);
    assign dl_res = port_result(dl_va_i, 1'b1, 1'b1, d_trans, d_lk);
    assign dl_wf = wf_valid_q && wf_is_data_q && (wf_va_q == dl_va_i);
    // Every TLB write and every walk fault is on a walker grant.
    assign chg_d = flush_i || abort_i ||
                   ((state_q != W_IDLE) && walk_grant_i);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mt_q <= '0;
        mt_valid_q <= 1'b0;
        chg_q <= 1'b0;
      end else begin
        chg_q <= chg_d;
        if (dl_ld_i) begin
          mt_q <= dl_res;
          mt_valid_q <= dl_vld_i && (dl_mem_i || !dl_wf);
        end
      end
    end
    assign mt_live = mt_valid_q && !chg_q;
    assign d_pa_o = mt_q.pa;
    assign d_ok_o = mt_live && mt_q.ok;
    assign d_fault_o = d_valid_i && mt_live && mt_q.fault;
    assign d_fault_page_o = mt_q.page;
    assign miss_d = d_valid_i && mt_live && !mt_q.ok && !mt_q.fault;
`ifndef SYNTHESIS
    // Every cycle: the one-hot D lookup equals find_entry, and
    // whenever MEM uses mt_q it equals the lookup of MEM's own access
    // in MEM's context (d_*), so the port's EX lookup saw MEM's
    // translation context. Only a capture of MEM's own access that
    // matched the recorded walk fault is exempt, once the record no
    // longer applies to MEM's VA (it may drop, e.g. at a fetch walk
    // start, before MEM uses the capture); EX's such capture is not
    // valid.
    lookup_t dl_ref, s_lk;
    dres_t   s_res;
    logic    mt_wf_q, mt_mem_q, wf_mem;
    assign dl_ref = lookup_idx(dl_va_i, satp_asid, d_priv_i, dl_acc, sum_i, mxr_i);
    assign s_lk = lookup_idx(d_va_i, satp_asid, d_priv_i, d_acc, sum_i, mxr_i);
    assign s_res = port_result(d_va_i, 1'b1, 1'b1, d_trans, s_lk);
    assign wf_mem = wf_valid_q && wf_is_data_q && (wf_va_q == d_va_i);
    always_ff @(posedge clk_i) begin
      if (dl_ld_i) begin
        mt_wf_q <= dl_wf;
        mt_mem_q <= dl_mem_i;
      end
      if ((d_lk.hit != dl_ref.hit) || (d_lk.hit && (d_lk != dl_ref)))
        $error("slop_mmu: one-hot TLB lookup differs from find_entry");
      if (chk_live_q && d_valid_i && mt_live &&
          !(mt_wf_q && mt_mem_q && !wf_mem) &&
          ((mt_q.ok != s_res.ok) || (mt_q.fault != s_res.fault) ||
           (mt_q.ok && (mt_q.pa != s_res.pa)) ||
           (mt_q.fault && (mt_q.page != s_res.page))))
        $error("slop_mmu: registered data translation differs from MEM's lookup");
    end
`endif
  end else begin : g_dreg_off
    always_comb begin
      logic [5:0] f;
      tlb_entry_t e;
      d_pa_o = d_va_i;
      d_ok_o = 1'b0;
      d_fault_o = 1'b0;
      d_fault_page_o = 1'b1;
      f = find_entry(d_va_i, satp_asid);
      e = tlb_q[f[4:0]];
      if (!d_trans) begin
        d_ok_o = 1'b1;
      end else if (!canonical(d_va_i)) begin
        d_fault_o = d_valid_i;
      end else if (wf_valid_q && wf_is_data_q && (wf_va_q == d_va_i)) begin
        d_fault_o = d_valid_i;
        d_fault_page_o = wf_page_q;
      end else if (f[5]) begin
        d_pa_o = entry_pa(e, d_va_i);
        if (!perm_ok(e, d_priv_i, d_acc, sum_i, mxr_i)) begin
          d_fault_o = d_valid_i;
        end else if (e.a && (!d_write_i || e.d)) begin
          d_ok_o = 1'b1;
        end
      end
    end
    assign miss_d = d_valid_i && d_trans && !d_ok_o && !d_fault_o;
  end

  // Fill target: reuse an existing (A/D-stale) entry for this VA
  // so a re-walk never leaves a duplicate for lookups to find.
  logic [5:0] exist_f;
  logic [4:0] fill_idx;
  assign exist_f = find_entry(req_va_q, req_asid_q);
  assign fill_idx = exist_f[5] ? exist_f[4:0] : fill_ptr_q;

  /* verilator lint_off UNUSEDSIGNAL */  // only the VPN slice is read
  function automatic logic [63:0] pte_addr(
      input logic [43:0] base_ppn, input logic [63:0] va,
      input logic [1:0] level);
    logic [8:0] vpn_i;
    if (level == 2'd2)      vpn_i = va[38:30];
    else if (level == 2'd1) vpn_i = va[29:21];
    else                    vpn_i = va[20:12];
    return {8'd0, base_ppn, 12'd0} + {52'd0, vpn_i, 3'd0};
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= W_IDLE;
      fill_ptr_q <= 5'd0;
      wf_valid_q <= 1'b0;
      req_is_data_q <= 1'b0;
      req_va_q <= 64'd0;
      req_acc_q <= 2'd0;
      req_priv_q <= 2'd0;
      req_asid_q <= 16'd0;
      level_q <= 2'd0;
      pte_addr_q <= 64'd0;
      pte_q <= 64'd0;
      wf_is_data_q <= 1'b0;
      wf_page_q <= 1'b1;
      wf_va_q <= 64'd0;
      for (int i = 0; i < 32; i++) tlb_q[i] <= '0;
    end else if (flush_i || abort_i) begin
      state_q <= W_IDLE;
      wf_valid_q <= 1'b0;
      if (flush_i) begin
        for (int i = 0; i < 32; i++) tlb_q[i].valid <= 1'b0;
      end
    end else begin
      // A recorded fault lives only while its port still presents
      // the faulting VA; anything else would negative-cache it. A
      // data fault also ends with its instruction (d_done_i): after a
      // fault-only-first trim, which does not trap, the next one can
      // present the same VA in another translation context.
      if (wf_valid_q &&
          ((wf_is_data_q && (d_done_i || (d_va_i != wf_va_q))) ||
           (!wf_is_data_q && (if_va_i != wf_va_q)))) begin
        wf_valid_q <= 1'b0;
      end
      unique case (state_q)
        W_IDLE: begin
          if (miss_d) begin
            state_q <= W_READ;
            req_is_data_q <= 1'b1;
            req_va_q <= d_va_i;
            req_acc_q <= d_acc;
            req_priv_q <= d_priv_i;
            req_asid_q <= satp_asid;
            level_q <= 2'd2;
            pte_addr_q <= pte_addr(satp_i[43:0], d_va_i, 2'd2);
            wf_valid_q <= 1'b0;
          end else if (miss_f) begin
            state_q <= W_READ;
            req_is_data_q <= 1'b0;
            req_va_q <= if_va_i;
            req_acc_q <= 2'd2;
            req_priv_q <= if_priv_i;
            req_asid_q <= satp_asid;
            level_q <= 2'd2;
            pte_addr_q <= pte_addr(satp_i[43:0], if_va_i, 2'd2);
            wf_valid_q <= 1'b0;
          end
        end
        W_READ: begin
          // An older data miss preempts a fetch walk.
          if (walk_abandon_o) begin
            req_is_data_q <= 1'b1;
            req_va_q <= d_va_i;
            req_acc_q <= d_acc;
            req_priv_q <= d_priv_i;
            req_asid_q <= satp_asid;
            level_q <= 2'd2;
            pte_addr_q <= pte_addr(satp_i[43:0], d_va_i, 2'd2);
          end else if (walk_grant_i) begin
            if (!walk_pmp_allow_i || pte_fault) begin
              // Implicit-access PMP denial, or a page fault.
              state_q <= W_IDLE;
              wf_valid_q <= 1'b1;
              wf_is_data_q <= req_is_data_q;
              wf_page_q <= walk_pmp_allow_i;
              wf_va_q <= req_va_q;
            end else if (!pte_leaf) begin
              level_q <= level_q - 2'd1;
              pte_addr_q <= pte_addr(walk_rdata_i[53:10], req_va_q,
                                     level_q - 2'd1);
            end else if (pte_needs_upd) begin
              pte_q <= walk_rdata_i;
              state_q <= W_UPD;
            end else begin
              state_q <= W_IDLE;
              tlb_q[fill_idx] <= fill_entry;
              if (!exist_f[5]) fill_ptr_q <= fill_ptr_q + 5'd1;
            end
          end
        end
        W_UPD: begin
          if (walk_grant_i) begin
            state_q <= W_IDLE;
            if (!walk_pmp_allow_i) begin
              wf_valid_q <= 1'b1;
              wf_is_data_q <= req_is_data_q;
              wf_page_q <= 1'b0;
              wf_va_q <= req_va_q;
            end else begin
              // Rebuild the fill entry from the stored PTE.
              tlb_q[fill_idx].valid <= 1'b1;
              tlb_q[fill_idx].asid <= req_asid_q;
              tlb_q[fill_idx].vpn <= req_va_q[38:12];
              tlb_q[fill_idx].ppn <= pte_q[53:10];
              tlb_q[fill_idx].level <= level_q;
              tlb_q[fill_idx].napot <= pte_q[63];
              tlb_q[fill_idx].r <= pte_q[1];
              tlb_q[fill_idx].w <= pte_q[2];
              tlb_q[fill_idx].x <= pte_q[3];
              tlb_q[fill_idx].u <= pte_q[4];
              tlb_q[fill_idx].g <= pte_q[5];
              tlb_q[fill_idx].a <= 1'b1;
              tlb_q[fill_idx].d <= pte_q[7] || (req_acc_q == 2'd1);
              if (!exist_f[5]) fill_ptr_q <= fill_ptr_q + 5'd1;
            end
          end
        end
        default: state_q <= W_IDLE;  // unused encodings recover
      endcase
    end
  end
endmodule
`default_nettype wire
