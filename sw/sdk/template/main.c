/* Starting point for a Slopcore bare-metal program (docs/PROGRAMMING.md).
 * Runs in M-mode at 0x8000_0000 with the FPU and vector unit enabled.
 * Return 0 from main() to print "SLOP TEST PASS <name>"; any other
 * value, a failed SLOP_CHECK() or an unexpected trap prints
 * "SLOP TEST FAIL <name>: ..." instead. */
#include "slop.h"

int main(void) {
  slop_perf_t start = slop_perf_now();

  volatile uint64_t n = 100; /* volatile: GCC would fold the loop */
  uint64_t sum = 0;
  for (uint64_t i = 1; i <= n; i++) sum += i;

  slop_perf_t t = slop_perf_since(start);
  slop_printf("sum(1..100) = %lu in %lu cycles, %lu instructions\n",
               (unsigned long)sum, (unsigned long)t.cycles,
               (unsigned long)t.instret);
  SLOP_CHECK(sum == 5050);
  return 0;
}
