// Boot ROM -> cpu_soc_test firmware over the CL (issue #54).
module test_slop_cpu();
  import tb_type_defines_pkg::*;
  `include "slop_test_utils.svh"
  initial slop_boot_image("cpu_soc_test.bin", "SOC CPU PASS", "", 60000);
endmodule
