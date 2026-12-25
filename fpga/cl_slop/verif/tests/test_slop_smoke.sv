// Boot ROM -> FPGA smoke firmware (D$-thrashing memory test over the
// AXI/DDR path) + a 170-byte line through the virtual-UART RX path.
module test_slop_smoke();
  import tb_type_defines_pkg::*;
  `include "slop_test_utils.svh"
  initial slop_boot_image("fpga_smoke_test.bin", "FPGA SMOKE PASS",
                           slop_read_text({`SLOP_FW_DIR, "fpga_smoke_uart_in.txt"}), 400000);
endmodule
