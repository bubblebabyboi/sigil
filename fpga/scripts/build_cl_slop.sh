#!/usr/bin/env bash
# Build the Slopcore AWS F2 CL design checkpoint (issue #54) with the
# aws-fpga HDK (v2.3.5, Small Shell) on an F2 Developer AMI.
#
#   fpga/scripts/build_cl_slop.sh [--recipe-b B1] [--recipe-hbm H0] [--tag YYYY_MM_DD-HHMMSS]
#                                  [--flow BuildAll|SynthCL|ImplCL]
#                                  [--fpga-timing] [--define NAME[=VALUE]]...
#                                  [--threads N]
#
# Needs AWS_FPGA_REPO_DIR (an aws-fpga checkout at tag v2.3.5) or
# ~/src/project_data/aws-fpga, and Vivado on PATH (the Developer AMI's
# login shell). Always builds unencrypted (--no-encrypt) so the AFI
# can be published and rebuilt from this repository.
#
# Core clock = AWS_CLK_GEN clk_extra_b1, frequency by group-B recipe:
#   B1 (default) 62.5 MHz  -- interim label until #53 closes 100 MHz
#   B4 75 MHz, B5 100 MHz  (B0 125, B2 225, B3 62.5)
# 100 MHz (B5) needs the #53 FPGA timing structures: --fpga-timing
# defines SLOP_FPGA_TIMING and SLOP_VRF_OREG for CL synthesis (the
# FPGA setting of docs/FPGA_TIMING_53.md; without it the SoC is the
# default configuration). --define adds any other Verilog define.
# Groups A/C are unused (HDK defaults A1, C0). HBM group: clk_hbm_axi
# for the HBM AXI port, recipe H0 = 250 MHz by default (one port at
# 32 B x 250 MHz is twice what the core-clock memory engine can use; the
# HDK's 450 MHz H2 does not close the HBM port -> AXI3 slice CE path
# with the SoC floorplan, see docs/FPGA_F2.md).
#
# --threads N sets Vivado's thread limit (its default is 8). There is no
# incremental mode: Vivado cannot do incremental synthesis in the HDK's
# out-of-context flow, and incremental place and route was slower than a
# full build when tried (2026-12-26).
#
# Output: fpga/cl_slop/build/checkpoints/<TAG>.Developer_CL.tar
# (+ <TAG>.slop_source.txt: the Slopcore and aws-fpga commits built;
# a `git archive` export can carry the commit in a .git-rev file)
# (DCP + manifest for create-fpga-image, issue #55) and reports in
# fpga/cl_slop/build/reports/.
set -euo pipefail
RECIPE_B=B1
RECIPE_HBM=H0
TAG=""
FLOW=BuildAll
DEFINES=()
THREADS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --recipe-b) RECIPE_B="$2"; shift 2 ;;
    --recipe-hbm) RECIPE_HBM="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --flow) FLOW="$2"; shift 2 ;;
    --fpga-timing) DEFINES+=(SLOP_FPGA_TIMING SLOP_VRF_OREG); shift ;;
    --define)
      [[ "$2" =~ ^[A-Za-z_][A-Za-z0-9_]*(=[A-Za-z0-9_]+)?$ ]] ||
        { echo "--define takes NAME or NAME=VALUE" >&2; exit 2; }
      DEFINES+=("$2"); shift 2 ;;
    --threads) THREADS="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AWS_FPGA_REPO_DIR="${AWS_FPGA_REPO_DIR:-$HOME/src/project_data/aws-fpga}"
export CL_DIR="$REPO/fpga/cl_slop"
# Extra Verilog defines for synth_cl_slop.tcl (space separated).
export SLOP_CL_DEFINES="${DEFINES[*]}"
# hdk_setup.sh is not -u/-e clean.
set +euo pipefail
cd "$AWS_FPGA_REPO_DIR"
# shellcheck disable=SC1091
source hdk_setup.sh > "$CL_DIR/build/hdk_setup.log" 2>&1
set -euo pipefail
[ -n "${HDK_SHELL_DIR:-}" ] || {
  echo "hdk_setup.sh failed; see $CL_DIR/build/hdk_setup.log" >&2; exit 1; }
grep -q "RELEASE_VERSION=2.3.5" "$AWS_FPGA_REPO_DIR/release_version.txt" ||
  echo "WARNING: aws-fpga is not v2.3.5 ($(cat "$AWS_FPGA_REPO_DIR/release_version.txt"))" >&2
S="$CL_DIR/build/scripts"
for f in aws_build_dcp_from_cl.py build_all.tcl build_level_1_cl.tcl; do
  ln -sf "$HDK_SHELL_DIR/build/scripts/$f" "$S/$f"
done
if [ -n "$THREADS" ]; then
  rm "$S/build_all.tcl"
  { echo "set_param general.maxThreads $THREADS"
    cat "$HDK_SHELL_DIR/build/scripts/build_all.tcl"; } > "$S/build_all.tcl"
fi
cd "$S"
args=(-c cl_slop --mode small_shell --flow "$FLOW" --aws_clk_gen --no-encrypt
      --clock_recipe_a A1 --clock_recipe_b "$RECIPE_B"
      --clock_recipe_c C0 --clock_recipe_hbm "$RECIPE_HBM")
# The HDK writes the tag into the AFI manifest "date" field, so keep the
# HDK's own timestamp format.
[ -n "$TAG" ] || TAG=$(date +%Y_%m_%d-%H%M%S)
[[ "$TAG" =~ ^[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{6}$ ]] ||
  { echo "--tag must look like YYYY_MM_DD-HHMMSS (manifest date field)" >&2; exit 2; }
args+=(--tag "$TAG")
REV=$(cat "$REPO/.git-rev" 2>/dev/null || git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)
mkdir -p "$CL_DIR/build/checkpoints"
DEFS_TXT="${SLOP_CL_DEFINES:-none}"
echo "slop $REV recipe_b=$RECIPE_B recipe_hbm=$RECIPE_HBM defines=${DEFS_TXT// /,} aws-fpga $(git -C "$AWS_FPGA_REPO_DIR" rev-parse HEAD 2>/dev/null)" \
  > "$CL_DIR/build/checkpoints/$TAG.slop_source.txt"
echo "build_cl_slop: tag $TAG, slop $REV, recipe_b=$RECIPE_B recipe_hbm=$RECIPE_HBM defines=${DEFS_TXT// /,}"
python3 ./aws_build_dcp_from_cl.py "${args[@]}"
