/* event_counters: what the hardware does while a block of C code runs.
 *
 * Counts branches, wrong guesses and cache misses of three small
 * programs, and checks counts that are known in advance:
 *   - a loop of n iterations has n branches
 *   - reading n new cache lines misses n times, and not at all again
 * Returning 0 from main prints "SLOP TEST PASS event_counters". */
#include "slop.h"
#include "slop_events.h"

static const uint8_t kEvents[] = {
    SLOP_MHPMEVENT_EVENT_BRANCH,     SLOP_MHPMEVENT_EVENT_BRANCHMISS,
    SLOP_MHPMEVENT_EVENT_LOAD,       SLOP_MHPMEVENT_EVENT_DCACHEMISS,
    SLOP_MHPMEVENT_EVENT_ICACHEMISS, SLOP_MHPMEVENT_EVENT_FETCHWAIT,
    SLOP_MHPMEVENT_EVENT_MEMWAIT,    SLOP_MHPMEVENT_EVENT_LOADUSEWAIT,
};
static const char *const kNames[] = {"branches",      "wrong guesses", "loads",       "D$ misses",
                                     "I$ misses",     "fetch wait",    "memory wait", "load-use wait"};
#define N ((int)(sizeof kEvents))

static void show(const char *what, const slop_events_t *e) {
  slop_printf("%s\n", what);
  for (int i = 0; i < N; i++) slop_printf("  %s: %lu\n", kNames[i], (unsigned long)e->count[i]);
}

#define LINES 64
/* Not all zero: the startup code clears .bss, which would cache it. */
static uint64_t g_data[LINES * 8] __attribute__((aligned(64))) = {1};

__attribute__((noinline)) static uint64_t read_lines(void) {
  uint64_t s = 0;
  for (int i = 0; i < LINES; i++) s += *(volatile uint64_t *)&g_data[i * 8];
  return s;
}

__attribute__((noinline)) static void sort(uint64_t *p, int n) {
  for (int i = 1; i < n; i++) {
    const uint64_t x = p[i];
    int k = i;
    while (k > 0 && p[k - 1] > x) {
      p[k] = p[k - 1];
      k--;
    }
    p[k] = x;
  }
}

int main(void) {
  slop_events_t e;

  slop_events_start(&e, kEvents, N);
  __asm__ volatile("li t0, 1000\n1: addi t0, t0, -1\n bnez t0, 1b" ::: "t0");
  slop_events_stop(&e);
  show("empty loop, 1000 times", &e);
  SLOP_CHECK(e.count[0] == 1000 && e.count[2] == 0 && e.count[3] == 0);

  slop_events_start(&e, kEvents, N);
  (void)read_lines();
  slop_events_stop(&e);
  show("64 new cache lines", &e);
  SLOP_CHECK(e.count[2] >= LINES && e.count[3] >= LINES && e.count[3] <= LINES + 2);
  slop_events_start(&e, kEvents, N);
  (void)read_lines();
  slop_events_stop(&e);
  SLOP_CHECK(e.count[3] == 0);

  uint64_t x = 1;
  for (int i = 0; i < 200; i++) {
    x = x * 6364136223846793005UL + 1442695040888963407UL;
    g_data[i] = x >> 33;
  }
  slop_events_start(&e, kEvents, N);
  sort(g_data, 200);
  slop_events_stop(&e);
  show("sorting 200 random numbers", &e);
  for (int i = 1; i < 200; i++) SLOP_CHECK(g_data[i - 1] <= g_data[i]);
  return 0;
}
