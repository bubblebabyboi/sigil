#!/usr/bin/env bash
# Generate ACT4 (riscv-arch-test) self-checking ELFs for the
# Slopcore in-house core DUT config in sw/act4-core/ (stage 3d).
# Generation only: ELFs land in
# third_party/riscv-arch-test/work/slop-core/elfs/ and are
# then run on the core by sim/run_act_core.sh. The Sail
# reference supplies expected results at generation time; each
# ELF is self-checking and reports via the HTIF tohost halt.
#
# What to build: SHARD=<name>, a line of sw/act4-core/suites.txt, or
# EXTENSIONS=<suite,...> (default I,M). JOBS: compile and Sail jobs
# (default: one per CPU).
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -n "${SHARD:-}" ]; then
  EXTENSIONS=$(awk -v s="$SHARD" '$1 == s { print $2 }' sw/act4-core/suites.txt)
  [ -n "$EXTENSIONS" ] || { echo "no shard '$SHARD' in sw/act4-core/suites.txt" >&2; exit 1; }
fi
EXTENSIONS=${EXTENSIONS:-I,M}
ACT=third_party/riscv-arch-test
[ -d "$ACT/framework" ] || { echo "fetch riscv-arch-test first: ./scripts/setup.sh --fetch-act"; exit 1; }
command -v mise >/dev/null || { echo "install mise (https://mise.jdx.dev)"; exit 1; }
[ -x third_party/sail/bin/sail_riscv_sim ] || { echo "install Sail 0.15 into third_party/sail"; exit 1; }
if command -v riscv64-unknown-elf-gcc >/dev/null; then
  toolchain_prefix=riscv64-unknown-elf-
elif command -v riscv64-elf-gcc >/dev/null; then
  toolchain_prefix=riscv64-elf-
else
  echo "install a RISC-V bare-metal GCC (riscv64-unknown-elf- or riscv64-elf-)" >&2; exit 1
fi

mkdir -p build/riscv-alias/bin
for t in gcc g++ objdump objcopy nm ar as ld readelf size strip ranlib; do
  src="$(command -v "${toolchain_prefix}$t" || true)"
  if [ -n "$src" ]; then
    ln -sf "$src" "build/riscv-alias/bin/riscv64-unknown-elf-$t"
  fi
done
[ -x build/riscv-alias/bin/riscv64-unknown-elf-gcc ] || { echo "RISC-V GCC alias failed" >&2; exit 1; }
ln -sf "$PWD/third_party/sail/bin/sail_riscv_sim" build/riscv-alias/bin/sail_riscv_sim

if [ "$(uname -s)" = Darwin ] && [ -f /opt/homebrew/lib/libz3.dylib ]; then
  D="$HOME/.cache/udb/z3/z3-5.1.0/arm64"; mkdir -p "$D"
  for n in libz3.so libz3.so.4.8 libz3 z3 libz3.dylib; do
    [ -f "$D/$n" ] || cp /opt/homebrew/lib/libz3.dylib "$D/$n"
  done
fi

# Canonical config lives in sw/act4-core/ (committed); sync a
# copy into the (uncommitted) third_party tree on every run.
DST="$ACT/config/cores/slop-core"
mkdir -p "$DST"
cp sw/act4-core/slop-core.yaml sw/act4-core/sail.json \
   sw/act4-core/link.ld sw/act4-core/rvmodel_macros.h \
   sw/act4-core/test_config.yaml sw/act4-core/run_cmd.txt "$DST/"
echo "Synced DUT config to $DST"

cd "$ACT"
mise trust >/dev/null 2>&1 || true
export PATH="$PWD/../../build/riscv-alias/bin:$PATH"
# The stamps do not depend on EXTENSIONS: without this, the sources of a
# second set of suites would not be generated.
rm -f work/stamps/*.stamp
mise exec -- make tests EXTENSIONS="$EXTENSIONS"
grep -v '^#' ../../sw/act4-core/no_elf.txt | while read -r t; do rm -f tests/rv64i/*/"$t.S"; done
mise exec -- make elfs \
  CONFIG_FILES=config/cores/slop-core/test_config.yaml \
  EXTENSIONS="$EXTENSIONS" FAST=1

ELFS=work/slop-core/elfs
for e in ${EXTENSIONS//,/ }; do
  n=$(find "$ELFS" -path "*/$e/*.elf" | wc -l)
  [ "$n" -gt 0 ] || { echo "suite $e: no test for this configuration" >&2; exit 1; }
done
# What was generated: run_act_core_par.sh runs exactly this.
(cd "$ELFS" && find . -name '*.elf' | sort | xargs sha256sum > SHA256SUMS)
echo "ELFs: $(wc -l < "$ELFS/SHA256SUMS") in $ACT/$ELFS/"
