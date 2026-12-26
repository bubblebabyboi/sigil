/* Counts branches, wrong guesses and cache misses of this program with
 * the core's event counters, through Linux perf events, and checks the
 * counts that are known. (The perf tool uses the same interface.)
 *   ./perf_events        (needs an FPGA image with event counters) */
#include <linux/perf_event.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

/* Event numbers of the core: docs/CSRS.md, mhpmevent. */
static const struct {
  const char *name;
  uint32_t type;
  uint64_t config;
} kEvents[] = {
    {"cycles", PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES},
    {"instructions", PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS},
    {"branches", PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_INSTRUCTIONS},
    {"branch-misses", PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES},
    {"cache-misses", PERF_TYPE_HARDWARE, PERF_COUNT_HW_CACHE_MISSES},
    {"raw 5: loads", PERF_TYPE_RAW, 5},
    {"raw 22: data TLB misses", PERF_TYPE_RAW, 22},
};
enum { N = sizeof kEvents / sizeof kEvents[0], LOOPS = 1000000, LINES = 65536 };

static char g_data[LINES * 64];

static void work(void) {
  uint64_t n = LOOPS;
  __asm__ volatile("1: addi %0, %0, -1\n bnez %0, 1b" : "+r"(n));
  for (int i = 0; i < LINES; i++) (void)*(volatile char *)&g_data[i * 64];
}

int main(void) {
  int fd[N], bad = 0;
  uint64_t v[N];
  memset(g_data, 1, sizeof g_data); /* page faults happen here */
  for (int i = 0; i < N; i++) {
    struct perf_event_attr a;
    memset(&a, 0, sizeof a);
    a.size = sizeof a;
    a.type = kEvents[i].type;
    a.config = kEvents[i].config;
    a.disabled = 1;
    fd[i] = (int)syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
    if (fd[i] < 0) {
      perror(kEvents[i].name);
      bad = 1;
    }
  }
  for (int i = 0; i < N; i++) ioctl(fd[i], PERF_EVENT_IOC_ENABLE, 0);
  work();
  for (int i = 0; i < N; i++) ioctl(fd[i], PERF_EVENT_IOC_DISABLE, 0);
  for (int i = 0; i < N; i++) {
    if (fd[i] < 0 || read(fd[i], &v[i], sizeof v[i]) != sizeof v[i]) v[i] = 0, bad = 1;
    printf("%14llu  %s\n", (unsigned long long)v[i], kEvents[i].name);
  }
  /* The kernel's own work (timer interrupts, the ioctls) comes on top. */
  const uint64_t branches = LOOPS + LINES;
  bad |= v[2] < branches || v[2] > branches + branches / 5;
  bad |= v[4] < LINES || v[4] > LINES + LINES / 5;
  bad |= v[3] > v[2] / 10;
  puts(bad ? "PERF_EVENTS_FAIL" : "PERF_EVENTS_OK");
  return bad;
}
