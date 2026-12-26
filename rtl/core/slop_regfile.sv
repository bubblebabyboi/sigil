// 32x64 register file, four combinational read ports, two clocked
// write ports. x0 reads as zero and ignores writes. The two ports
// never write the same register in one cycle (slop_core never pairs
// two writers of one register).
//
// LVT = 1 builds it from two one-write memories, one per write port,
// and a bit per register that says which of them holds the last value:
// FPGA LUT RAM has only one write port.
`default_nettype none
module slop_regfile #(
    parameter bit LVT = 1'b0
) (
    input  wire              clk_i,
    input  wire  [1:0]       we_i,
    input  wire  [1:0][4:0]  waddr_i,
    input  wire  [1:0][63:0] wdata_i,
    input  wire  [3:0][4:0]  raddr_i,
    output logic [3:0][63:0] rdata_o
);
  logic [1:0] we;
  assign we[0] = we_i[0] && (waddr_i[0] != 5'd0);
  assign we[1] = we_i[1] && (waddr_i[1] != 5'd0);

  if (LVT) begin : g_lvt
    logic [63:0] bank0_q [0:31];
    logic [63:0] bank1_q [0:31];
    logic [31:0] last_q;
    always_ff @(posedge clk_i) begin
      if (we[0]) bank0_q[waddr_i[0]] <= wdata_i[0];
    end
    always_ff @(posedge clk_i) begin
      if (we[1]) bank1_q[waddr_i[1]] <= wdata_i[1];
    end
    always_ff @(posedge clk_i) begin
      if (we[0]) last_q[waddr_i[0]] <= 1'b0;
      if (we[1]) last_q[waddr_i[1]] <= 1'b1;
    end
    for (genvar p = 0; p < 4; p++) begin : g_rd
      assign rdata_o[p] = (raddr_i[p] == 5'd0) ? 64'd0 :
                          last_q[raddr_i[p]] ? bank1_q[raddr_i[p]] : bank0_q[raddr_i[p]];
    end
  end else begin : g_flops
    logic [63:0] regs_q [0:31];
    always_ff @(posedge clk_i) begin
      if (we[0]) regs_q[waddr_i[0]] <= wdata_i[0];
      if (we[1]) regs_q[waddr_i[1]] <= wdata_i[1];
    end
    for (genvar p = 0; p < 4; p++) begin : g_rd
      assign rdata_o[p] = (raddr_i[p] == 5'd0) ? 64'd0 : regs_q[raddr_i[p]];
    end
  end
endmodule
`default_nettype wire
