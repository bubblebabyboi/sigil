/* crypto_instr: every function of slop_crypto.h, checked two ways.
 *
 *   1. Published answers: AES-128 and AES-256 (FIPS 197 C.1 and C.3),
 *      SHA-256 and SHA-512 of "abc" (FIPS 180-4), carry-less products from
 *      Intel's GCM white paper, and the S-box of the PRESENT cipher.
 *   2. Plain C written from the standards, on corner cases and random
 *      values.
 * Also a short example of each algorithm. For your own program: this is
 * test code, not reviewed for side channels.
 *
 * On Linux: gcc -O2 -march=rv64gc_zkn_zbc crypto_instr.c (with
 * slop_crypto.h in the same directory). */
#include "slop_crypto.h"
#ifdef __linux__
#include <stdio.h>
#include <stdlib.h>
#define slop_printf printf
#define SLOP_CHECK(cond) \
  ((cond) ? (void)0 : (printf("check failed at line %d: %s\n", __LINE__, #cond), exit(1)))
#else
#include "slop.h"
#endif

/* ---------------- AES with the instructions ---------------- */
typedef struct {
  uint64_t k[32]; /* round keys, two halves each */
  int rounds;
} aes_key;

static void aes128_expand(aes_key *key, const uint64_t in[2]) {
  uint64_t *k = key->k;
  key->rounds = 10;
  k[0] = in[0];
  k[1] = in[1];
#define STEP128(i)                                       \
  k[2] = slop_aes64ks2(slop_aes64ks1i(k[1], i), k[0]);   \
  k[3] = slop_aes64ks2(k[2], k[1]);                      \
  k += 2
  STEP128(0); STEP128(1); STEP128(2); STEP128(3); STEP128(4);
  STEP128(5); STEP128(6); STEP128(7); STEP128(8); STEP128(9);
}

static void aes256_expand(aes_key *key, const uint64_t in[4]) {
  uint64_t *k = key->k;
  key->rounds = 14;
  for (int i = 0; i < 4; i++) k[i] = in[i];
#define STEP256(i)                                       \
  k[4] = slop_aes64ks2(slop_aes64ks1i(k[3], i), k[0]);   \
  k[5] = slop_aes64ks2(k[4], k[1]);                      \
  k[6] = slop_aes64ks2(slop_aes64ks1i(k[5], 10), k[2]);  \
  k[7] = slop_aes64ks2(k[6], k[3]);                      \
  k += 4
  STEP256(0); STEP256(1); STEP256(2); STEP256(3);
  STEP256(4); STEP256(5); STEP256(6);
}

static void aes_encrypt(const aes_key *key, const uint64_t in[2], uint64_t out[2]) {
  const uint64_t *k = key->k;
  uint64_t lo = in[0] ^ k[0], hi = in[1] ^ k[1];
  for (int i = 1; i < key->rounds; i++) {
    const uint64_t t = slop_aes64esm(lo, hi) ^ k[2 * i];
    hi = slop_aes64esm(hi, lo) ^ k[2 * i + 1];
    lo = t;
  }
  out[0] = slop_aes64es(lo, hi) ^ k[2 * key->rounds];
  out[1] = slop_aes64es(hi, lo) ^ k[2 * key->rounds + 1];
}

static void aes_decrypt(const aes_key *key, const uint64_t in[2], uint64_t out[2]) {
  const uint64_t *k = key->k;
  uint64_t lo = in[0] ^ k[2 * key->rounds], hi = in[1] ^ k[2 * key->rounds + 1];
  for (int i = key->rounds - 1; i > 0; i--) {
    const uint64_t t = slop_aes64dsm(lo, hi) ^ slop_aes64im(k[2 * i]);
    hi = slop_aes64dsm(hi, lo) ^ slop_aes64im(k[2 * i + 1]);
    lo = t;
  }
  out[0] = slop_aes64ds(lo, hi) ^ k[0];
  out[1] = slop_aes64ds(hi, lo) ^ k[1];
}

/* ---------------- SHA-256 and SHA-512 with the instructions ---------------- */
/* SHA-256's constants are the upper halves of SHA-512's. */
static const uint64_t K[80] = {
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817};
static const uint64_t IV[8] = {
    0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
    0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179};

/* Hash of a message that fits one block, given as 16 padded words. */
#define SHA_ONE_BLOCK(name, word, rounds, shift, S0, S1, s0, s1)                      \
  static void name(const word m[16], word h[8]) {                                     \
    word w[rounds], v[8];                                                             \
    for (int i = 0; i < 16; i++) w[i] = m[i];                                         \
    for (int i = 16; i < rounds; i++)                                                 \
      w[i] = w[i - 16] + s0(w[i - 15]) + w[i - 7] + s1(w[i - 2]);                     \
    for (int i = 0; i < 8; i++) v[i] = (word)(IV[i] >> shift);                        \
    for (int i = 0; i < rounds; i++) {                                                \
      const word t1 = v[7] + S1(v[4]) + ((v[4] & v[5]) ^ (~v[4] & v[6])) +            \
                      (word)(K[i] >> shift) + w[i];                                   \
      const word t2 = S0(v[0]) + ((v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]));     \
      for (int j = 7; j > 0; j--) v[j] = v[j - 1];                                    \
      v[4] += t1;                                                                     \
      v[0] = t1 + t2;                                                                 \
    }                                                                                 \
    for (int i = 0; i < 8; i++) h[i] = (word)(IV[i] >> shift) + v[i];                 \
  }
SHA_ONE_BLOCK(sha256, uint32_t, 64, 32, slop_sha256sum0, slop_sha256sum1, slop_sha256sig0,
              slop_sha256sig1)
SHA_ONE_BLOCK(sha512, uint64_t, 80, 0, slop_sha512sum0, slop_sha512sum1, slop_sha512sig0,
              slop_sha512sig1)

/* ---------------- published answers ---------------- */
static void check_aes(const aes_key *key, uint64_t want0, uint64_t want1) {
  static const uint64_t plain[2] = {0x7766554433221100, 0xffeeddccbbaa9988};
  uint64_t c[2], p[2];
  aes_encrypt(key, plain, c);
  SLOP_CHECK(c[0] == want0 && c[1] == want1);
  aes_decrypt(key, c, p);
  SLOP_CHECK(p[0] == plain[0] && p[1] == plain[1]);
}

static void published_answers(void) {
  /* FIPS 197 C.1 and C.3: key bytes 00 01 02 ..., text 00 11 22 ... */
  static const uint64_t key[4] = {0x0706050403020100, 0x0f0e0d0c0b0a0908,
                                  0x1716151413121110, 0x1f1e1d1c1b1a1918};
  aes_key k;
  aes128_expand(&k, key);
  check_aes(&k, 0x30047b6ad8e0c469, 0x5ac5b47080b7cdd8);
  aes256_expand(&k, key);
  check_aes(&k, 0xbf456751cab7a28e, 0x8960494b9049fcea);
  slop_printf("AES-128 and AES-256, both ways: FIPS 197 answers ok\n");

  /* FIPS 180-4: "abc", padded; the last word is the length in bits. */
  static const uint32_t m256[16] = {0x61626380, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 24};
  static const uint64_t m512[16] = {0x6162638000000000, 0, 0, 0, 0, 0, 0, 0,
                                    0, 0, 0, 0, 0, 0, 0, 24};
  static const uint32_t want256[8] = {0xba7816bf, 0x8f01cfea, 0x414140de, 0x5dae2223,
                                      0xb00361a3, 0x96177a9c, 0xb410ff61, 0xf20015ad};
  static const uint64_t want512[8] = {
      0xddaf35a193617aba, 0xcc417349ae204131, 0x12e6fa4e89a97ea2, 0x0a9eeee64b55d39a,
      0x2192992a274fc1a8, 0x36ba3c23a3feebbd, 0x454d4423643ce80e, 0x2a9ac94fa54ca49f};
  uint32_t h256[8];
  uint64_t h512[8];
  sha256(m256, h256);
  sha512(m512, h512);
  for (int i = 0; i < 8; i++) SLOP_CHECK(h256[i] == want256[i] && h512[i] == want512[i]);
  slop_printf("SHA-256 and SHA-512: FIPS 180-4 answers ok\n");

  /* Gueron and Kounaves, "Intel Carry-Less Multiplication Instruction and
   * its Usage for Computing the GCM Mode", the four PCLMULQDQ examples. */
  static const uint64_t mul[4][4] = {
      {0x63746f725d53475d, 0x5b477565726f6e5d, 0x1d4d84c85c3440c0, 0x929633d5d36f0451},
      {0x63746f725d53475d, 0x4869285368617929, 0x1bd17c8d556ab5a1, 0x7fa540ac2a281315},
      {0x7b5b546573745665, 0x5b477565726f6e5d, 0x1a2bf6db3a30862f, 0xbabf262df4b7d5c9},
      {0x7b5b546573745665, 0x4869285368617929, 0x1d1e1f2c592e7c45, 0xd66ee03e410fd4ed}};
  for (int i = 0; i < 4; i++) {
    const uint64_t a = mul[i][0], b = mul[i][1], hi = mul[i][2], lo = mul[i][3];
    SLOP_CHECK(slop_clmul(a, b) == lo && slop_clmulh(a, b) == hi);
    SLOP_CHECK(slop_clmulr(a, b) == (hi << 1 | lo >> 63));
  }
  /* The S-box of PRESENT (CHES 2007): 0 1 2 ... f becomes c 5 6 ... 2. */
  SLOP_CHECK(slop_xperm4(0x21748fe3da09b65c, 0x0123456789abcdef) == 0xc56b90ad3ef84712);
  /* No published examples from here on. xperm8: bytes in reverse order, and
   * indices above 7 give 0. brev8: 0x01 becomes 0x80, 0x23 becomes 0xc4 ... */
  SLOP_CHECK(slop_xperm8(0x1122334455667788, 0x0001020304050607) == 0x8877665544332211);
  SLOP_CHECK(slop_xperm8(0x1122334455667788, 0x0708ff8006104001) == 0x1100000022000077);
  SLOP_CHECK(slop_brev8(0x0123456789abcdef) == 0x80c4a2e691d5b3f7);
  slop_printf("Carry-less multiply, bit reversal and lookups: known answers ok\n");
}

/* ---------------- the same in plain C ---------------- */
static uint8_t sbox[256], inv_sbox[256];

/* FIPS 197 5.1.1: the inverse in GF(2^8), then a bit matrix and 0x63. p runs
 * through all powers of 3 and q through their inverses. */
static void make_sbox(void) {
  unsigned p = 1, q = 1;
  do {
    p = (p ^ p << 1 ^ (p >> 7) * 0x11b) & 0xff;
    q ^= q << 1;
    q ^= q << 2;
    q = (q ^ q << 4) & 0xff;
    q ^= (q >> 7) * 9;
    const unsigned x = q ^ q << 1 ^ q << 2 ^ q << 3 ^ q << 4;
    sbox[p] = (uint8_t)(x ^ x >> 8 ^ 0x63);
  } while (p != 1);
  sbox[0] = 0x63;
  for (int i = 0; i < 256; i++) inv_sbox[sbox[i]] = (uint8_t)i;
}

static uint32_t ror32(uint32_t x, int n) { return x >> n | x << (32 - n); }
static uint64_t ror64(uint64_t x, int n) { return x >> n | x << (64 - n); }

/* Eight products in GF(2^8) with 2. */
static uint64_t twice(uint64_t x) {
  return (x & 0x7f7f7f7f7f7f7f7f) << 1 ^ (x >> 7 & 0x0101010101010101) * 0x1b;
}
/* Both columns moved up by n rows. */
static uint64_t up(uint64_t x, int n) {
  return (uint64_t)ror32((uint32_t)(x >> 32), 8 * n) << 32 | ror32((uint32_t)x, 8 * n);
}
/* MixColumns has the factors 2 3 1 1, its inverse 14 11 13 9. */
static uint64_t mix_columns(uint64_t x, int decrypt) {
  const uint64_t x2 = twice(x), x4 = twice(x2), x8 = twice(x4);
  if (decrypt)
    return (x8 ^ x4 ^ x2) ^ up(x8 ^ x2 ^ x, 1) ^ up(x8 ^ x4 ^ x, 2) ^ up(x8 ^ x, 3);
  return x2 ^ up(x2 ^ x, 1) ^ up(x, 2) ^ up(x, 3);
}
/* ShiftRows and SubBytes, or their inverses: columns 0 and 1 of the result. */
static uint64_t shift_sub(uint64_t a, uint64_t b, int decrypt) {
  const uint64_t state[2] = {a, b};
  uint64_t out = 0;
  for (int i = 0; i < 8; i++) {
    const int row = i & 3, col = ((i >> 2) + (decrypt ? 4 - row : row)) & 3;
    const uint8_t s = (uint8_t)(state[col >> 1] >> 8 * (4 * (col & 1) + row));
    out |= (uint64_t)(decrypt ? inv_sbox : sbox)[s] << 8 * i;
  }
  return out;
}
static uint64_t key_word(uint64_t key, unsigned round) {
  static const uint8_t rcon[10] = {1, 2, 4, 8, 16, 32, 64, 128, 0x1b, 0x36};
  uint32_t w = 0;
  for (int i = 0; i < 4; i++) w |= (uint32_t)sbox[key >> (32 + 8 * i) & 0xff] << 8 * i;
  if (round < 10) w = (w >> 8 | w << 24) ^ rcon[round];
  return (uint64_t)w << 32 | w;
}

static void compare(uint64_t a, uint64_t b) {
  SLOP_CHECK(slop_aes64es(a, b) == shift_sub(a, b, 0));
  SLOP_CHECK(slop_aes64esm(a, b) == mix_columns(shift_sub(a, b, 0), 0));
  SLOP_CHECK(slop_aes64ds(a, b) == shift_sub(a, b, 1));
  SLOP_CHECK(slop_aes64dsm(a, b) == mix_columns(shift_sub(a, b, 1), 1));
  SLOP_CHECK(slop_aes64im(a) == mix_columns(a, 1));
  const uint32_t k = (uint32_t)(a >> 32 ^ b);
  SLOP_CHECK(slop_aes64ks2(a, b) == ((b ^ (uint64_t)k << 32) & ~0xffffffffull) + k);
#define CHECK_KS1I(round) SLOP_CHECK(slop_aes64ks1i(a, round) == key_word(a, round))
  CHECK_KS1I(0); CHECK_KS1I(1); CHECK_KS1I(2); CHECK_KS1I(3);
  CHECK_KS1I(4); CHECK_KS1I(5); CHECK_KS1I(6); CHECK_KS1I(7);
  CHECK_KS1I(8); CHECK_KS1I(9); CHECK_KS1I(10);

  const uint32_t x = (uint32_t)a;
  SLOP_CHECK(slop_sha256sig0(x) == (ror32(x, 7) ^ ror32(x, 18) ^ x >> 3));
  SLOP_CHECK(slop_sha256sig1(x) == (ror32(x, 17) ^ ror32(x, 19) ^ x >> 10));
  SLOP_CHECK(slop_sha256sum0(x) == (ror32(x, 2) ^ ror32(x, 13) ^ ror32(x, 22)));
  SLOP_CHECK(slop_sha256sum1(x) == (ror32(x, 6) ^ ror32(x, 11) ^ ror32(x, 25)));
  SLOP_CHECK(slop_sha512sig0(a) == (ror64(a, 1) ^ ror64(a, 8) ^ a >> 7));
  SLOP_CHECK(slop_sha512sig1(a) == (ror64(a, 19) ^ ror64(a, 61) ^ a >> 6));
  SLOP_CHECK(slop_sha512sum0(a) == (ror64(a, 28) ^ ror64(a, 34) ^ ror64(a, 39)));
  SLOP_CHECK(slop_sha512sum1(a) == (ror64(a, 14) ^ ror64(a, 18) ^ ror64(a, 41)));

  uint64_t lo = 0, hi = 0, reversed = 0, nibbles = 0, bytes = 0;
  for (int i = 0; i < 64; i++) {
    if (b >> i & 1) {
      lo ^= a << i;
      hi ^= a >> 1 >> (63 - i);
    }
    reversed |= (a >> i & 1) << (i ^ 7);
  }
  SLOP_CHECK(slop_clmul(a, b) == lo);
  SLOP_CHECK(slop_clmulh(a, b) == hi);
  SLOP_CHECK(slop_clmulr(a, b) == (hi << 1 | lo >> 63));
  SLOP_CHECK(slop_brev8(a) == reversed);
  for (int i = 0; i < 64; i += 4) nibbles |= (a >> 4 * (b >> i & 15) & 15) << i;
  for (int i = 0; i < 64; i += 8)
    if ((b >> i & 0xff) < 8) bytes |= (a >> 8 * (b >> i & 7) & 0xff) << i;
  SLOP_CHECK(slop_xperm4(a, b) == nibbles);
  SLOP_CHECK(slop_xperm8(a, b) == bytes);
}

static uint64_t next_random(void) { /* xorshift64* */
  static uint64_t s = 0x9e3779b97f4a7c15;
  s ^= s >> 12;
  s ^= s << 25;
  s ^= s >> 27;
  return s * 0x2545f4914f6cdd1d;
}

int main(void) {
  published_answers();

  static const uint64_t corner[8] = {0, 1, 0x7fffffff, 0x80000000, 0xffffffff,
                                     0x0706050403020100, 1ull << 63, ~0ull};
  const int randoms = 2000;
  make_sbox();
  for (int i = 0; i < 64; i++) compare(corner[i >> 3], corner[i & 7]);
  /* Random table and index bytes below 8 for xperm8, too. */
  for (int i = 0; i < randoms; i++) {
    const uint64_t r = next_random();
    compare(next_random(), i & 1 ? r : r & 0x0f0f0f0f0f0f0f0f);
  }
  slop_printf("All 21 functions equal plain C on %d pairs of values\n", 64 + randoms);
  return 0;
}
