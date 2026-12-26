// Slopcore in-house core: the one-cycle bit-manipulation
// instructions (Zba, Zbb, Zbs, Zicond, Zbkb). Combinational;
// selected by ctrl.bext with the operation in ctrl.bext_op.
// AES, SHA, carry-less multiply, XPERM and bit counting are in
// slop_crypto_pipe (#207), which has the result later; this
// unit then returns 0.

module slop_bext import slop_bext_pkg::*; (
    input  logic [5:0]  op_i,
    input  logic [63:0] a_i,       // rs1 (forwarded)
    input  logic [63:0] b_i,       // rs2 or shamt-bearing imm
    output logic [63:0] result_o
);

  // Op encodings and helpers: slop_bext_pkg.
  always_comb begin
    logic [63:0] r;
    logic [31:0] w32;
    logic [63:0] a32z;   // zero-extended rs1[31:0] (local: the
                         // upper half is a constant tie-off)
    a32z = {32'b0, a_i[31:0]};
    r = 64'b0;
    w32 = 32'b0;

    unique case (op_i)
      BOP_ADD_UW:   r = a32z + b_i;
      BOP_SH1ADD:   r = (a_i << 1) + b_i;
      BOP_SH2ADD:   r = (a_i << 2) + b_i;
      BOP_SH3ADD:   r = (a_i << 3) + b_i;
      BOP_SH1ADDUW: r = (a32z << 1) + b_i;
      BOP_SH2ADDUW: r = (a32z << 2) + b_i;
      BOP_SH3ADDUW: r = (a32z << 3) + b_i;
      BOP_SLLI_UW:  r = a32z << b_i[5:0];
      BOP_ANDN:     r = a_i & ~b_i;
      BOP_ORN:      r = a_i | ~b_i;
      BOP_XNOR:     r = ~(a_i ^ b_i);
      BOP_MAX:  r = ($signed(a_i) >= $signed(b_i)) ? a_i : b_i;
      BOP_MAXU: r = (a_i >= b_i) ? a_i : b_i;
      BOP_MIN:  r = ($signed(a_i) <= $signed(b_i)) ? a_i : b_i;
      BOP_MINU: r = (a_i <= b_i) ? a_i : b_i;
      BOP_SEXT_B: r = {{56{a_i[7]}}, a_i[7:0]};
      BOP_SEXT_H: r = {{48{a_i[15]}}, a_i[15:0]};
      BOP_ROL:  r = ror64(a_i, 6'd0 - b_i[5:0]);
      BOP_ROLW: begin
        w32 = ror32(a_i[31:0], 5'd0 - b_i[4:0]);
        if (b_i[4:0] == 5'd0) w32 = a_i[31:0];
        r = {{32{w32[31]}}, w32};
      end
      BOP_ROR:  r = ror64(a_i, b_i[5:0]);
      BOP_RORW: begin
        w32 = ror32(a_i[31:0], b_i[4:0]);
        r = {{32{w32[31]}}, w32};
      end
      BOP_ORC_B: begin
        for (int i = 0; i < 8; i++) begin
          r[i*8 +: 8] = (a_i[i*8 +: 8] != 8'b0) ? 8'hFF : 8'h00;
        end
      end
      BOP_REV8: begin
        for (int i = 0; i < 8; i++) begin
          r[i*8 +: 8] = a_i[(7-i)*8 +: 8];
        end
      end
      BOP_BCLR: r = a_i & ~(64'b1 << b_i[5:0]);
      BOP_BEXT: r = {63'b0, a_i[b_i[5:0]]};
      BOP_BINV: r = a_i ^ (64'b1 << b_i[5:0]);
      BOP_BSET: r = a_i | (64'b1 << b_i[5:0]);
      BOP_CZEQZ: r = (b_i == 64'b0) ? 64'b0 : a_i;
      BOP_CZNEZ: r = (b_i != 64'b0) ? 64'b0 : a_i;
      BOP_PACK:  r = {b_i[31:0], a_i[31:0]};
      BOP_PACKH: r = {48'b0, b_i[7:0], a_i[7:0]};
      BOP_PACKW: begin
        w32 = {b_i[15:0], a_i[15:0]};
        r = {{32{w32[31]}}, w32};
      end
      BOP_BREV8: begin
        for (int i = 0; i < 8; i++) begin
          for (int j = 0; j < 8; j++) begin
            r[i*8+j] = a_i[i*8 + (7-j)];
          end
        end
      end
      default: r = 64'b0;
    endcase
    result_o = r;
  end

endmodule
