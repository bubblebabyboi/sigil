// The carry-less multiplies (Zbc: CLMUL, CLMULH, CLMULR) of
// slop_crypto_pipe, one per cycle:
//
//   EX   operands sampled at the end                               (en_i)
//   MEM  result_o: the product, and the half that is asked for
//
// req_i: such an instruction is in EX. Without one the registers keep
// still. en_i is the pipeline-register enable (see slop_mul_pipe).
`default_nettype none
module slop_clmul import slop_bext_pkg::*; (
    input  wire         clk_i,
    input  wire         en_i,
    input  wire         req_i,
    input  wire  [5:0]  op_i,         // BOP_CLMUL*
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic [63:0] result_o
);

  logic         m_h_q, m_r_q;
  logic [63:0]  m_a_q, m_b_q;
  logic [127:0] prod;
  assign prod = clmul128(m_a_q, m_b_q);
  assign result_o = m_h_q ? prod[127:64] : m_r_q ? prod[126:63] : prod[63:0];

  // No reset: a result is only used after its instruction went through.
  always_ff @(posedge clk_i) begin
    if (en_i && req_i) begin
      m_a_q <= a_i;
      m_b_q <= b_i;
      m_h_q <= (op_i == BOP_CLMULH);
      m_r_q <= (op_i == BOP_CLMULR);
    end
  end

endmodule
`default_nettype wire
