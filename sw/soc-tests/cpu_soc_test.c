/* SoC firmware check on the CPU alone: the work SSH and HTTPS need,
 * each against a published answer. Reports over the 16550 UART.
 *
 * Checks (stage number in the FAIL line):
 *   1  SHA-256("abc"), 448-bit message (FIPS 180-4), Zknh instructions
 *   2  AES-128 block (FIPS 197 C.1), Zkne/Zknd key schedule and rounds
 *   3  X25519 (RFC 7748 5.2, first vector): 64x64->128 multiplies
 * Reference code for tests, not reviewed for side channels.
 * Builds with crt.S + link.ld. */
#include <stdint.h>

#define UART ((volatile uint8_t *)0x10000000UL)

static void putc(char c) {
  while ((UART[5] & 0x20) == 0) {
  }
  UART[0] = (uint8_t)c;
}
static void puts(const char *s) {
  while (*s) putc(*s++);
}
static void putdec(uint64_t v) {
  char b[20];
  int n = 0;
  do b[n++] = (char)('0' + v % 10); while (v /= 10);
  while (n) putc(b[--n]);
}
static void fail(int stage) {
  puts("SOC CPU FAIL stage ");
  putdec((uint64_t)stage);
  puts("\r\n");
  for (;;) __asm__ volatile("wfi");
}
static uint64_t rdcycle(void) {
  uint64_t c;
  __asm__ volatile("csrr %0, mcycle" : "=r"(c));
  return c;
}
static void done(const char *what, uint64_t cycles) {
  puts(what);
  putdec(cycles);
  puts(" cycles\r\n");
}
static int same(const uint8_t *a, const uint8_t *b, int n) {
  int d = 0;
  for (int i = 0; i < n; i++) d |= a[i] ^ b[i];
  return d == 0;
}

/* link.ld starts .bss right after .data and crt.S clears it with `sd`:
 * keep .data 8-byte sized so .bss starts aligned. */
volatile uint64_t data_align __attribute__((section(".data"), aligned(8))) = 1;

/* ---- SHA-256 ---- */
static const uint32_t K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

#define UNARY(op)                                     \
  static inline uint32_t op(uint32_t x) {             \
    uint64_t r;                                       \
    __asm__(#op " %0, %1" : "=r"(r) : "r"((uint64_t)x)); \
    return (uint32_t)r;                               \
  }
UNARY(sha256sig0)
UNARY(sha256sig1)
UNARY(sha256sum0)
UNARY(sha256sum1)

static void sha256(const uint8_t *m, int len, uint8_t out[32]) { /* len <= 119 */
  uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                   0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  uint8_t p[128];
  int n = len < 56 ? 64 : 128;
  for (int i = 0; i < n; i++) p[i] = i < len ? m[i] : 0;
  p[len] = 0x80;
  p[n - 1] = (uint8_t)(len * 8);
  p[n - 2] = (uint8_t)((len * 8) >> 8);
  for (const uint8_t *b = p; b < p + n; b += 64) {
    uint32_t w[64], s[8];
    for (int i = 0; i < 16; i++)
      w[i] = ((uint32_t)b[4 * i] << 24) | ((uint32_t)b[4 * i + 1] << 16) |
             ((uint32_t)b[4 * i + 2] << 8) | b[4 * i + 3];
    for (int i = 16; i < 64; i++)
      w[i] = w[i - 16] + sha256sig0(w[i - 15]) + w[i - 7] + sha256sig1(w[i - 2]);
    for (int i = 0; i < 8; i++) s[i] = h[i];
    for (int i = 0; i < 64; i++) {
      uint32_t t1 = s[7] + sha256sum1(s[4]) + ((s[4] & s[5]) ^ (~s[4] & s[6])) + K[i] + w[i];
      uint32_t t2 = sha256sum0(s[0]) + ((s[0] & s[1]) ^ (s[0] & s[2]) ^ (s[1] & s[2]));
      for (int j = 7; j > 0; j--) s[j] = s[j - 1];
      s[4] += t1;
      s[0] = t1 + t2;
    }
    for (int i = 0; i < 8; i++) h[i] += s[i];
  }
  for (int i = 0; i < 32; i++) out[i] = (uint8_t)(h[i >> 2] >> (24 - 8 * (i & 3)));
}

/* ---- AES-128 (one block, encrypt) ---- */
#define BINARY(op)                                                  \
  static inline uint64_t op(uint64_t a, uint64_t b) {               \
    uint64_t r;                                                     \
    __asm__(#op " %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));          \
    return r;                                                       \
  }
BINARY(aes64ks2)
BINARY(aes64esm)
BINARY(aes64es)

static void aes128(const uint64_t key[2], const uint64_t in[2], uint64_t out[2]) {
  uint64_t k0 = key[0], k1 = key[1], a = in[0] ^ k0, b = in[1] ^ k1;
#define NEXT_KEY(i)                                                 \
  do {                                                              \
    uint64_t t;                                                     \
    __asm__("aes64ks1i %0, %1, " #i : "=r"(t) : "r"(k1));           \
    k0 = aes64ks2(t, k0);                                           \
    k1 = aes64ks2(k0, k1);                                          \
  } while (0)
#define ROUND(i)                                                    \
  do {                                                              \
    NEXT_KEY(i);                                                    \
    uint64_t x = aes64esm(a, b) ^ k0;                               \
    b = aes64esm(b, a) ^ k1;                                        \
    a = x;                                                          \
  } while (0)
  ROUND(0); ROUND(1); ROUND(2); ROUND(3); ROUND(4);
  ROUND(5); ROUND(6); ROUND(7); ROUND(8);
  NEXT_KEY(9);
  out[0] = aes64es(a, b) ^ k0;
  out[1] = aes64es(b, a) ^ k1;
}

/* ---- X25519: field elements as five 51-bit limbs ---- */
typedef uint64_t fe[5];
typedef unsigned __int128 u128;
#define M51 ((1ull << 51) - 1)

static void fe_carry(fe r, u128 t0, u128 t1, u128 t2, u128 t3, u128 t4) {
  t1 += (uint64_t)(t0 >> 51);
  t2 += (uint64_t)(t1 >> 51);
  t3 += (uint64_t)(t2 >> 51);
  t4 += (uint64_t)(t3 >> 51);
  uint64_t c = ((uint64_t)t0 & M51) + 19 * (uint64_t)(t4 >> 51);
  r[0] = c & M51;
  r[1] = ((uint64_t)t1 & M51) + (c >> 51);
  r[2] = (uint64_t)t2 & M51;
  r[3] = (uint64_t)t3 & M51;
  r[4] = (uint64_t)t4 & M51;
}
static void fe_mul(fe r, const fe a, const fe b) {
  uint64_t b1 = 19 * b[1], b2 = 19 * b[2], b3 = 19 * b[3], b4 = 19 * b[4];
#define M(x, y) ((u128)(x) * (y))
  fe_carry(r,
           M(a[0], b[0]) + M(a[1], b4) + M(a[2], b3) + M(a[3], b2) + M(a[4], b1),
           M(a[0], b[1]) + M(a[1], b[0]) + M(a[2], b4) + M(a[3], b3) + M(a[4], b2),
           M(a[0], b[2]) + M(a[1], b[1]) + M(a[2], b[0]) + M(a[3], b4) + M(a[4], b3),
           M(a[0], b[3]) + M(a[1], b[2]) + M(a[2], b[1]) + M(a[3], b[0]) + M(a[4], b4),
           M(a[0], b[4]) + M(a[1], b[3]) + M(a[2], b[2]) + M(a[3], b[1]) + M(a[4], b[0]));
}
static void fe_small(fe r, const fe a, uint64_t s) {
  fe_carry(r, M(a[0], s), M(a[1], s), M(a[2], s), M(a[3], s), M(a[4], s));
}
static void fe_add(fe r, const fe a, const fe b) {
  for (int i = 0; i < 5; i++) r[i] = a[i] + b[i];
}
static void fe_sub(fe r, const fe a, const fe b) { /* + 4p keeps limbs positive */
  for (int i = 0; i < 5; i++) r[i] = a[i] + 4 * (M51 - (i ? 0 : 18)) - b[i];
}
static void fe_swap(fe a, fe b, uint64_t bit) {
  for (int i = 0; i < 5; i++) {
    uint64_t t = (0 - bit) & (a[i] ^ b[i]);
    a[i] ^= t;
    b[i] ^= t;
  }
}
static void fe_copy(fe r, const fe a) {
  for (int i = 0; i < 5; i++) r[i] = a[i];
}
static uint64_t load64(const uint8_t *p) {
  uint64_t v = 0;
  for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
  return v;
}

static void x25519(uint8_t out[32], const uint8_t k[32], const uint8_t u[32]) {
  uint8_t e[32];
  for (int i = 0; i < 32; i++) e[i] = k[i];
  e[0] &= 248;
  e[31] = (uint8_t)((e[31] & 127) | 64);
  uint64_t u0 = load64(u), u1 = load64(u + 8), u2 = load64(u + 16), u3 = load64(u + 24);
  fe x1 = {u0 & M51, ((u0 >> 51) | (u1 << 13)) & M51, ((u1 >> 38) | (u2 << 26)) & M51,
           ((u2 >> 25) | (u3 << 39)) & M51, (u3 >> 12) & M51};
  fe x2 = {1}, z2 = {0}, x3, z3 = {1};
  fe a, aa, b, bb, d, c, da, cb, t;
  uint64_t swap = 0;
  fe_copy(x3, x1);
  for (int i = 254; i >= 0; i--) {
    uint64_t bit = (e[i >> 3] >> (i & 7)) & 1;
    fe_swap(x2, x3, swap ^ bit);
    fe_swap(z2, z3, swap ^ bit);
    swap = bit;
    fe_add(a, x2, z2);
    fe_mul(aa, a, a);
    fe_sub(b, x2, z2);
    fe_mul(bb, b, b);
    fe_add(c, x3, z3);
    fe_sub(d, x3, z3);
    fe_mul(da, d, a);
    fe_mul(cb, c, b);
    fe_add(t, da, cb);
    fe_mul(x3, t, t);
    fe_sub(t, da, cb);
    fe_mul(t, t, t);
    fe_mul(z3, x1, t);
    fe_mul(x2, aa, bb);
    fe_sub(t, aa, bb);
    fe_small(d, t, 121665);
    fe_add(d, aa, d);
    fe_mul(z2, t, d);
  }
  fe_swap(x2, x3, swap);
  fe_swap(z2, z3, swap);
  /* 1/z2 = z2^(p-2), p-2 = 2^255-21: all ones except bits 2 and 4. */
  fe_copy(t, z2);
  for (int i = 253; i >= 0; i--) {
    fe_mul(t, t, t);
    if (i != 2 && i != 4) fe_mul(t, t, z2);
  }
  fe_mul(x2, x2, t);
  /* Canonical form: carry, then subtract p if x2 >= p. */
  fe_small(x2, x2, 1);
  fe_small(x2, x2, 1);
  uint64_t q = (x2[0] + 19) >> 51;
  for (int i = 1; i < 5; i++) q = (x2[i] + q) >> 51;
  x2[0] += 19 * q;
  for (int i = 0; i < 4; i++) {
    x2[i + 1] += x2[i] >> 51;
    x2[i] &= M51;
  }
  x2[4] &= M51;
  uint64_t w[4] = {x2[0] | (x2[1] << 51), (x2[1] >> 13) | (x2[2] << 38),
                   (x2[2] >> 26) | (x2[3] << 25), (x2[3] >> 39) | (x2[4] << 12)};
  for (int i = 0; i < 32; i++) out[i] = (uint8_t)(w[i >> 3] >> (8 * (i & 7)));
}

static const uint8_t kAbc[32] = {
    0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40,
    0xde, 0x5d, 0xae, 0x22, 0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17,
    0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad};
static const uint8_t k448[32] = {
    0x24, 0x8d, 0x6a, 0x61, 0xd2, 0x06, 0x38, 0xb8, 0xe5, 0xc0, 0x26,
    0x93, 0x0c, 0x3e, 0x60, 0x39, 0xa3, 0x3c, 0xe4, 0x59, 0x64, 0xff,
    0x21, 0x67, 0xf6, 0xec, 0xed, 0xd4, 0x19, 0xdb, 0x06, 0xc1};
static const uint8_t kScalar[32] = {
    0xa5, 0x46, 0xe3, 0x6b, 0xf0, 0x52, 0x7c, 0x9d, 0x3b, 0x16, 0x15,
    0x4b, 0x82, 0x46, 0x5e, 0xdd, 0x62, 0x14, 0x4c, 0x0a, 0xc1, 0xfc,
    0x5a, 0x18, 0x50, 0x6a, 0x22, 0x44, 0xba, 0x44, 0x9a, 0xc4};
static const uint8_t kPoint[32] = {
    0xe6, 0xdb, 0x68, 0x67, 0x58, 0x30, 0x30, 0xdb, 0x35, 0x94, 0xc1,
    0xa4, 0x24, 0xb1, 0x5f, 0x7c, 0x72, 0x66, 0x24, 0xec, 0x26, 0xb3,
    0x35, 0x3b, 0x10, 0xa9, 0x03, 0xa6, 0xd0, 0xab, 0x1c, 0x4c};
static const uint8_t kShared[32] = {
    0xc3, 0xda, 0x55, 0x37, 0x9d, 0xe9, 0xc6, 0x90, 0x8e, 0x94, 0xea,
    0x4d, 0xf2, 0x8d, 0x08, 0x4f, 0x32, 0xec, 0xcf, 0x03, 0x49, 0x1c,
    0x71, 0xf7, 0x54, 0xb4, 0x07, 0x55, 0x77, 0xa2, 0x85, 0x52};

int main(void) {
  uint8_t d[32];
  uint64_t t;
  puts("SOC CPU START\r\n");

  sha256((const uint8_t *)"abc", 3, d);
  if (!same(d, kAbc, 32)) fail(1);
  t = rdcycle();
  sha256((const uint8_t *)"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 56, d);
  t = rdcycle() - t;
  if (!same(d, k448, 32)) fail(1);
  done("SHA-256, two blocks: ", t);

  static const uint64_t key[2] = {0x0706050403020100ull, 0x0f0e0d0c0b0a0908ull};
  static const uint64_t pt[2] = {0x7766554433221100ull, 0xffeeddccbbaa9988ull};
  uint64_t ct[2];
  t = rdcycle();
  aes128(key, pt, ct);
  t = rdcycle() - t;
  if (ct[0] != 0x30047b6ad8e0c469ull || ct[1] != 0x5ac5b47080b7cdd8ull) fail(2);
  done("AES-128, key schedule and one block: ", t);

  t = rdcycle();
  x25519(d, kScalar, kPoint);
  t = rdcycle() - t;
  if (!same(d, kShared, 32)) fail(3);
  done("X25519 key exchange: ", t);

  puts("SOC CPU PASS\r\n");
  return 0;
}
