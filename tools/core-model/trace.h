// Instruction traces for the core model (docs/CORE_MODEL.md).
#ifndef SLOP_CORE_MODEL_TRACE_H_
#define SLOP_CORE_MODEL_TRACE_H_

#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

// What an instruction needs from the pipeline.
enum Class : uint8_t {
  kAlu,     // plain ALU: may go to the second lane of today's core
  kBext,    // bit manipulation, Zicond, scalar crypto
  kMul,     // MUL, MULW
  kMulh,    // high half
  kDiv,
  kLoad,    // integer and FP
  kStore,
  kBranch,
  kJal,
  kJalr,
  kAmo,     // AMO, LR, SC
  kFp,      // FPU operation
  kCsr,
  kSystem,  // xRET, SFENCE, FENCE.I: the pipeline restarts behind it
  kFence,   // FENCE, WFI, ECALL and other instructions that only wait
  kVector,  // out of scope: replayed with the time the RTL took
  kClasses
};

// One record of a trace file, as `core-model pack` writes it.
struct Record {
  uint64_t pc;
  uint64_t aux;   // memory access: address. DIV: cycles in EX. CSR: rs1's value
  uint32_t insn;  // 16-bit instructions as they are in memory
  uint32_t info;  // [23:0] cycles since the previous record retired in the RTL
                  // [25:24] privilege  [26] a trap was taken before it
};

struct Inst {
  uint64_t pc, next;  // next: address of the instruction that ran after it
  uint64_t aux;
  uint64_t rtl;       // cycle it retired in, RTL
  uint32_t insn;
  uint8_t cls, len, size, priv;
  uint8_t rd, rs1, rs2, rs3;  // x1-x31: 1-31, f0-f31: 32-63, 0: none
  bool taken;                 // next is not the following address
  bool call, ret;             // pushes / pops the return stack
  bool trap;                  // a trap was taken before it
  bool io;                    // access outside cacheable memory
  bool covered;               // load: `store` wrote all of its bytes
  uint32_t store;             // load: how many instructions ago the last store
                              // to one of its bytes was, 0: none near
};

// A measured part of a trace: records [first, last).
struct Region {
  std::string name;
  size_t first, last;
};

struct Trace {
  std::string name;
  std::vector<Inst> insts;
  std::vector<Region> regions;  // between slop_perf_begin and _end
  bool marked = false;          // false: no such marks, one region
};

Inst Decode(uint64_t pc, uint32_t insn);
int64_t ImmOf(uint32_t insn);       // offset of a load or store
int64_t BranchOffset(uint32_t insn);
int DivCycles(uint32_t insn, uint64_t a, uint64_t b);

// Simulator text (+slop_trace) on `in` to a trace file on `out`: skips
// `skip` instructions, then keeps `count` (0: all). `names` are those of
// the regions, separated by spaces, and go into the first line of the file.
// Returns false on a trace whose store addresses disagree with the decoder.
bool Pack(FILE* in, FILE* out, const std::string& names, uint64_t skip, uint64_t count);

// Reads a trace file (.gz through gzip). Without perf markers there is one
// region, which starts after a quarter of the trace.
Trace LoadTrace(const std::string& path);
void SaveTrace(const Trace& t, size_t first, size_t count, FILE* out);
// Fills in what an instruction needs to know about the ones around it.
void Link(Trace* t);

#endif  // SLOP_CORE_MODEL_TRACE_H_
