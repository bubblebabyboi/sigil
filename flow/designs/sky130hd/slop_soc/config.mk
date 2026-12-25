# slop_soc_top on sky130hd (same RTL as nangate45/slop_soc via
# the shared rtl/slop_soc_files.mk). sky130 configuration:
#  - SLOP_SRAM_SKY130: SRAM macros, with registered read outputs
#    (slop_cache_pkg::SRAM_OREG: one more cycle per VRF read and
#    cache hit, no logic after the falling-edge OpenRAM outputs);
#  - SLOP_SOC_PARAMS_SKY130 (rtl/slop_soc_files.mk): 4 KiB
#    direct-mapped L1 I$ and D$ (owner default for the Caravel fit;
#    drop the -G overrides for the default 8 KiB + 16 KiB caches).
# Macros, all OpenRAM macros shipped with ORFS (sky130ram), 7 in all:
#   VRF banks, 3x 256x64 1R1W byte-write: sky130_sram_1rw1r_64x256_8
#   L1 data ways, 2x 512x64: sky130_sram_1rw1r_128x256_8 as 256x128
#   L1 tag ways, 2x 64x44: sky130_sram_1rw1r_44x64_8
# The .v models (sram/gen_openram_models.py) give slang the ports;
# the .libs blackbox them.
export DESIGN_NAME = slop_soc_top
export PLATFORM    = sky130hd
export SYNTH_HDL_FRONTEND = slang
# -DSYNTHESIS: see nangate45/slop_soc/config.mk (ORFS also passes it).
export SYNTH_SLANG_ARGS = --unroll-limit=200000 -DSYNTHESIS -DSLOP_SRAM_SKY130 \
  $(foreach p,$(SLOP_SOC_PARAMS_SKY130),-G $(p))
SKY130_RAM = $(FLOW_HOME)/platforms/sky130ram
SKY130_MACROS = sky130_sram_1rw1r_64x256_8 sky130_sram_1rw1r_128x256_8 \
                sky130_sram_1rw1r_44x64_8
export ADDITIONAL_LEFS = $(foreach m,$(SKY130_MACROS),$(SKY130_RAM)/$(m)/$(m).lef)
export ADDITIONAL_LIBS = $(foreach m,$(SKY130_MACROS),$(SKY130_RAM)/$(m)/$(m)_TT_1p8V_25C.lib)
export ADDITIONAL_GDS  = $(foreach m,$(SKY130_MACROS),$(SKY130_RAM)/$(m)/$(m).gds)
# SoC RTL list shared with the other platform's config (located
# relative to this file: DESIGN_HOME is not yet set while ORFS reads
# the design config).
include $(abspath $(dir $(lastword $(MAKEFILE_LIST)))../../src/slop_soc/slop_soc_files.mk)
export VERILOG_FILES = \
  $(foreach m,$(SKY130_MACROS),$(DESIGN_HOME)/$(PLATFORM)/slop_soc/sram/$(m).v) \
  $(addprefix $(DESIGN_HOME)/src/slop_soc/,$(SLOP_SOC_RTL))
# slop_fpu_ops.svh is `included by slop_fpu_pkg.sv and
# slop_fpu.sv.
export VERILOG_INCLUDE_DIRS = $(DESIGN_HOME)/src/slop_soc/core
# W3 (#6) put sha512_block in the SoC: its 80x64 message schedule (5,120
# bits, flops) and its 80-entry K table (padded to 128x64 = 8,192 bits,
# constant logic) exceed ORFS's default 4096-bit inferred-memory guard.
# Both are intended to build from flops/logic, as in the crypto macro.
export SYNTH_MEMORY_MAX_BITS = 8192
export SDC_FILE      = $(DESIGN_HOME)/sky130hd/slop_soc/constraint.sdc
# Floorplan sized for the Caravel user area (2920 x 3520 um): a
# 2900 x 3500 um die (10.15 mm^2) with a ~10 um core margin. Std
# cells (~3.0 mm^2 after synthesis) and the 7 macros (2.914 mm^2)
# give ~45 % std-cell utilization of the space left by the macros
# and their halos.
export DIE_AREA  = 0 0 2900 3500
export CORE_AREA = 10 10 2890 3490
export PLACE_DENSITY_LB_ADDON = 0.05
# The OpenRAM macros are up to ~1.1 mm x 0.6 mm; leave room around them.
export MACRO_PLACE_HALO = 40 40
# Global-routing capacity derating (default 0.5). At 0.5 FastRoute
# could not clear the congestion; at 0.2 it ended, after 1.5 h, with
# 3,431 gcells over by 1-2 tracks (60 % average usage, mostly met2/
# met4 in the middle of the die) and GRT-0116. ORFS's sky130hd
# microwatt (also SRAM macros) uses 0.15. Use 0.1 and let the flow
# carry any small leftover overflow into detailed routing, which is
# then judged by its own DRC count.
export ROUTING_LAYER_ADJUSTMENT = 0.1
export PRE_GLOBAL_ROUTE_TCL = $(DESIGN_HOME)/$(PLATFORM)/slop_soc/pre_grt.tcl
export GLOBAL_ROUTE_ARGS = -congestion_iterations 30 -congestion_report_iter_step 5 -allow_congestion -verbose
# Design PDN: the platform one plus met4 straps over the OpenRAM
# macros' met3 vdd/gnd pins (see pdn.tcl).
export PDN_TCL = $(DESIGN_HOME)/$(PLATFORM)/slop_soc/pdn.tcl
