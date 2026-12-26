// PMP verdicts from a table (#151). Every fetch, data access and
// page-table access needs the verdict of 16 PMP entries. Working it out
// takes far longer than a short clock cycle, so it is worked out once per
// page, from registers, and remembered.
//
// Each port has its own small table, looked up with the physical address:
//   - blocks (4 KiB, or 2 MiB) that one PMP entry covers as a whole, or
//     no entry touches, with the permissions of M mode and of S/U mode;
//   - one exact verdict, for an access inside a block that the PMP
//     splits, usable for that word, size, kind and mode only.
// rdy_o says that the table knows the answer; the core waits otherwise,
// as it does for a translation. A miss is answered by the checker that
// the ports share: capture, compare with every entry, pick and store.
// Any write to a PMP register (kill_i) empties everything.
`default_nettype none
module slop_pmp #(
    parameter int unsigned PORTS = 3,   // the lowest-numbered port goes first
    parameter int unsigned BLOCKS = 4   // per port
) (
    input  wire               clk_i,
    input  wire               rst_ni,
    input  wire [15:0][7:0]   cfg_i,
    input  wire [15:0][53:0]  addr_i,
    input  wire               kill_i,
    input  wire [PORTS-1:0]        vld_i,    // an access is there: start on a miss
    input  wire [PORTS-1:0][55:2]  pa_i,
    input  wire [PORTS-1:0][1:0]   acc_i,    // 0 read 1 write 2 exec 3 read+exec
    input  wire [PORTS-1:0]        m_i,      // M mode
    input  wire [PORTS-1:0]        wide_i,   // 8-byte access
    output logic [PORTS-1:0]       rdy_o,
    output logic [PORTS-1:0]       allow_o,  // with rdy_o
    output logic [PORTS-1:0]       block_o   // allowed, and so is the whole page
);
  localparam int unsigned PW = (PORTS > 1) ? $clog2(PORTS) : 1;
  localparam int unsigned BW = $clog2(BLOCKS);

  function automatic logic permits(input logic [2:0] xwr, input logic [1:0] acc);
    unique case (acc)
      2'd0:    return xwr[0];
      2'd1:    return xwr[1];
      2'd2:    return xwr[2];
      default: return xwr[0] && xwr[2];
    endcase
  endfunction

  // ---- shared checker ----
  // c1: the captured access. c2: what each PMP entry does to its word,
  // its 4 KiB page and its 2 MiB block.
  logic              c1_v_q, c2_v_q;
  logic [PW-1:0]     c1_p_q, c2_p_q;
  logic [55:2]       c1_pa_q, c2_pa_q;
  logic [1:0]        c1_acc_q, c2_acc_q;
  logic              c1_m_q, c2_m_q, c1_wide_q, c2_wide_q;
  logic [15:0]       hit, hit_o, any4k, full4k, any2m, full2m;
  logic [15:0]       hit_q, hit_o_q, any4k_q, full4k_q, any2m_q, full2m_q;

  always_comb begin
    logic [53:0] a, ao, enc, nmask, diff;
    logic [15:0] lt, eqo, gtp, eqp, lop, gtb, eqb, lob;
    a = c1_pa_q;
    ao = {c1_pa_q[55:3], 1'b1};
    for (int i = 0; i < 16; i++) begin
      lt[i] = a < addr_i[i];
      eqo[i] = addr_i[i] == ao;
      gtp[i] = addr_i[i][53:10] > a[53:10];
      eqp[i] = addr_i[i][53:10] == a[53:10];
      lop[i] = addr_i[i][9:0] == 10'd0;
      gtb[i] = addr_i[i][53:19] > a[53:19];
      eqb[i] = addr_i[i][53:19] == a[53:19];
      lob[i] = addr_i[i][18:0] == 19'd0;
    end
    hit = '0;
    hit_o = '0;
    any4k = '0;
    full4k = '0;
    any2m = '0;
    full2m = '0;
    for (int i = 0; i < 16; i++) begin
      logic f, lt_p, eqo_p, gtp_p, eqp_p, lop_p, gtb_p, eqb_p, lob_p;
      f = (i == 0);                       // entry 0's TOR starts at 0
      lt_p = !f && lt[(i + 15) % 16];
      eqo_p = !f && eqo[(i + 15) % 16];
      gtp_p = !f && gtp[(i + 15) % 16];
      eqp_p = !f && eqp[(i + 15) % 16];
      lop_p = lop[(i + 15) % 16];
      gtb_p = !f && gtb[(i + 15) % 16];
      eqb_p = !f && eqb[(i + 15) % 16];
      lob_p = lob[(i + 15) % 16];
      enc = addr_i[i];
      nmask = enc ^ (enc + 54'd1);
      diff = (a ^ enc) & ~nmask;
      unique case (cfg_i[i][4:3])
        2'b00: ;                                                    // OFF
        2'b01: begin                                                // TOR
          hit[i] = !lt_p && lt[i];
          hit_o[i] = (!lt_p || eqo_p) && lt[i] && !eqo[i];
          any4k[i] = !gtp_p && (gtp[i] || (eqp[i] && !lop[i]));
          full4k[i] = !gtp_p && (!eqp_p || lop_p) && gtp[i];
          any2m[i] = !gtb_p && (gtb[i] || (eqb[i] && !lob[i]));
          full2m[i] = !gtb_p && (!eqb_p || lob_p) && gtb[i];
        end
        2'b10: begin                                                // NA4
          hit[i] = a == enc;
          hit_o[i] = eqo[i];
          any4k[i] = eqp[i];
          any2m[i] = eqb[i];
        end
        default: begin                                              // NAPOT
          hit[i] = diff == 54'd0;
          hit_o[i] = diff == 54'd0;
          any4k[i] = diff[53:10] == 44'd0;
          full4k[i] = (diff[53:10] == 44'd0) && (&enc[8:0]);
          any2m[i] = diff[53:19] == 35'd0;
          full2m[i] = (diff[53:19] == 35'd0) && (&enc[17:0]);
        end
      endcase
    end
  end

  // The lowest-numbered entry that touches the block decides. An entry
  // can count as touching a block when it does not (TOR bounds that
  // cross): the block then counts as split, and gets exact verdicts.
  typedef struct packed {
    logic       whole;
    logic [2:0] m, su;                    // {x, w, r}
  } verdict_t;
  function automatic verdict_t decide(input logic [15:0] any, input logic [15:0] full,
                                      input logic [15:0][7:0] cfg);
    verdict_t    v;
    logic [15:0] first;
    v = '0;
    for (int i = 0; i < 16; i++) begin
      first[i] = any[i] && ((any & ((16'd1 << i) - 16'd1)) == 16'd0);
      v.su |= {3{first[i]}} & cfg[i][2:0];
      v.m |= {3{first[i]}} & (cfg[i][2:0] | {3{!cfg[i][7]}});
    end
    v.whole = (any == 16'd0) || |(first & full);
    if (any == 16'd0) v.m = 3'b111;
    return v;
  endfunction
  verdict_t v2m, v4k, vx;
  logic     x_allow;
  logic [15:0] x_any;
  assign v2m = decide(any2m_q, full2m_q, cfg_i);
  assign v4k = decide(any4k_q, full4k_q, cfg_i);
  // Exact: a word is covered or not; an 8-byte access whose two words
  // the deciding entry treats differently fails in every mode.
  assign x_any = hit_q | (c2_wide_q ? hit_o_q : 16'd0);
  assign vx = decide(x_any, c2_wide_q ? ~(hit_q ^ hit_o_q) : 16'hFFFF, cfg_i);
  assign x_allow = vx.whole && permits(c2_m_q ? vx.m : vx.su, c2_acc_q);

`ifndef SYNTHESIS
  logic chk_q;
  initial chk_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) chk_q <= 1'b0;
    else chk_q <= 1'b1;
  end
`endif

  // ---- per-port tables ----
  logic [PORTS-1:0] miss;
  for (genvar p = 0; p < PORTS; p++) begin : g_port
    logic [BLOCKS-1:0]        b_v_q, b_big_q, b_hit;
    logic [BLOCKS-1:0][43:0]  b_tag_q;
    logic [BLOCKS-1:0][2:0]   b_m_q, b_su_q;
    logic [BW-1:0]            b_ptr_q;
    logic                     x_v_q, x_m_q, x_wide_q, x_allow_q, x_hit, b_ok;
    logic [53:0]              x_a_q;
    logic [1:0]               x_acc_q;
    always_comb begin
      b_ok = 1'b0;
      for (int b = 0; b < BLOCKS; b++) begin
        b_hit[b] = b_v_q[b] && (b_tag_q[b][43:9] == pa_i[p][55:21]) &&
                   (b_big_q[b] || (b_tag_q[b][8:0] == pa_i[p][20:12]));
        b_ok |= b_hit[b] && permits(m_i[p] ? b_m_q[b] : b_su_q[b], acc_i[p]);
      end
    end
    assign x_hit = x_v_q && (x_a_q == pa_i[p]) && (x_acc_q == acc_i[p]) &&
                   (x_m_q == m_i[p]) && (x_wide_q == wide_i[p]);
    assign rdy_o[p] = (|b_hit) || x_hit;
    assign allow_o[p] = b_ok || (x_hit && x_allow_q);
    assign block_o[p] = b_ok;
    assign miss[p] = vld_i[p] && !rdy_o[p];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        b_v_q <= '0;
        b_big_q <= '0;
        b_tag_q <= '0;
        b_m_q <= '0;
        b_su_q <= '0;
        b_ptr_q <= '0;
        x_v_q <= 1'b0;
        x_a_q <= '0;
        x_acc_q <= '0;
        x_m_q <= 1'b0;
        x_wide_q <= 1'b0;
        x_allow_q <= 1'b0;
      end else if (kill_i) begin
        b_v_q <= '0;
        x_v_q <= 1'b0;
      end else if (c2_v_q && (c2_p_q == PW'(p)) && miss[p]) begin
        // Only while the port waits: the access that asked may be gone
        // (a cancelled walk, a trap), and the one there now may be using
        // the entry that this would replace.
        if (v2m.whole || v4k.whole) begin
          b_v_q[b_ptr_q] <= 1'b1;
          b_big_q[b_ptr_q] <= v2m.whole;
          b_tag_q[b_ptr_q] <= c2_pa_q[55:12];
          b_m_q[b_ptr_q] <= v2m.whole ? v2m.m : v4k.m;
          b_su_q[b_ptr_q] <= v2m.whole ? v2m.su : v4k.su;
          b_ptr_q <= b_ptr_q + 1'b1;
        end else begin
          x_v_q <= 1'b1;
          x_a_q <= c2_pa_q;
          x_acc_q <= c2_acc_q;
          x_m_q <= c2_m_q;
          x_wide_q <= c2_wide_q;
          x_allow_q <= x_allow;
        end
      end
    end
`ifndef SYNTHESIS
    // A known answer stays known while the access is there: its request
    // may be in flight, and it is judged again when the data comes back.
    logic held_q;
    logic [55:2] h_pa_q;
    logic [1:0] h_acc_q;
    logic h_m_q, h_wide_q;
    always_ff @(posedge clk_i) begin
      held_q <= chk_q && vld_i[p] && rdy_o[p] && !kill_i;
      {h_pa_q, h_acc_q, h_m_q, h_wide_q} <= {pa_i[p], acc_i[p], m_i[p], wide_i[p]};
      if (chk_q && held_q && vld_i[p] && !rdy_o[p] &&
          ({h_pa_q, h_acc_q, h_m_q, h_wide_q} == {pa_i[p], acc_i[p], m_i[p], wide_i[p]}))
        $error("slop_pmp: port %0d lost an answer in use, pa %0h", p, {pa_i[p], 2'b00});
      if (chk_q && ((b_hit & (b_hit - 1'b1)) != '0))
        $error("slop_pmp: port %0d hits two blocks", p);
    end
`endif
  end

  // One access at a time, so a port cannot ask twice for one answer.
  logic          c0_go;
  logic [PW-1:0] c0_p;
  always_comb begin
    c0_p = '0;
    for (int p = PORTS - 1; p >= 0; p--) if (miss[p]) c0_p = PW'(p);
  end
  assign c0_go = |miss && !c1_v_q && !c2_v_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      c1_v_q <= 1'b0;
      c2_v_q <= 1'b0;
      {c1_p_q, c1_pa_q, c1_acc_q, c1_m_q, c1_wide_q} <= '0;
      {c2_p_q, c2_pa_q, c2_acc_q, c2_m_q, c2_wide_q} <= '0;
      {hit_q, hit_o_q, any4k_q, full4k_q, any2m_q, full2m_q} <= '0;
    end else begin
      c1_v_q <= c0_go && !kill_i;
      c2_v_q <= c1_v_q && !kill_i;
      if (c0_go) begin
        c1_p_q <= c0_p;
        c1_pa_q <= pa_i[c0_p];
        c1_acc_q <= acc_i[c0_p];
        c1_m_q <= m_i[c0_p];
        c1_wide_q <= wide_i[c0_p];
      end
      if (c1_v_q) begin
        {c2_p_q, c2_pa_q, c2_acc_q, c2_m_q, c2_wide_q} <=
            {c1_p_q, c1_pa_q, c1_acc_q, c1_m_q, c1_wide_q};
        {hit_q, hit_o_q, any4k_q, full4k_q, any2m_q, full2m_q} <=
            {hit, hit_o, any4k, full4k, any2m, full2m};
      end
    end
  end
endmodule
`default_nettype wire
