# Slopcore Phase-0 make targets. See docs/ROADMAP.md for phased goals.
RTL := rtl/soc/slop_clint.sv rtl/soc/slop_plic.sv \
       rtl/soc/slop_uart16550.sv rtl/soc/slop_bootrom.sv \
       rtl/soc/slop_test_finisher.sv rtl/soc/slop_rtc_goldfish.sv \
       rtl/soc/slop_soc_fabric.sv rtl/soc/slop_soc_top.sv
BUILD := build
# FPGA SoC top + mbus->AXI4 bridge (issue #52).
FPGA_RTL := rtl/fpga/slop_fifo.sv rtl/fpga/slop_mbus_axi4.sv \
            rtl/fpga/slop_axi_memeng.sv rtl/fpga/slop_fpga_top.sv
# AWS F2 CL core-clock half: OCL registers + FPGA top (issue #54).
# The CL top fpga/cl_slop/design/cl_slop.sv instantiates Xilinx IP
# (clock converters, SmartConnect, AWS_CLK_GEN, sh_ddr, XPM) and is
# not Verilator-linted; it is checked by the HDK XSIM/Vivado flows.
FPGA_OCL_RTL := $(FPGA_RTL) rtl/fpga/slop_ocl_regs.sv rtl/fpga/slop_fpga_ocl.sv

CORE_RTL := rtl/core/slop_pkg.sv rtl/core/slop_cache_pkg.sv rtl/core/slop_regfile.sv \
            rtl/core/slop_fpregfile.sv rtl/core/slop_alu.sv \
            rtl/core/slop_muldiv.sv \
            rtl/core/slop_muldiv_mc.sv \
            rtl/core/slop_mul_pipe.sv \
            rtl/core/slop_fpu_pkg.sv rtl/core/slop_fpu.sv \
            rtl/core/slop_bext_pkg.sv rtl/core/slop_bext.sv \
            rtl/core/slop_aes.sv rtl/core/slop_clmul.sv rtl/core/slop_crypto_pipe.sv \
            rtl/core/slop_vregfile.sv \
            rtl/core/slop_vec_pkg.sv rtl/core/slop_vec.sv \
            rtl/core/slop_rvc.sv \
            rtl/core/slop_decoder.sv rtl/core/slop_pmp.sv rtl/core/slop_csr.sv \
            rtl/core/slop_mmu.sv \
            rtl/core/slop_core.sv
# L1 caches + CPU wrapper (top: slop_cpu); the cache package
# is already in CORE_RTL.
CACHE_RTL := rtl/core/slop_sram_sp.sv \
             rtl/core/slop_icache.sv rtl/core/slop_dcache.sv \
             rtl/core/slop_bus_arb.sv rtl/core/slop_cpu.sv

.PHONY: regs regs-check test lint core-test riscv-tests openroad compliance clean
test: ## B/Zicond/scalar-crypto unit TBs + slop_host host test (needs python3, verilator, cc)
	$(MAKE) -C sim bext crypto_pipe
	$(MAKE) -C fpga/host test
	@echo "ALL TESTS PASS"

# sky130 SoC parameter overrides (SLOP_SOC_PARAMS_SKY130).
include rtl/slop_soc_files.mk
# Behavioural models of the ORFS SRAM macros (VRF + L1 arrays).
SRAM_MODELS_FAKERAM45 := $(addprefix flow/designs/nangate45/slop_soc/sram/,\
  fakeram45_256x64_1r1w.v fakeram45_512x64.v fakeram45_64x44.v)
SRAM_MODELS_SKY130 := $(addprefix flow/designs/sky130hd/slop_soc/sram/,\
  sky130_sram_1rw1r_64x256_8.v sky130_sram_1rw1r_128x256_8.v sky130_sram_1rw1r_44x64_8.v)

lint: ## Verilator lint on all synthesizable RTL
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_core $(CORE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_muldiv_mc rtl/core/slop_muldiv.sv rtl/core/slop_muldiv_mc.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_muldiv_mc -GCOMB=1 rtl/core/slop_muldiv.sv rtl/core/slop_muldiv_mc.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_cpu $(CORE_RTL) $(CACHE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_cpu +define+SLOP_COMMIT_TRACE $(CORE_RTL) $(CACHE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_SRAM_FAKERAM45 $(SRAM_MODELS_FAKERAM45) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_SRAM_SKY130 $(addprefix -G,$(SLOP_SOC_PARAMS_SKY130)) $(SRAM_MODELS_SKY130) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_SRAM_SKY130 $(SRAM_MODELS_SKY130) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_SRAM_OREG $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_VRF_OREG $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG $(CORE_RTL) $(CACHE_RTL) $(RTL)
	@# As synthesis sees it, without the simulation-only blocks (signals that only they read are fine).
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Irtl/core --top-module slop_soc_top +define+SYNTHESIS $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Irtl/core --top-module slop_fpga_ocl +define+SYNTHESIS +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG "-GRAM_SIZE=64'h1400000000" "-GHBM_PRESENT=1'b1" $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_FPGA_TIMING $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_core +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG $(CORE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_cpu +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG $(CORE_RTL) $(CACHE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_top $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_top -GAXI_DATA_W=512 $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_mbus_axi4 -GAXI_DATA_W=128 rtl/fpga/slop_mbus_axi4.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_ocl $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_ocl "-GRAM_SIZE=64'h1400000000" "-GHBM_PRESENT=1'b1" $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_axi_memeng -GAXI_DATA_W=64 rtl/fpga/slop_axi_memeng.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_axi_decerr rtl/fpga/slop_axi_decerr.sv

# CSR description (docs/CSRS.md).
HOST_CXX ?= c++
$(BUILD)/gen_regs: regs/gen_regs.cpp
	@mkdir -p $(BUILD)
	$(HOST_CXX) -std=c++17 -O1 -Wall -Wextra -Werror -o $@ $<

regs: $(BUILD)/gen_regs ## Regenerate everything derived from regs/slop_csrs.rdl
	$(BUILD)/gen_regs .

regs-check: $(BUILD)/gen_regs ## Fail if a generated CSR file is out of date
	$(BUILD)/gen_regs . --check

core-test: ## In-house core C++ Verilator TBs + directed asm + coverage (issue #18)
	$(MAKE) -C sim

riscv-tests: ## Stage gate: upstream riscv-tests rv64ui/um on the in-house core (#18)
	$(MAKE) -C sim riscv-tests

riscv-dv: ## riscv-dv random-instruction regression vs Spike (#8; TESTS= SEEDS= JOBS=)
	$(MAKE) -C sim riscv-dv

openroad: ## Dockerized OpenROAD-flow-scripts run on the whole SoC
	./scripts/openroad_docker.sh

compliance: ## ACT4 riscv-arch-test RV64I on Sail (harness validation)
	./scripts/run_compliance.sh

clean:
	rm -rf $(BUILD)
