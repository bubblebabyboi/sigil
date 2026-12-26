// The AES instructions (Zkne, Zknd) of slop_crypto_pipe, one per cycle:
//
//   EX   S-box inputs selected ((Inv)ShiftRows, RotWord), sampled  (en_i)
//   MEM  eight S-boxes, each for both directions                   (en_i)
//   WB   result_o, after (Inv)MixColumns
//
// AES64IM and AES64KS2 have no S-box step and pass MEM unchanged.
// req_i: an AES instruction is in EX. Without one the registers keep
// still. en_i is the pipeline-register enable (see slop_mul_pipe).
`default_nettype none
module slop_aes import slop_bext_pkg::*; (
    input  wire         clk_i,
    input  wire         en_i,
    input  wire         req_i,
    input  wire  [5:0]  op_i,         // BOP_AES_*
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,          // AES64KS1I: the round number
    output logic [63:0] result_o
);

  // EX. AES64KS1I substitutes RotWord(rs1[63:32]), without the rotation
  // for round number 0xA (the AES-256 schedule), in lanes 0-3.
  logic [31:0] ks1, ks2;
  logic [63:0] x_d;
  assign ks1 = (b_i[3:0] != 4'hA) ? {a_i[39:32], a_i[63:40]} : a_i[63:32];
  assign ks2 = a_i[63:32] ^ b_i[31:0];
  always_comb begin
    unique case (op_i)
      BOP_AES_IM:              x_d = a_i;
      BOP_AES_KS1I:            x_d = {ks1, ks1};
      BOP_AES_KS2:             x_d = {ks2 ^ b_i[63:32], ks2};
      BOP_AES_DS, BOP_AES_DSM: x_d = aes_shift_rows(a_i, b_i, 1'b1);
      default:                 x_d = aes_shift_rows(a_i, b_i, 1'b0);
    endcase
  end

  // MEM
  logic        m_req_q, m_inv_q, m_sub_q, m_ks1_q, m_mix_q, m_imix_q;
  logic [7:0]  m_rcon_q;
  logic [63:0] m_x_q, sub, s_d;
  always_comb begin
    for (int i = 0; i < 8; i++) sub[i*8 +: 8] = aes_sbox_fi(m_x_q[i*8 +: 8], m_inv_q);
    s_d = m_x_q;
    if (m_sub_q) s_d = sub;
    if (m_ks1_q) s_d = {sub[31:8], sub[7:0] ^ m_rcon_q, sub[31:8], sub[7:0] ^ m_rcon_q};
  end

  // WB
  logic        w_mix_q, w_imix_q;
  logic [63:0] w_s_q;
  always_comb begin
    result_o = w_s_q;
    if (w_mix_q)  result_o = {mixcol(w_s_q[63:32]), mixcol(w_s_q[31:0])};
    if (w_imix_q) result_o = {imixcol(w_s_q[63:32]), imixcol(w_s_q[31:0])};
  end

  // No reset: a result is only used after its instruction went through.
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      m_req_q <= req_i;
      if (req_i) begin
        m_x_q    <= x_d;
        m_inv_q  <= (op_i == BOP_AES_DS) || (op_i == BOP_AES_DSM);
        m_sub_q  <= (op_i != BOP_AES_IM) && (op_i != BOP_AES_KS2);
        m_ks1_q  <= (op_i == BOP_AES_KS1I);
        m_rcon_q <= aes_rcon(b_i[3:0]);
        m_mix_q  <= (op_i == BOP_AES_ESM);
        m_imix_q <= (op_i == BOP_AES_DSM) || (op_i == BOP_AES_IM);
      end
      if (m_req_q) begin
        w_s_q    <= s_d;
        w_mix_q  <= m_mix_q;
        w_imix_q <= m_imix_q;
      end
    end
  end

endmodule
`default_nettype wire
