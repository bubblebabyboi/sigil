// The two core models: today's in-order core and the planned out-of-order
// one (docs/CORE_MODEL.md). Both replay a trace and count cycles.
#ifndef SLOP_CORE_MODEL_MODEL_H_
#define SLOP_CORE_MODEL_MODEL_H_

#include <cstdint>
#include <vector>

#include "cache.h"
#include "predictor.h"
#include "trace.h"

// Caches, TLB and memory, the same for both models.
struct MemoryConfig {
  int icache = 8, iways = 2;   // KiB
  int dcache = 16, dways = 4;
  int l2 = 0, l2ways = 8;      // KiB, 0: none
  int l2lat = 12;              // cycles to the first word from the L2
  int lat = 1;                 // cycles to the first word from memory
  int tlb = 32;                // entries, 0: every translation is free
};

struct InOrderConfig {
  PredictorConfig pred;
  MemoryConfig mem;
  int lanes = 2;
  int btb = 16;       // target buffer entries (they hold the code at the target)
  int queue = 2;      // instructions waiting in ID
  int front = 0;      // extra stages between fetch and ID
  int load = 2;       // cycles from a load to an instruction that uses it
  int mul = 2, mulh = 3;
  bool late = false;  // second ALU behind the memory stage, both lanes (#157)
};

struct Result {
  std::vector<uint64_t> cycles;  // per region of the trace
  std::vector<uint64_t> rtl;     // the same from the trace
  std::vector<uint64_t> insts;
  uint64_t wrong = 0, imiss = 0, dmiss = 0, walks = 0;  // inside the regions
  std::vector<uint64_t> retire;  // per instruction
};

Result RunInOrder(const Trace& t, const InOrderConfig& cfg);

// ---- shared by both models ----

constexpr int kLineShift = 6;
constexpr int kBeats = 8;  // 64-bit bus beats of a line

int FpCycles(const Inst& x);  // cycles in EX, docs/CORE.md
// Address space tag: user addresses of different processes are different
// memory. Kernel addresses (upper half) are shared.
inline uint64_t Tagged(uint64_t va, uint64_t asid) {
  return int64_t(va) < 0 ? va : va | asid << 40;
}
// Page of an address: the trace has no page sizes, so kernel text and the
// linear map count as 2 MiB pages, everything else as 4 KiB.
inline int PageShift(uint64_t va) { return va >= UINT64_C(0xffffffd600000000) ? 21 : 12; }

#endif  // SLOP_CORE_MODEL_MODEL_H_
