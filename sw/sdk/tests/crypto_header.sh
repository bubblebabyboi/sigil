#!/usr/bin/env bash
# Checks what a run cannot show about slop_crypto.h: it compiles without
# warnings in C and C++ at every optimisation level, each instruction
# group works alone, a missing group or a bad round number is a compile
# error that says so, SHA-256 needs no sign or zero extensions, and
# aes64ks1i is a single instruction.
#   crypto_header.sh [gcc]      default riscv64-elf-gcc
set -euo pipefail
cc=${1:-riscv64-elf-gcc}
cxx=${cc%gcc*}g++${cc##*gcc}
sdk=$(cd "$(dirname "$0")/.." && pwd)
src=$sdk/../examples/crypto_instr/crypto_instr.c
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
warn="-Wall -Wextra -Wconversion -Wshadow -pedantic -Werror"
common="-mabi=lp64d -I$sdk/include"
all=rv64gc_zkn_zbc
"$cc" -dM -E -x c /dev/null | grep __linux__ > /dev/null && hosted= || hosted=-ffreestanding
checks=0

die() { echo "crypto_header FAIL ($cc): $*"; exit 1; }

# builds <what> <march> <code> [flags]: compiles in C and in C++.
builds() {
  local lang
  printf '#include "slop_crypto.h"\n%s\n' "$3" > "$tmp/t.c"
  for lang in "$cc -std=gnu11 -x c" "$cxx -std=c++17 -x c++"; do
    $lang $common $hosted $warn -march="$2" ${4:--O2} -c "$tmp/t.c" -o "$tmp/t.o" 2> "$tmp/err" ||
      { cat "$tmp/err"; die "$1 does not compile ($lang)"; }
    checks=$((checks + 1))
  done
}
# fails <march> <text of the error> <code>: must not compile, for this reason.
fails() {
  local lang opt
  printf '#include "slop_crypto.h"\n%s\n' "$3" > "$tmp/t.c"
  for lang in "$cc -std=gnu11 -x c" "$cxx -std=c++17 -x c++"; do
    for opt in -O0 -O2; do
      if $lang $common $hosted -march="$1" $opt -c "$tmp/t.c" -o "$tmp/t.o" 2> "$tmp/err"; then
        die "compiled, but should not ($lang $opt -march=$1): $3"
      fi
      grep -q "error: .*$2" "$tmp/err" || { cat "$tmp/err"; die "no error with '$2': $3"; }
      checks=$((checks + 1))
    done
  done
}

# The whole test program, which calls every function.
for opt in -O0 -O1 -O2 -O3 -Os; do
  for lang in "$cc -std=gnu11 -x c" "$cxx -std=c++17 -x c++"; do
    $lang $common $hosted $warn -march=$all $opt -DSLOP_PROG='"crypto_instr"' -c "$src" -o "$tmp/t.o" ||
      die "crypto_instr.c with $lang $opt"
    checks=$((checks + 1))
  done
done

enc='uint64_t f(uint64_t a, uint64_t b) { return slop_aes64es(a, b) ^ slop_aes64esm(a, b); }'
dec='uint64_t f(uint64_t a, uint64_t b) { return slop_aes64ds(a, b) ^ slop_aes64dsm(a, slop_aes64im(b)); }'
key='uint64_t f(uint64_t a, uint64_t b) {
  return slop_aes64ks2(slop_aes64ks1i(slop_aes64ks1i(a, 0), 10), b);
}'
sha='uint64_t f(uint32_t a, uint64_t b) { return slop_sha512sum0(b) + slop_sha256sum0(a); }'
mul='uint64_t f(uint64_t a, uint64_t b) { return slop_clmul(a, b) ^ slop_clmulh(a, b); }'
rev='uint64_t f(uint64_t a, uint64_t b) { return slop_clmulr(a, b); }'
bit='uint64_t f(uint64_t a) { return slop_brev8(a); }'
tab='uint64_t f(uint64_t a, uint64_t b) { return slop_xperm4(a, b) ^ slop_xperm8(a, b); }'

# Each part alone is enough for its functions; the unused others are no error.
for opt in -O0 -O2; do
  builds "AES encryption" rv64gc_zkne "$enc" $opt
  builds "AES decryption" rv64gc_zknd "$dec" $opt
  builds "AES keys (zkne)" rv64gc_zkne "$key" $opt
  builds "AES keys (zknd)" rv64gc_zknd "$key" $opt
  builds "SHA" rv64gc_zknh "$sha" $opt
  builds "clmul (zbc)" rv64gc_zbc "$mul" $opt
  builds "clmul (zbkc)" rv64gc_zbkc "$mul" $opt
  builds "clmulr" rv64gc_zbc "$rev" $opt
  builds "brev8" rv64gc_zbkb "$bit" $opt
  builds "xperm" rv64gc_zbkx "$tab" $opt
done

fails rv64gc "no crypto instructions enabled; add _zkn_zbc to -march" ""
fails rv64gc_zknh "add _zkne (AES encryption) to -march" "$enc"
fails rv64gc_zkne "add _zknd (AES decryption) to -march" "$dec"
fails rv64gc_zknh "add _zkne or _zknd (AES) to -march" "$key"
fails rv64gc_zknh "add _zkne or _zknd (AES) to -march" \
  'uint64_t f(uint64_t a) { return slop_aes64ks1i(a, 1); }'
fails rv64gc_zkne "add _zknh (SHA-256 and SHA-512) to -march" "$sha"
fails rv64gc_zkne "add _zbc (carry-less multiply) to -march" "$mul"
fails rv64gc_zbkc "add _zbc (carry-less multiply) to -march" "$rev"
fails rv64gc_zkne "add _zbkb (bit reversal) to -march" "$bit"
fails rv64gc_zkne "add _zbkx (nibble and byte lookup) to -march" "$tab"
for round in 11 -1 256; do
  fails $all "rnum must be a constant from 0 to 10" \
    "uint64_t f(uint64_t a) { return slop_aes64ks1i(a, $round); }"
done
fails $all "constant" 'uint64_t f(uint64_t a, int n) { return slop_aes64ks1i(a, n); }'

# A SHA-256 schedule step and half a round, on values that come from memory.
builds "SHA-256 step" $all 'void f(uint32_t *w, uint32_t *s) {
  w[16] = w[0] + slop_sha256sig0(w[1]) + w[9] + slop_sha256sig1(w[14]);
  s[8] = s[7] + slop_sha256sum1(s[4]) + slop_sha256sum0(s[0] + w[16]);
}'
"${cc%gcc*}objdump" -d "$tmp/t.o" > "$tmp/dis"
[ "$(grep -c sha256 "$tmp/dis")" = 4 ] || die "expected four SHA-256 instructions"
if grep -E '[sz]ext\.|add\.uw|s[lr][la]i|lwu' "$tmp/dis"; then die "needless extension in SHA-256 code"; fi

# Two aes64ks1i and one aes64ks2: with the return, four instructions.
for opt in -O1 -O2 -Os; do
  builds "AES key step" $all "$key" $opt
  "${cc%gcc*}objdump" -d "$tmp/t.o" > "$tmp/dis"
  if [ "$(grep -c aes64ks "$tmp/dis")" != 3 ] || [ "$(grep -cE '^ +[0-9a-f]+:' "$tmp/dis")" != 4 ]; then
    cat "$tmp/dis"
    die "expected only the three AES instructions ($opt)"
  fi
done

echo "crypto_header PASS ($cc $("$cc" -dumpfullversion), $checks compiles)"
