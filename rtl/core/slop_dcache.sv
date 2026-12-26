// L1 data cache: blocking, physically indexed/tagged,
// set-associative, write-back + write-allocate.
//
// Core side (one request in flight; see docs/CORE.md):
//   req_valid_i/req_ready_o handshake with {addr, op, wdata, be};
//   exactly one rsp_valid_o pulse per accepted request, in the
//   accept cycle for a look-ahead hit (below), else at the
//   earliest the cycle after. LOAD returns the
//   aligned 64-bit word containing addr; STORE writes the lanes
//   in be; CLEAN writes back every dirty line (FENCE.I) and
//   responds when memory is up to date. The page-table walker
//   and the core's AMO/LR/SC read and write phases are plain
//   LOAD/STORE requests, so they are coherent by construction.
//
// Look-ahead (#110): pre_valid_i/pre_load_i/pre_addr_i name the
// access expected in the NEXT cycle (the core: EX's address). When
// the arrays are free they are read for it, and if the next cycle's
// request is that access (same set and beat, req_fast_i high) its
// tags are compared at once: a hit responds in the accept cycle.
// The look-ahead is only a hint, with no obligation on either side:
// a wrong, dropped or repeated one costs a cycle, never a wrong
// answer. It needs the set index inside the 4 KiB page offset (the
// hint is a virtual address) and a one-cycle array read; otherwise
// (PRE = 0) every access takes the two-cycle path.
//
// Store buffer (PRE only): a store hit marks its line dirty and
// parks its lanes in one entry, which is written into the data array
// in the first cycle that port is free. Lookups merge the entry into
// the way it belongs to, so it is never visible from outside; it is
// empty before a victim is read or a line filled.
//
// Bus side (master): see slop_cpu.sv for the protocol. A
// line refill is one read burst of LINE_BYTES/8 beats; a dirty
// victim is a write burst of LINE_BYTES/8 beats; uncacheable
// (I/O) accesses are single beats carrying the exact byte
// address and byte enables, issued in program order.
//
// Arrays (tags, data) are single-port synchronous SRAMs
// (slop_sram_sp) with a read latency of LAT = 1 + SRAM_OREG
// cycles: with SRAM_OREG the lookup and the clean tag read wait
// one cycle (S_RD, S_CLEAN_RD) and the write-back read stream is
// two beats deep; valid/dirty bits and the replacement
// pointer are flops. Victim: first invalid way, else a
// round-robin pointer advanced on every miss.
`default_nettype none
module slop_dcache import slop_cache_pkg::*; #(
    parameter int unsigned SETS = 64,
    parameter int unsigned WAYS = 4,
    parameter int unsigned LINE_BYTES = 64,
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0
) (
    input  wire        clk_i,
    input  wire        rst_ni,
    input  wire        cache_en_i,     // strap: 0 = every access uncached
    // Core side
    input  wire        req_valid_i,
    output logic       req_ready_o,
    input  wire [63:0] req_addr_i,
    input  wire [1:0]  req_op_i,
    input  wire [63:0] req_wdata_i,
    input  wire [7:0]  req_be_i,
    // The requester may present a request this cycle (a superset of
    // req_valid_i that does not wait for its permission checks).
    input  wire        req_may_i,
    // The request may be answered in its accept cycle.
    input  wire        req_fast_i,
    // Look-ahead: the access expected next cycle (page offset).
    input  wire        pre_valid_i,
    input  wire        pre_load_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [11:0] pre_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic       rsp_valid_o,
    output logic       miss_o,      // event: a lookup missed in the last cycle
    output logic [63:0] rsp_rdata_o,
    // Bus master
    output logic       bus_req_valid_o,
    input  wire        bus_req_ready_i,
    output logic [63:0] bus_req_addr_o,
    output logic       bus_req_write_o,
    output logic [7:0] bus_req_len_o,
    output logic [63:0] bus_req_wdata_o,
    output logic [7:0] bus_req_be_o,
    output logic       bus_req_last_o,
    input  wire        bus_rsp_valid_i,
    input  wire [63:0] bus_rsp_rdata_i,
    input  wire        bus_rsp_last_i
);
  localparam int unsigned BEATS = LINE_BYTES / 8;
  localparam int unsigned OFF_W = $clog2(LINE_BYTES);
  localparam int unsigned IDX_W = $clog2(SETS);
  localparam int unsigned BW = $clog2(BEATS);
  localparam int unsigned TAG_W = 56 - OFF_W - IDX_W;
  localparam int unsigned WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
  localparam int unsigned DA_W = IDX_W + BW;
  localparam logic [7:0] LEN = 8'(BEATS - 1);

  // Look-ahead reads and the store buffer (see the header).
  localparam bit PRE = !SRAM_OREG && (OFF_W + IDX_W <= 12);

  // Geometry limits (elaboration-time).
  if (SETS < 2 || (1 << IDX_W) != SETS) begin : g_bad_sets
    $error("dcache: SETS must be a power of two >= 2");
  end
  if (BEATS < 2 || BEATS > 256 || (1 << BW) != BEATS) begin : g_bad_line
    $error("dcache: LINE_BYTES must be a power of two in [16, 2048]");
  end
  if (WAYS < 1 || WAYS > 16) begin : g_bad_ways
    $error("dcache: WAYS must be in [1, 16]");
  end

  typedef enum logic [3:0] {
    S_IDLE, S_LOOKUP, S_WB_RD, S_WB_BUS, S_WB_ACK, S_FILL_REQ, S_FILL,
    S_REPLAY, S_UNC_REQ, S_UNC_RSP, S_UNC_DONE, S_CLEAN, S_CLEAN_TAG,
    S_RD, S_CLEAN_RD
  } state_e;
  // States after issuing the lookup / clean tag reads (S_RD and
  // S_CLEAN_RD are the SRAM_OREG read-latency wait).
  localparam state_e S_RD_NEXT = SRAM_OREG ? S_RD : S_LOOKUP;
  localparam state_e S_CLEAN_NEXT = SRAM_OREG ? S_CLEAN_RD : S_CLEAN_TAG;
  // Write-back read stream: beat k is read with cnt = k and lands in
  // linebuf with cnt = k + LAT.
  localparam int unsigned LAT = SRAM_OREG ? 2 : 1;
  state_e state_q;

  logic [63:0] r_addr_q, r_wdata_q;
  logic [1:0]  r_op_q;
  logic [7:0]  r_be_q;
  logic [SETS-1:0] valid_q [WAYS];
  logic [SETS-1:0] dirty_q [WAYS];
  logic [WAY_W-1:0] victim_q, rr_q;
  logic [TAG_W-1:0] vtag_q;
  logic [BW:0]      cnt_q;
  logic [IDX_W-1:0] sc_set_q;
  logic [WAY_W-1:0] sc_way_q;
  logic [63:0]      linebuf_q [BEATS];
  logic [63:0]      unc_rdata_q;   // registered uncached read data

  // Address fields (PA bits above 55 never reach a cacheable
  // window: the core faults PAs >= 2^56 before the port).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [IDX_W-1:0] f_idx(input logic [63:0] a);
    return a[OFF_W +: IDX_W];
  endfunction
  function automatic logic [TAG_W-1:0] f_tag(input logic [63:0] a);
    return a[OFF_W + IDX_W +: TAG_W];
  endfunction
  function automatic logic [BW-1:0] f_beat(input logic [63:0] a);
    return a[3 +: BW];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  logic [IDX_W-1:0] r_idx, line_idx;
  assign r_idx = f_idx(r_addr_q);

  logic req_cacheable;
  assign req_cacheable = pma_cacheable(req_addr_i, cache_en_i,
                                       C0_BASE, C0_SIZE, C1_BASE, C1_SIZE);

  // ---- Look-ahead and lookup selection ----
  // e_*_q: the arrays were read last cycle for this set and beat (a
  // store's look-ahead reads the tags only).
  logic            e_tag_q, e_data_q;
  logic [DA_W-1:0] e_da_q, pre_da;
  logic            e_match, slow_req, pre_take, st_now;
  assign pre_da = DA_W'(pre_addr_i[11:3]);
  assign e_match = PRE && e_tag_q && req_fast_i && (req_op_i != DOP_CLEAN) &&
                   (e_data_q || (req_op_i == DOP_STORE)) &&
                   (e_da_q == {f_idx(req_addr_i), f_beat(req_addr_i)});
  // Idle with a request that has to read the arrays first.
  assign slow_req = (state_q == S_IDLE) && req_may_i && !e_match;
  // Cycles whose array ports are free for a look-ahead: the ones the
  // core may move on in.
  assign pre_take = PRE && pre_valid_i && !slow_req &&
                    ((state_q == S_IDLE) || (state_q == S_LOOKUP) ||
                     (state_q == S_UNC_DONE));

  // The access whose tags are compared this cycle: the registered one
  // in S_LOOKUP, the incoming one on a look-ahead match.
  logic            lk_fast, lk_act;
  logic [63:0]     lk_addr, lk_wdata;
  logic [1:0]      lk_op;
  logic [7:0]      lk_be;
  logic [IDX_W-1:0] lk_idx;
  assign lk_fast = (state_q == S_IDLE) && req_valid_i && e_match && req_cacheable;
  assign lk_act = (state_q == S_LOOKUP) || lk_fast;
  assign lk_addr = (PRE && (state_q != S_LOOKUP)) ? req_addr_i : r_addr_q;
  assign lk_op = (PRE && (state_q != S_LOOKUP)) ? req_op_i : r_op_q;
  assign lk_wdata = (PRE && (state_q != S_LOOKUP)) ? req_wdata_i : r_wdata_q;
  assign lk_be = (PRE && (state_q != S_LOOKUP)) ? req_be_i : r_be_q;
  assign lk_idx = f_idx(lk_addr);

  // ---- Store buffer ----
  logic             sb_valid_q, sb_drain, sb_push;
  logic [WAY_W-1:0] sb_way_q;
  logic [DA_W-1:0]  sb_da_q;
  logic [63:0]      sb_data_q;
  logic [7:0]       sb_be_q;
  // A store is being presented and may enter the buffer at the end of
  // this cycle, so an older entry has to leave now (decided before the
  // hit is known). A store that takes the two-cycle path empties the
  // buffer here too, so S_LOOKUP never finds it full (a_sb_over).
  assign st_now = (state_q == S_IDLE) && req_may_i && (req_op_i == DOP_STORE);
  assign line_idx = (r_op_q == DOP_CLEAN) ? sc_set_q : r_idx;

  // ---- Arrays ----
  logic [WAYS-1:0]      tag_en, tag_we, data_en;
  logic [7:0]           data_we [WAYS];
  logic [IDX_W-1:0]     tag_addr;
  logic [TAG_W-1:0]     tag_wdata;
  logic [DA_W-1:0]      data_addr;
  logic [63:0]          data_wdata;
  logic [TAG_W-1:0]     tag_rdata [WAYS];
  logic [63:0]          data_rdata [WAYS];
  for (genvar w = 0; w < int'(WAYS); w++) begin : g_way
    slop_sram_sp #(.WIDTH(TAG_W), .DEPTH(SETS), .LANES(1)) u_tag (
        .clk_i   (clk_i),
        .en_i    (tag_en[w]),
        .we_i    (tag_we[w]),
        .addr_i  (tag_addr),
        .wdata_i (tag_wdata),
        .rdata_o (tag_rdata[w])
    );
    slop_sram_sp #(.WIDTH(64), .DEPTH(SETS * BEATS), .LANES(8)) u_data (
        .clk_i   (clk_i),
        .en_i    (data_en[w]),
        .we_i    (data_we[w]),
        .addr_i  (data_addr),
        .wdata_i (data_wdata),
        .rdata_o (data_rdata[w])
    );
  end

  // ---- Lookup ----
  logic [WAYS-1:0]  hit_vec;
  logic             hit;
  logic [WAY_W-1:0] hit_way, victim;
  logic             any_invalid;
  always_comb begin
    hit_way = '0;
    victim = rr_q;
    any_invalid = 1'b0;
    for (int w = 0; w < int'(WAYS); w++) begin
      hit_vec[w] = valid_q[w][lk_idx] && (tag_rdata[w] == f_tag(lk_addr));
    end
    for (int w = int'(WAYS) - 1; w >= 0; w--) begin
      if (hit_vec[w]) hit_way = WAY_W'(w);
      if (!valid_q[w][lk_idx]) begin
        victim = WAY_W'(w);
        any_invalid = 1'b1;
      end
    end
  end
  assign hit = |hit_vec;
  assign sb_push = PRE && lk_act && hit && (lk_op == DOP_STORE);

  // Read data with the store buffer's lanes merged into its way.
  logic [63:0] way_rdata [WAYS];
  logic        sb_here;
  assign sb_here = sb_valid_q && (sb_da_q == {lk_idx, f_beat(lk_addr)});
  always_comb begin
    for (int w = 0; w < int'(WAYS); w++) begin
      way_rdata[w] = data_rdata[w];
      for (int b = 0; b < 8; b++) begin
        if (sb_here && (sb_way_q == WAY_W'(w)) && sb_be_q[b])
          way_rdata[w][b*8 +: 8] = sb_data_q[b*8 +: 8];
      end
    end
  end

  // After a miss: write the victim back first if it is dirty.
  state_e miss_next;
  assign miss_next = (valid_q[victim][lk_idx] && dirty_q[victim][lk_idx])
                     ? S_WB_RD : S_FILL_REQ;

  logic sc_last, sc_dirty;
  assign sc_last = (sc_set_q == IDX_W'(SETS - 1)) &&
                   (sc_way_q == WAY_W'(WAYS - 1));
  assign sc_dirty = valid_q[sc_way_q][sc_set_q] && dirty_q[sc_way_q][sc_set_q];

  // ---- Datapath / outputs ----
  // Response (kept out of the request-side block below). It depends
  // on the incoming request only through a look-ahead match.
  // The uncached response is registered (S_UNC_DONE): no bus
  // input reaches the core combinationally.
  assign rsp_valid_o = (lk_act && hit) ||
                       (state_q == S_UNC_DONE) ||
                       ((state_q == S_CLEAN) && !sc_dirty && sc_last);
  assign rsp_rdata_o = (state_q == S_UNC_DONE) ? unc_rdata_q
                                              : way_rdata[hit_way];
  always_comb begin
    req_ready_o = 1'b0;
    tag_en = '0;
    tag_we = '0;
    data_en = '0;
    for (int w = 0; w < int'(WAYS); w++) data_we[w] = 8'h00;
    tag_addr = r_idx;
    tag_wdata = f_tag(r_addr_q);
    data_addr = {r_idx, f_beat(r_addr_q)};
    data_wdata = r_wdata_q;
    sb_drain = 1'b0;
    bus_req_valid_o = 1'b0;
    bus_req_addr_o = r_addr_q;
    bus_req_write_o = 1'b0;
    bus_req_len_o = 8'd0;
    bus_req_wdata_o = r_wdata_q;
    bus_req_be_o = r_be_q;
    bus_req_last_o = 1'b1;
    unique case (state_q)
      S_IDLE: begin
        req_ready_o = 1'b1;
        if (!PRE || slow_req) begin
          tag_addr = f_idx(req_addr_i);
          data_addr = {f_idx(req_addr_i), f_beat(req_addr_i)};
          // FPGA_TIMING (#53): read the arrays without waiting for the
          // request and its PMA check (a read has no side effect;
          // S_LOOKUP uses the read taken on the accept edge). Not for
          // ASIC SRAM macros (read power).
          if (FPGA_TIMING ||
              (req_valid_i && req_cacheable && (req_op_i != DOP_CLEAN))) begin
            tag_en = '1;
            data_en = '1;
          end
          if (st_now) sb_drain = sb_valid_q;  // a store needs only the tags
        end else begin
          sb_drain = sb_valid_q && (st_now || !(pre_valid_i && pre_load_i));
        end
      end
      S_LOOKUP: begin
        if (!PRE && hit && (r_op_q == DOP_STORE)) begin
          data_en[hit_way] = 1'b1;
          data_we[hit_way] = r_be_q;
        end
        sb_drain = sb_valid_q && !(pre_valid_i && pre_load_i);
      end
      S_WB_RD: begin
        data_addr = {line_idx, cnt_q[BW-1:0]};
        if (sb_valid_q) sb_drain = 1'b1;  // the victim may hold the store
        else if (cnt_q < (BW + 1)'(BEATS)) data_en[victim_q] = 1'b1;
      end
      S_WB_BUS: begin
        bus_req_valid_o = 1'b1;
        bus_req_addr_o = {8'd0, vtag_q, line_idx, cnt_q[BW-1:0], 3'b000};
        bus_req_write_o = 1'b1;
        bus_req_len_o = LEN;
        bus_req_wdata_o = linebuf_q[cnt_q[BW-1:0]];
        bus_req_be_o = 8'hFF;
        bus_req_last_o = (cnt_q == (BW + 1)'(BEATS - 1));
      end
      S_FILL_REQ: begin
        bus_req_valid_o = 1'b1;
        bus_req_addr_o = {r_addr_q[63:OFF_W], OFF_W'(0)};
        bus_req_len_o = LEN;
        bus_req_be_o = 8'hFF;
        sb_drain = sb_valid_q;
      end
      S_FILL: begin
        data_addr = {r_idx, cnt_q[BW-1:0]};
        data_wdata = bus_rsp_rdata_i;
        if (bus_rsp_valid_i) begin
          data_en[victim_q] = 1'b1;
          data_we[victim_q] = 8'hFF;
          if (cnt_q == (BW + 1)'(BEATS - 1)) begin
            tag_en[victim_q] = 1'b1;
            tag_we[victim_q] = 1'b1;
          end
        end
      end
      S_REPLAY: begin
        tag_en = '1;
        data_en = '1;
      end
      S_UNC_REQ: begin
        bus_req_valid_o = 1'b1;
        bus_req_write_o = (r_op_q == DOP_STORE);
      end
      S_CLEAN: begin
        tag_addr = sc_set_q;
        if (sc_dirty) tag_en[sc_way_q] = 1'b1;
        sb_drain = sb_valid_q;
      end
      default: ;  // S_WB_ACK, S_UNC_RSP, S_UNC_DONE, S_CLEAN_TAG, S_RD, S_CLEAN_RD
    endcase
    // Look-ahead read, then the buffered store: at most one of them
    // uses the data port (the drain wins; the look-ahead then only
    // has its tags, which is enough for a store).
    if (pre_take) begin
      tag_addr = pre_da[BW +: IDX_W];
      tag_en = '1;
      data_addr = pre_da;
      data_en = pre_load_i ? '1 : '0;
    end
    if (PRE && sb_drain) begin
      data_addr = sb_da_q;
      data_wdata = sb_data_q;
      data_en = '0;
      data_en[sb_way_q] = 1'b1;
      data_we[sb_way_q] = sb_be_q;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
      r_addr_q <= 64'd0;
      r_wdata_q <= 64'd0;
      r_op_q <= DOP_LOAD;
      r_be_q <= 8'd0;
      for (int w = 0; w < int'(WAYS); w++) begin
        valid_q[w] <= '0;
        dirty_q[w] <= '0;
      end
      victim_q <= '0;
      rr_q <= '0;
      vtag_q <= '0;
      cnt_q <= '0;
      sc_set_q <= '0;
      sc_way_q <= '0;
      unc_rdata_q <= 64'd0;
      e_tag_q <= 1'b0;
      e_data_q <= 1'b0;
      e_da_q <= '0;
      sb_valid_q <= 1'b0;
      sb_way_q <= '0;
      sb_da_q <= '0;
      sb_data_q <= 64'd0;
      sb_be_q <= 8'd0;
    end else begin
      e_tag_q <= pre_take;
      e_data_q <= pre_take && pre_load_i && !sb_drain;
      e_da_q <= pre_da;
      if (sb_push) begin
        sb_valid_q <= 1'b1;
        sb_way_q <= hit_way;
        sb_da_q <= {lk_idx, f_beat(lk_addr)};
        sb_data_q <= lk_wdata;
        sb_be_q <= lk_be;
      end else if (sb_drain) begin
        sb_valid_q <= 1'b0;
      end
      // Lookup outcome (S_LOOKUP, or the accept cycle on a look-ahead
      // match): a store hit dirties its line, a miss picks its victim.
      if (lk_act) begin
        if (hit) begin
          if (lk_op == DOP_STORE) dirty_q[hit_way][lk_idx] <= 1'b1;
        end else begin
          victim_q <= victim;
          vtag_q <= tag_rdata[victim];
          if (!any_invalid) rr_q <= (rr_q == WAY_W'(WAYS - 1)) ? '0 : rr_q + 1'b1;
          cnt_q <= '0;
        end
      end
      unique case (state_q)
        S_IDLE: begin
          // FPGA_TIMING (#53): the request registers load in every
          // idle cycle (nothing reads them before an accept), so only
          // state_q waits for req_valid_i.
          if (FPGA_TIMING || req_valid_i) begin
            r_addr_q <= req_addr_i;
            r_op_q <= req_op_i;
            r_wdata_q <= req_wdata_i;
            r_be_q <= req_be_i;
            sc_set_q <= '0;
            sc_way_q <= '0;
          end
          if (req_valid_i) begin
            if (req_op_i == DOP_CLEAN) state_q <= S_CLEAN;
            else if (lk_fast) state_q <= hit ? S_IDLE : miss_next;
            else if (req_cacheable) state_q <= S_RD_NEXT;
            else state_q <= S_UNC_REQ;
          end
        end
        S_LOOKUP: state_q <= hit ? S_IDLE : miss_next;
        S_WB_RD: if (!sb_valid_q) begin
          if (cnt_q >= (BW + 1)'(LAT))
            linebuf_q[BW'(cnt_q - (BW + 1)'(LAT))] <= data_rdata[victim_q];
          if (cnt_q == (BW + 1)'(BEATS + LAT - 1)) begin
            cnt_q <= '0;
            state_q <= S_WB_BUS;
          end else begin
            cnt_q <= cnt_q + 1'b1;
          end
        end
        S_WB_BUS: begin
          if (bus_req_ready_i) begin
            if (cnt_q == (BW + 1)'(BEATS - 1)) begin
              cnt_q <= '0;
              state_q <= S_WB_ACK;
            end else begin
              cnt_q <= cnt_q + 1'b1;
            end
          end
        end
        S_WB_ACK: begin
          if (bus_rsp_valid_i) begin
            dirty_q[victim_q][line_idx] <= 1'b0;
            state_q <= (r_op_q == DOP_CLEAN) ? S_CLEAN : S_FILL_REQ;
          end
        end
        S_FILL_REQ: begin
          // The victim line is being replaced: invalid until the
          // last beat lands (its data no longer matches its tag).
          valid_q[victim_q][r_idx] <= 1'b0;
          if (bus_req_ready_i) state_q <= S_FILL;
        end
        S_FILL: begin
          if (bus_rsp_valid_i) begin
            if (cnt_q == (BW + 1)'(BEATS - 1)) begin
              valid_q[victim_q][r_idx] <= 1'b1;
              dirty_q[victim_q][r_idx] <= 1'b0;
              cnt_q <= '0;
              state_q <= S_REPLAY;
            end else begin
              cnt_q <= cnt_q + 1'b1;
            end
          end
        end
        S_REPLAY: state_q <= S_RD_NEXT;
        S_RD: state_q <= S_LOOKUP;
        S_UNC_REQ: if (bus_req_ready_i) state_q <= S_UNC_RSP;
        S_UNC_RSP: begin
          if (bus_rsp_valid_i) begin
            unc_rdata_q <= bus_rsp_rdata_i;
            state_q <= S_UNC_DONE;
          end
        end
        S_UNC_DONE: state_q <= S_IDLE;
        S_CLEAN: begin
          if (sc_dirty) begin
            victim_q <= sc_way_q;
            state_q <= S_CLEAN_NEXT;
          end else if (sc_last) begin
            state_q <= S_IDLE;
          end else if (sc_way_q == WAY_W'(WAYS - 1)) begin
            sc_way_q <= '0;
            sc_set_q <= sc_set_q + 1'b1;
          end else begin
            sc_way_q <= sc_way_q + 1'b1;
          end
        end
        S_CLEAN_RD: state_q <= S_CLEAN_TAG;
        S_CLEAN_TAG: begin
          vtag_q <= tag_rdata[victim_q];
          cnt_q <= '0;
          state_q <= S_WB_RD;
        end
        // Unreachable encodings recover to idle (excluded from
        // line coverage: no legal state reaches it).
        /* verilator coverage_off */
        default: state_q <= S_IDLE;
        /* verilator coverage_on */
      endcase
    end
  end

  // Protocol checks (simulation): a fill/ack beat's last flag
  // must match the burst length this cache asked for.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) miss_o <= 1'b0;
    else miss_o <= lk_act && !hit;
  end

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
  a_fill_last: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (bus_rsp_valid_i && (state_q == S_FILL)) |->
      (bus_rsp_last_i == (cnt_q == (BW + 1)'(BEATS - 1))))
    else $error("dcache: fill burst last-beat mismatch");
  a_single_rsp: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      (bus_rsp_valid_i && (state_q != S_FILL)) |->
      (bus_rsp_last_i && ((state_q == S_WB_ACK) || (state_q == S_UNC_RSP))))
    else $error("dcache: unexpected bus response");
  a_req_may: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      req_valid_i |-> req_may_i)
    else $error("dcache: request without req_may_i");
  a_sb_over: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      sb_push |-> (!sb_valid_q || sb_drain))
    else $error("dcache: store buffer overwritten");
  a_sb_fill: assert property (@(posedge clk_i) disable iff (!chk_live_q)
      sb_valid_q |-> !((state_q == S_FILL) || (state_q == S_REPLAY) ||
                       (state_q == S_WB_BUS) || (state_q == S_WB_ACK)))
    else $error("dcache: buffered store outlived the start of a miss");
  // The same event a cycle early, read hierarchically by the
  // simulation-only counters in slop_cpu (slop_perf.svh).
  /* verilator coverage_off */
  /* verilator lint_off UNUSEDSIGNAL */
  logic perf_miss;
  assign perf_miss = lk_act && !hit;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator coverage_on */
`endif
endmodule
`default_nettype wire
