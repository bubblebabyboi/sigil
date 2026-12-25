// Boot ROM -> socrtl crypto image (crypto_soc_test).
module test_slop_crypto();
  import tb_type_defines_pkg::*;
  `include "slop_test_utils.svh"
  initial slop_boot_image("crypto_soc_test.bin", "SOC CRYPTO PASS", "", 800000);
endmodule
