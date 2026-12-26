// Crypto, byte lookup and bit counting, moving with the pipeline (#207).
//
// Like a multiply (slop_mul_pipe) these instructions do not hold EX. The
// operands are sampled as the instruction leaves EX, and the result is
// ready at one of two points (bop_wb tells which):
//
//   EX   operands arranged and sampled at the end                  (en_i)
//   MEM  lo_o = SHA, XPERM, CLZ, CTZ, CPOP, and the carry-less
//        multiply (slop_clmul)                                     (en_i)
//   WB   hi_o = AES (slop_aes)
//
// A new instruction can enter every cycle, and none takes longer for
// some operands than for others. en_i is the pipeline-register enable.
// Validity, squashes and the destination are the pipeline's business:
// the unit computes on whatever passes by, except that each part keeps
// its registers still when no instruction of its own does.
`default_nettype none
module slop_crypto_pipe import slop_bext_pkg::*; (
    input  wire         clk_i,
    input  wire         en_i,
    input  wire         req_i,        // one of the unit's instructions is in EX
    input  wire  [5:0]  op_i,         // BOP_*, bop_pipe(op_i) if req_i
    input  wire  [63:0] a_i,
    input  wire  [63:0] b_i,
    output logic [63:0] lo_o,         // in MEM
    output wire  [63:0] hi_o          // in WB
);

  logic req_aes, req_clmul, req_xperm, req_lo;
  assign req_aes = req_i && bop_wb(op_i);
  assign req_clmul = req_i && (op_i >= BOP_CLMUL) && (op_i <= BOP_CLMULR);
  assign req_xperm = req_i && ((op_i == BOP_XPERM4) || (op_i == BOP_XPERM8));
  assign req_lo = req_i && !bop_wb(op_i);

  logic [63:0] clmul;
  slop_aes u_aes (
      .clk_i    (clk_i),
      .en_i     (en_i),
      .req_i    (req_aes),
      .op_i     (op_i),
      .a_i      (a_i),
      .b_i      (b_i),
      .result_o (hi_o)
  );
  slop_clmul u_clmul (
      .clk_i    (clk_i),
      .en_i     (en_i),
      .req_i    (req_clmul),
      .op_i     (op_i),
      .a_i      (a_i),
      .b_i      (b_i),
      .result_o (clmul)
  );

  // Counting looks for the top set bit: CTZ reverses the operand. The W
  // forms move the word to the top, for CLZW and CTZW with ones below
  // it, so that a zero word counts as 32.
  // XPERM looks up 16 nibbles. XPERM8 asks for the two nibbles of a
  // byte, and for zero (z) if the index is above 7.
  logic [63:0] a_rev, x_d, n_d;
  logic [7:0]  z_d;
  always_comb begin
    for (int i = 0; i < 64; i++) a_rev[i] = a_i[63-i];
    unique case (op_i)
      BOP_CLZW:  x_d = {a_i[31:0], ~32'd0};
      BOP_CTZ:   x_d = a_rev;
      BOP_CTZW:  x_d = {a_rev[63:32], ~32'd0};
      BOP_CPOPW: x_d = {a_i[31:0], 32'd0};
      default:   x_d = a_i;
    endcase
    for (int i = 0; i < 8; i++) begin
      n_d[i*8 +: 8] = b_i[i*8 +: 8];
      z_d[i] = 1'b0;
      if (op_i == BOP_XPERM8) begin
        n_d[i*8 +: 8] = {b_i[i*8 +: 3], 1'b1, b_i[i*8 +: 3], 1'b0};
        z_d[i] = |b_i[i*8 + 3 +: 5];
      end
    end
  end

  logic [5:0]  m_op_q;
  logic [63:0] m_x_q, m_n_q;
  logic [7:0]  m_z_q;
  // No reset: a result is only used after its instruction went through.
  always_ff @(posedge clk_i) begin
    if (en_i) begin
      if (req_lo) m_op_q <= op_i;
      if (req_lo && !req_clmul) m_x_q <= x_d;
      if (req_xperm) begin
        m_n_q <= n_d;
        m_z_q <= z_d;
      end
    end
  end

  logic [63:0]      xperm;
  logic [3:0][15:0] col;              // bit j of all 16 nibbles
  logic [31:0]      w;
  assign w = m_x_q[31:0];
  always_comb begin
    for (int i = 0; i < 16; i++) for (int j = 0; j < 4; j++) col[j][i] = m_x_q[i*4 + j];
    for (int i = 0; i < 16; i++)
      for (int j = 0; j < 4; j++) xperm[i*4 + j] = col[j][m_n_q[i*4 +: 4]] && !m_z_q[i/2];
    unique case (m_op_q)
      BOP_SHA256SIG0: lo_o = sext32(ror32(w, 5'd7) ^ ror32(w, 5'd18) ^ (w >> 3));
      BOP_SHA256SIG1: lo_o = sext32(ror32(w, 5'd17) ^ ror32(w, 5'd19) ^ (w >> 10));
      BOP_SHA256SUM0: lo_o = sext32(ror32(w, 5'd2) ^ ror32(w, 5'd13) ^ ror32(w, 5'd22));
      BOP_SHA256SUM1: lo_o = sext32(ror32(w, 5'd6) ^ ror32(w, 5'd11) ^ ror32(w, 5'd25));
      BOP_SHA512SIG0: lo_o = ror64(m_x_q, 6'd1) ^ ror64(m_x_q, 6'd8) ^ (m_x_q >> 7);
      BOP_SHA512SIG1: lo_o = ror64(m_x_q, 6'd19) ^ ror64(m_x_q, 6'd61) ^ (m_x_q >> 6);
      BOP_SHA512SUM0: lo_o = ror64(m_x_q, 6'd28) ^ ror64(m_x_q, 6'd34) ^ ror64(m_x_q, 6'd39);
      BOP_SHA512SUM1: lo_o = ror64(m_x_q, 6'd14) ^ ror64(m_x_q, 6'd18) ^ ror64(m_x_q, 6'd41);
      BOP_CLMUL, BOP_CLMULH, BOP_CLMULR: lo_o = clmul;
      BOP_XPERM4, BOP_XPERM8: lo_o = xperm;
      BOP_CPOP, BOP_CPOPW:    lo_o = {57'd0, cpop64(m_x_q)};
      default:                lo_o = {57'd0, lzc64(m_x_q)};
    endcase
  end

`ifndef SYNTHESIS
  // Every result must equal the one-cycle reference on the operands
  // sampled in EX.
  logic        chk_mv, chk_wv;
  logic [5:0]  chk_mop, chk_wop;
  logic [63:0] chk_lo, chk_ma, chk_mb, chk_wa, chk_wb, chk_ref, chk_got;
  assign chk_got = bop_wb(chk_wop) ? hi_o : chk_lo;
  assign chk_ref = bop_ref(chk_wop, chk_wa, chk_wb);
  initial begin
    chk_mv = 1'b0;
    chk_wv = 1'b0;
  end
  always @(posedge clk_i) begin
    if (en_i) begin
      chk_mv <= req_i;
      chk_wv <= chk_mv;
      chk_lo <= lo_o;
      chk_mop <= op_i;     chk_ma <= a_i;     chk_mb <= b_i;
      chk_wop <= chk_mop;  chk_wa <= chk_ma;  chk_wb <= chk_mb;
    end
    if (chk_wv && (chk_got != chk_ref))
      $error("slop_crypto_pipe: op=%0d a=%h b=%h: got %h, ref %h",
             chk_wop, chk_wa, chk_wb, chk_got, chk_ref);
    if (req_i && !bop_pipe(op_i))
      $error("slop_crypto_pipe: op=%0d is not one of its instructions", op_i);
  end
`endif
endmodule
`default_nettype wire
