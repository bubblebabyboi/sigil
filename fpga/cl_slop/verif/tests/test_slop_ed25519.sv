// Boot ROM -> socrtl crypto image (ed25519_soc_test).
module test_slop_ed25519();
  import tb_type_defines_pkg::*;
  `include "slop_test_utils.svh"
  initial slop_boot_image("ed25519_soc_test.bin", "SOC CRYPTO PASS", "", 800000);
endmodule
