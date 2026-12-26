/* sha256chain: SHA-256 hash chain h_{i+1} = SHA-256(h_i), N hashes per
 * measured region (issue #10; harness: docs/PERFORMANCE.md).
 *
 * Regions (bench.json "regions"; every region does N hashes):
 *   0  plain C          one chain, scalar C
 *   1  Zknh             one chain, scalar C + sha256sum0/sum1/sig0/sig1
 *   2  RVV x16          16 independent chains, one per lane (multi-
 *                       buffer), N hashes in total: lane j does N/16
 *                       steps (+1 for j < N%16)
 * The chains start from the seed bench_seed(0) (bytes 0, 1, 2, ...);
 * RVV lane j from bench_seed(j). Before the regions every
 * implementation passes the FIPS 180-4 known answers
 * (sha256_kat.c); after each region its final chain values are checked
 * against Python hashlib (gen_kat.py, generated at build time for this
 * N). Any mismatch fails the test. */
#include "slop.h"
#include "sha256_bench.h"
#include SHA256CHAIN_KAT_H

#define N ((size_t)SHA256CHAIN_HASHES)
#if SHA256CHAIN_HASHES != KAT_CHAIN_HASHES
#error "known-answer header built for a different hash count"
#endif

static sha256x16_t st16;

static void seed_words(unsigned lane, uint32_t h[8]) {
  uint8_t s[32];
  bench_seed(lane, s, 32);
  sha256_bytes_to_words(s, h);
}

static void check_words(const uint32_t h[8], const uint8_t want[32], const char *what) {
  uint8_t d[32];
  sha256_words_to_bytes(h, d);
  bench_require(memcmp(d, want, 32) == 0, what);
}

static void result(const char *what, slop_perf_t t, uint64_t msg_bytes) {
  bench_print_rate(what, t.cycles, t.instret, N, "hash", N * msg_bytes);
}

int main(void) {
  uint32_t h[8];
  slop_perf_t t;

  bench_fips_kats();

  /* 0: plain C. */
  seed_words(0, h);
  slop_perf_begin_id(0);
  sha256_chain_c(h, N);
  t = slop_perf_end_id(0);
  check_words(h, kat_chain_sha256, "chain: plain C != hashlib");
  result("sha256 plain C", t, 32);

  /* 1: Zknh. */
  seed_words(0, h);
  slop_perf_begin_id(1);
  sha256_chain_zknh(h, N);
  t = slop_perf_end_id(1);
  check_words(h, kat_chain_sha256, "chain: Zknh != hashlib");
  result("sha256 Zknh", t, 32);

  /* 2: RVV, 16 chains. */
  for (unsigned j = 0; j < SHA256_LANES; j++) {
    seed_words(j, h);
    sha256x16_set_lane(st16, j, h);
  }
  slop_perf_begin_id(2);
  sha256x16_chain(st16, N / SHA256_LANES, SHA256_LANES);
  if (N % SHA256_LANES) sha256x16_chain(st16, 1, N % SHA256_LANES);
  t = slop_perf_end_id(2);
  for (unsigned j = 0; j < SHA256_LANES; j++) {
    sha256x16_lane(st16, j, h);
    check_words(h, kat_chain_lanes[j], "chain: RVV lane != hashlib");
  }
  result("sha256 RVV x16", t, 32);

  slop_printf("sha256 chain h_%lu = ", (unsigned long)N);
  slop_print_hex(kat_chain_sha256, 32);
  slop_printf("\nSHA256CHAIN CHECK OK hashes=%lu\n", (unsigned long)N);
  slop_pass();
}
