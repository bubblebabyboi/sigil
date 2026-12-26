// RV64M multiplier that moves with the pipeline (#135).
//
// A multiply does not hold EX. It is sampled as it leaves EX. The low
// half (MUL, MULW) is complete in MEM, like a load's data. For the high
// half the four 33x33 partial products are registered as it leaves MEM
// and summed in WB:
//
//   EX   operands sampled at the end                       (en_i)
//   MEM  partial products; lo_o = result of MUL, MULW      (en_i)
//   WB   hi_o = result of MULH, MULHSU, MULHU
//
// en_i is the pipeline-register enable, so the stages here always hold
// the operands and products of the instructions in MEM and WB. Validity,
// squashes and the destination are the pipeline's business: this unit
// has no state of its own and computes on whatever passes by, except
// that mul_i keeps the registers still when no multiply does.
//
// funct3_i[1:0]: 00 MUL, 01 MULH, 10 MULHSU, 11 MULHU. word_op_i: MULW.
// The vector unit's integer multiplies (#112) use the same stages
// while it holds EX: the core feeds its operands, enables the registers
// and hands it prod_o.
//
// The arithmetic is that of slop_muldiv_mc, which keeps the divider.
`default_nettype none
module slop_mul_pipe (
    input  wire         clk_i,
    input  wire         en_i,
    input  wire         mul_i,        // a multiply is in EX
    input  wire  [1:0]  funct3_i,
    input  wire         word_op_i,
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic [63:0] lo_o,         // MUL, MULW in MEM
    output wire  [63:0] hi_o,         // MULH, MULHSU, MULHU in WB
    output wire  [127:0] prod_o       // the same, whole product
);

  // MEM: operands, extended to 65 bits (MULH both signed, MULHSU a
  // signed, others unsigned: the low half does not depend on it).
  logic        m_mul_q, m_word_q;
  logic [64:0] m_a_q, m_b_q;
  // WB: partial products.
  logic [63:0] w_ll_q, w_hh_q;
  logic [65:0] w_lh_q, w_hl_q;

  logic signed [32:0] a_hi, b_hi;
  logic        [31:0] a_lo, b_lo;
  logic [65:0]        p_ll, p_lh, p_hl, p_hh;
  assign a_lo = m_a_q[31:0];
  assign b_lo = m_b_q[31:0];
  assign a_hi = m_a_q[64:32];
  assign b_hi = m_b_q[64:32];
  /* verilator lint_off WIDTHEXPAND */
  assign p_ll = a_lo * b_lo;
  assign p_lh = $signed({1'b0, a_lo}) * b_hi;
  assign p_hl = a_hi * $signed({1'b0, b_lo});
  assign p_hh = a_hi * b_hi;
  /* verilator lint_on WIDTHEXPAND */

  // Low half: only the low 32 bits of the middle products reach it.
  logic [63:0] lo;
  assign lo = {p_ll[63:32] + p_lh[31:0] + p_hl[31:0], p_ll[31:0]};
  assign lo_o = m_word_q ? {{32{lo[31]}}, lo[31:0]} : lo;

  // No reset: a result is only used after its multiply went through.
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      m_mul_q <= mul_i;
      if (mul_i) begin
        m_word_q <= word_op_i;
        m_a_q    <= {(funct3_i[0] ^ funct3_i[1]) && a_i[63], a_i};
        m_b_q    <= {(funct3_i == 2'b01) && b_i[63], b_i};
      end
      if (m_mul_q) begin
        w_ll_q   <= p_ll[63:0];
        w_lh_q   <= p_lh;
        w_hl_q   <= p_hl;
        w_hh_q   <= p_hh[63:0];
      end
    end
  end

  logic [127:0] prod;
  assign prod = {w_hh_q, w_ll_q} +
                {{30{w_lh_q[65]}}, w_lh_q, 32'd0} +
                {{30{w_hl_q[65]}}, w_hl_q, 32'd0};
  assign hi_o = prod[127:64];
  assign prod_o = prod;

  // The 32x32 product has 64 bits; bits of p_hh above 63 are beyond 128.
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_mp;
  assign unused_mp = ^{p_ll[65:64], p_hh[65:64]};
  /* verilator lint_on UNUSEDSIGNAL */

`ifndef SYNTHESIS
  // Every result must equal the combinational reference on the
  // operands sampled in EX.
  logic        chk_mv, chk_wv, chk_mw, chk_ww;
  logic [1:0]  chk_mf, chk_wf;
  logic [63:0] chk_lo, chk_ma, chk_mb, chk_wa, chk_wb, chk_ref, chk_got;
  assign chk_got = (chk_wf == 2'b00) ? chk_lo : hi_o;
  initial begin
    chk_mv = 1'b0;
    chk_wv = 1'b0;
  end
  always @(posedge clk_i) begin
    if (en_i) begin
      chk_mv <= mul_i;
      chk_wv <= chk_mv;
      chk_lo <= lo_o;
      chk_mf <= funct3_i;  chk_mw <= word_op_i;  chk_ma <= a_i;     chk_mb <= b_i;
      chk_wf <= chk_mf;    chk_ww <= chk_mw;     chk_wa <= chk_ma;  chk_wb <= chk_mb;
    end
    if (chk_wv && (chk_got != chk_ref))
      $error("slop_mul_pipe: f3=%0d w=%0d a=%h b=%h: got %h, ref %h",
             chk_wf, chk_ww, chk_wa, chk_wb, chk_got, chk_ref);
  end
  slop_muldiv u_ref (
      .funct3_i  ({1'b0, chk_wf}),
      .word_op_i (chk_ww),
      .a_i       (chk_wa),
      .b_i       (chk_wb),
      .result_o  (chk_ref)
  );
`endif
endmodule
`default_nettype wire
