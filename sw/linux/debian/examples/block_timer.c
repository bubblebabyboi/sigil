/* Times blocks with the core's hardware timer (slop_time.h) and checks it
 * against clock_gettime(CLOCK_MONOTONIC_RAW) over 10 ms to 1 s.
 *   ./block_timer        (needs an FPGA image with the timer registers) */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include "slop_time.h"

static int64_t raw_ns(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC_RAW, &t);
  return t.tv_sec * 1000000000ll + t.tv_nsec;
}

static char a[65536], b[65536];

int main(void) {
  int bad = 0;
  printf("core clock: %llu Hz\n", (unsigned long long)slop_time_hz());
  SLOP_TIME_BLOCK("empty") {}
  SLOP_TIME_BLOCK("first touch of 64 KiB (page faults)") { memset(a, 1, sizeof a); }
  SLOP_TIME_REPEAT("memcpy 64 KiB", 20) { memcpy(b, a, sizeof b); }

  for (int64_t want = 10000000; want <= 1000000000; want *= 10) {
    slop_timer_t t = slop_timer_start();
    const int64_t n0 = raw_ns();
    while (raw_ns() - n0 < want) {
    }
    const int64_t n1 = raw_ns();
    const slop_time_t r = slop_timer_stop(t);
    const int64_t diff = (int64_t)r.ns - (n1 - n0);
    /* The timer also covers half of each clock_gettime call and whatever
     * interrupt hits between the pairs of reads. */
    const int ok = diff >= 0 && diff < 200000;
    printf("%lld ns by clock_gettime, timer says %+lld ns, %u interrupts: %s\n",
           (long long)(n1 - n0), (long long)diff, (unsigned)r.interrupts, ok ? "ok" : "BAD");
    bad |= !ok;
  }
  puts(bad ? "BLOCK_TIMER_FAIL" : "BLOCK_TIMER_OK");
  return bad;
}
