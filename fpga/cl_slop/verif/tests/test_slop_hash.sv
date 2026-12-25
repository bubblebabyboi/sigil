// Boot ROM -> sochash firmware over the CL (issue #54).
module test_slop_hash();
  import tb_type_defines_pkg::*;
  `include "slop_test_utils.svh"
  initial slop_boot_image("hash_soc_test.bin", "SOC HASH PASS", "", 20000);
endmodule
