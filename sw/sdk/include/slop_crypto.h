/* The core's AES, SHA-2, carry-less multiply and lookup instructions as C
 * functions (#212): one function, one instruction. Works in C and C++, on
 * bare metal and on Linux; needs nothing else from the SDK.
 *
 *   uint32_t s = slop_sha256sum0(a);          // SHA-256
 *   uint64_t p = slop_clmul(a, b);            // carry-less multiply
 *   uint64_t t = slop_aes64ks1i(key_hi, 3);   // AES key schedule, round 3
 *
 * The compiler must be told that the CPU has the instructions. The SDK's
 * sdk.mk does that; elsewhere use -march=rv64gc_zkn_zbc, or only the
 * parts you need: _zkne (AES encrypt), _zknd (AES decrypt), _zknh (SHA),
 * _zbc (carry-less multiply), _zbkb (bit reversal), _zbkx (lookups).
 * Calling a function whose part is missing is a compile error that names
 * the part.
 *
 * Every instruction takes the same time whatever the data. Guide, table
 * and example: docs/PROGRAMMING.md section 9.
 *
 * Why inline assembly and not GCC's built-in functions: GCC 13 emits an
 * invalid aes64ks1i, extends the SHA-256 operands needlessly, has no
 * clmulr, and has clmul and clmulh only with _zbkc. Newer versions are
 * correct, but treat a built-in as a call that may change memory, so an
 * AES loop reloads its round keys for every block (24 % slower with
 * GCC 16). */
#ifndef SLOP_CRYPTO_H
#define SLOP_CRYPTO_H

#include <stdint.h>

#if !defined(__riscv) || __riscv_xlen != 64
#error "slop_crypto.h needs a 64-bit RISC-V compiler"
#elif !defined(__riscv_zkne) && !defined(__riscv_zknd) && !defined(__riscv_zknh) && \
    !defined(__riscv_zbc) && !defined(__riscv_zbkc) && !defined(__riscv_zbkb) && \
    !defined(__riscv_zbkx)
#error "slop_crypto.h: no crypto instructions enabled; add _zkn_zbc to -march, e.g. -march=rv64gc_zkn_zbc"
#endif

/* Each function starts with the part it needs: SLOP_ZKNE_ is nothing if
 * -march has _zkne. Otherwise it is a call that the compiler reports as an
 * error as soon as the program uses the function. */
#define SLOP_CRYPTO_NEEDS_(function, part) \
  void function(void) __attribute__((error("add " part " to -march")))

#ifdef __riscv_zkne
#define SLOP_ZKNE_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zkne_, "_zkne (AES encryption)");
#define SLOP_ZKNE_ slop_needs_zkne_()
#endif
#ifdef __riscv_zknd
#define SLOP_ZKND_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zknd_, "_zknd (AES decryption)");
#define SLOP_ZKND_ slop_needs_zknd_()
#endif
#if defined(__riscv_zkne) || defined(__riscv_zknd)
#define SLOP_ZKNE_OR_ZKND_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zkne_or_zknd_, "_zkne or _zknd (AES)");
#define SLOP_ZKNE_OR_ZKND_ slop_needs_zkne_or_zknd_()
#endif
#ifdef __riscv_zknh
#define SLOP_ZKNH_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zknh_, "_zknh (SHA-256 and SHA-512)");
#define SLOP_ZKNH_ slop_needs_zknh_()
#endif
#ifdef __riscv_zbc
#define SLOP_ZBC_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zbc_, "_zbc (carry-less multiply)");
#define SLOP_ZBC_ slop_needs_zbc_()
#endif
#ifdef __riscv_zbkc /* has clmul and clmulh, but not clmulr */
#define SLOP_ZBC_OR_ZBKC_
#else
#define SLOP_ZBC_OR_ZBKC_ SLOP_ZBC_
#endif
#ifdef __riscv_zbkb
#define SLOP_ZBKB_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zbkb_, "_zbkb (bit reversal)");
#define SLOP_ZBKB_ slop_needs_zbkb_()
#endif
#ifdef __riscv_zbkx
#define SLOP_ZBKX_
#else
SLOP_CRYPTO_NEEDS_(slop_needs_zbkx_, "_zbkx (nibble and byte lookup)");
#define SLOP_ZBKX_ slop_needs_zbkx_()
#endif

#define SLOP_CRYPTO_INLINE_ static inline __attribute__((always_inline))
/* Function bodies: one instruction with one or two operands. */
#define SLOP_CRYPTO_1_(needs, type, op, a)      \
  type r;                                       \
  needs;                                        \
  __asm__(op " %0, %1" : "=r"(r) : "r"(a));     \
  return r
#define SLOP_CRYPTO_2_(needs, op, a, b)                       \
  uint64_t r;                                                 \
  needs;                                                      \
  __asm__(op " %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));       \
  return r

/* ---- AES (FIPS 197) ----
 * The 16-byte state is two registers, bytes in memory order: lo holds
 * bytes 0 to 7, hi bytes 8 to 15. One call computes half of the new
 * state: f(lo, hi) the low half, f(hi, lo) the high half. The round key
 * is not included: XOR it in afterwards. */

/* One encryption round (ShiftRows, SubBytes, MixColumns). */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64esm(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZKNE_, "aes64esm", a, b);
}
/* The last encryption round, which has no MixColumns. */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64es(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZKNE_, "aes64es", a, b);
}
/* One decryption round; its round key must have gone through aes64im. */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64dsm(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZKND_, "aes64dsm", a, b);
}
/* The last decryption round, which has no InvMixColumns. */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64ds(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZKND_, "aes64ds", a, b);
}
/* Turns half an encryption round key into a decryption one (InvMixColumns). */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64im(uint64_t key) {
  SLOP_CRYPTO_1_(SLOP_ZKND_, uint64_t, "aes64im", key);
}
/* Key schedule, second half: XORs the word from aes64ks1i (or the key half
 * before) into the next two key words. */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64ks2(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZKNE_OR_ZKND_, "aes64ks2", a, b);
}

/* uint64_t slop_aes64ks1i(uint64_t key, constant rnum)
 * Key schedule, first half: S-box, rotation and round constant for the top
 * word of key. rnum 0 to 9 is the round; 10 leaves out the rotation and
 * the constant (the extra step of AES-256). rnum is part of the
 * instruction, so this is a macro: anything but a constant from 0 to 10 is
 * a compile error. The switch below is gone from optimised code. */
SLOP_CRYPTO_INLINE_ uint64_t slop_aes64ks1i_(uint64_t key, int rnum) {
  uint64_t r;
  SLOP_ZKNE_OR_ZKND_;
#define SLOP_KS1I_(n) \
  case n: __asm__("aes64ks1i %0, %1, " #n : "=r"(r) : "r"(key)); return r
  switch (rnum) {
    SLOP_KS1I_(0); SLOP_KS1I_(1); SLOP_KS1I_(2); SLOP_KS1I_(3);
    SLOP_KS1I_(4); SLOP_KS1I_(5); SLOP_KS1I_(6); SLOP_KS1I_(7);
    SLOP_KS1I_(8); SLOP_KS1I_(9); SLOP_KS1I_(10);
    default: __builtin_unreachable();
  }
#undef SLOP_KS1I_
}
#ifdef __cplusplus
#define SLOP_CRYPTO_ASSERT_ static_assert
#else
#define SLOP_CRYPTO_ASSERT_ _Static_assert
#endif
#define slop_aes64ks1i(key, rnum)                                              \
  __extension__({                                                              \
    SLOP_CRYPTO_ASSERT_((unsigned long)(rnum) <= 10,                           \
                        "slop_aes64ks1i: rnum must be a constant from 0 to 10"); \
    slop_aes64ks1i_(key, rnum);                                                \
  })

/* ---- SHA-256 and SHA-512 (FIPS 180-4) ----
 * SHA-256 works on 32-bit words. The instructions ignore the upper half
 * of the register and sign-extend the result, which is how the compiler
 * keeps a uint32_t anyway, so SHA-256 code needs no extra instructions.
 * GCC does not know this about a single result: returning or comparing it
 * costs one sext.w. */

/* SHA-256 message schedule: ror 7 ^ ror 18 ^ shift right 3. */
SLOP_CRYPTO_INLINE_ uint32_t slop_sha256sig0(uint32_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint32_t, "sha256sig0", x);
}
/* SHA-256 message schedule: ror 17 ^ ror 19 ^ shift right 10. */
SLOP_CRYPTO_INLINE_ uint32_t slop_sha256sig1(uint32_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint32_t, "sha256sig1", x);
}
/* SHA-256 round, on a: ror 2 ^ ror 13 ^ ror 22. */
SLOP_CRYPTO_INLINE_ uint32_t slop_sha256sum0(uint32_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint32_t, "sha256sum0", x);
}
/* SHA-256 round, on e: ror 6 ^ ror 11 ^ ror 25. */
SLOP_CRYPTO_INLINE_ uint32_t slop_sha256sum1(uint32_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint32_t, "sha256sum1", x);
}
/* SHA-512 message schedule: ror 1 ^ ror 8 ^ shift right 7. */
SLOP_CRYPTO_INLINE_ uint64_t slop_sha512sig0(uint64_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint64_t, "sha512sig0", x);
}
/* SHA-512 message schedule: ror 19 ^ ror 61 ^ shift right 6. */
SLOP_CRYPTO_INLINE_ uint64_t slop_sha512sig1(uint64_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint64_t, "sha512sig1", x);
}
/* SHA-512 round, on a: ror 28 ^ ror 34 ^ ror 39. */
SLOP_CRYPTO_INLINE_ uint64_t slop_sha512sum0(uint64_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint64_t, "sha512sum0", x);
}
/* SHA-512 round, on e: ror 14 ^ ror 18 ^ ror 41. */
SLOP_CRYPTO_INLINE_ uint64_t slop_sha512sum1(uint64_t x) {
  SLOP_CRYPTO_1_(SLOP_ZKNH_, uint64_t, "sha512sum1", x);
}

/* ---- Carry-less multiply (GHASH, CRC) ----
 * Like long multiplication, but with XOR instead of addition. The product
 * of two 64-bit numbers has 127 bits, 0 to 126. */

/* Bits 0 to 63 of the product. */
SLOP_CRYPTO_INLINE_ uint64_t slop_clmul(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZBC_OR_ZBKC_, "clmul", a, b);
}
/* Bits 64 to 126 of the product. */
SLOP_CRYPTO_INLINE_ uint64_t slop_clmulh(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZBC_OR_ZBKC_, "clmulh", a, b);
}
/* Bits 63 to 126: the low half of the product if all numbers are written
 * with their bits in reverse order. */
SLOP_CRYPTO_INLINE_ uint64_t slop_clmulr(uint64_t a, uint64_t b) {
  SLOP_CRYPTO_2_(SLOP_ZBC_, "clmulr", a, b);
}
/* Reverses the bits within each byte: GCM's bit order to clmul's, and back. */
SLOP_CRYPTO_INLINE_ uint64_t slop_brev8(uint64_t x) {
  SLOP_CRYPTO_1_(SLOP_ZBKB_, uint64_t, "brev8", x);
}

/* ---- Lookup in a register (small S-boxes, byte shuffles) ---- */

/* 16 lookups in a table of 16 nibbles: result nibble i = table[index nibble i]. */
SLOP_CRYPTO_INLINE_ uint64_t slop_xperm4(uint64_t table, uint64_t index) {
  SLOP_CRYPTO_2_(SLOP_ZBKX_, "xperm4", table, index);
}
/* 8 lookups in a table of 8 bytes: result byte i = table[index byte i], or 0
 * if that index is above 7. */
SLOP_CRYPTO_INLINE_ uint64_t slop_xperm8(uint64_t table, uint64_t index) {
  SLOP_CRYPTO_2_(SLOP_ZBKX_, "xperm8", table, index);
}

#endif /* SLOP_CRYPTO_H */
