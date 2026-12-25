# SoC RTL source list for the ORFS flows (paths relative to rtl/),
# shared by flow/designs/{nangate45,sky130hd}/slop_soc/config.mk.
# It lives under rtl/ because openroad_docker.sh mounts this tree at
# designs/src/slop_soc. Order matters for slang: packages first.
SLOP_SOC_RTL = \
  core/slop_pkg.sv \
  core/slop_cache_pkg.sv \
  core/slop_regfile.sv \
  core/slop_fpregfile.sv \
  core/slop_alu.sv \
  core/slop_muldiv.sv \
  core/slop_muldiv_mc.sv \
  core/slop_fpu_pkg.sv \
  core/slop_fpu.sv \
  core/slop_bext_pkg.sv \
  core/slop_bext.sv \
  core/slop_vregfile.sv \
  core/slop_vec_pkg.sv \
  core/slop_vec.sv \
  core/slop_rvc.sv \
  core/slop_decoder.sv \
  core/slop_csr.sv \
  core/slop_mmu.sv \
  core/slop_core.sv \
  core/slop_sram_sp.sv \
  core/slop_icache.sv \
  core/slop_dcache.sv \
  core/slop_bus_arb.sv \
  core/slop_cpu.sv \
  crypto/sha256_block.sv \
  crypto/sha512_block.sv \
  crypto/keccak_f1600.sv \
  crypto/slop_hash_stream.sv \
  crypto/ec_field.sv \
  crypto/slop_crypto_top.sv \
  soc/slop_clint.sv \
  soc/slop_plic.sv \
  soc/slop_uart16550.sv \
  soc/slop_bootrom.sv \
  soc/slop_test_finisher.sv \
  soc/slop_rtc_goldfish.sv \
  soc/slop_crypto_bridge.sv \
  soc/slop_soc_fabric.sv \
  soc/slop_soc_top.sv

# sky130hd SoC configuration (W7, owner default, reversible): 4 KiB
# direct-mapped L1 I$ and D$ (64 sets x 64 B lines, one way each),
# set as slop_soc_top / slop_cpu parameter overrides by the
# sky130hd ORFS config and by the sky130 SRAM-macro simulation
# builds (sim/Makefile srammacro, make lint). Each way is the same
# 512x64 data / 64x44 tag geometry as the default caches, so the
# same OpenRAM macros map it: 2 data + 2 tag + 3 VRF = 7 macros
# instead of 15. Delete the overrides to get the default 8 KiB
# 2-way I$ / 16 KiB 4-way D$ back.
SLOP_SOC_PARAMS_SKY130 = IC_WAYS=1 DC_WAYS=1
