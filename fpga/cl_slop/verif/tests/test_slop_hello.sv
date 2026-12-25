// Boot ROM -> OpenSBI fw_jump (0x8000_0000) + DTB (0x8300_0000) ->
// S-mode payload s_hello (0x8020_0000), the OpenSBI layout the host
// runtime uses for Linux.
module test_slop_hello();
  import tb_type_defines_pkg::*;
  `include "slop_test_utils.svh"
  initial begin
    bit ok;
    slop_power_up();
    slop_load_pcis({`SLOP_FW_DIR, "fw_jump.bin"}, `SLOP_DDR(32'h8000_0000));
    slop_load_pcis({`SLOP_FW_DIR, "slop.dtb"},   `SLOP_DDR(32'h8300_0000));
    slop_load_pcis({`SLOP_FW_DIR, "s_hello.bin"}, `SLOP_DDR(32'h8020_0000));
    slop_run("HELLO FROM S-MODE", "", 400000, ok);
    slop_finish();
  end
endmodule
