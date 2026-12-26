#include <cstdlib>
#include <cstring>
#include "model.h"
int main(int argc, char** argv) {
  if (argc > 1 && !std::strcmp(argv[1], "pack")) return Pack(stdin, stdout, argc > 2 ? atoll(argv[2]) : 0, argc > 3 ? atoll(argv[3]) : 0) ? 0 : 1;
  Trace t = LoadTrace(argv[1], 0);
  InOrderConfig c;
  Result r = RunInOrder(t, c);
  for (size_t i = 0; i < r.cycles.size(); i++) std::printf("%s region %d: %llu instructions, RTL %llu model %llu  %+.3f%%  wrong %llu imiss %llu dmiss %llu\n", t.name.c_str(), t.regions[i].id, r.insts[i], r.rtl[i], r.cycles[i], 100.0 * r.cycles[i] / r.rtl[i] - 100, r.wrong, r.imiss, r.dmiss);
  if (argc > 2) { // first divergences
    long long prev = 0; int shown = 0; size_t from = t.regions[0].first;
    for (size_t i = from + 1; i < t.insts.size() && shown < atoi(argv[2]); i++) {
      long long d = (long long)(r.retire[i] - r.retire[from]) - (long long)(t.insts[i].rtl - t.insts[from].rtl);
      if (d != prev) { std::printf("%zu pc %llx insn %x cls %d: RTL +%llu model +%llu (drift %lld)\n", i, t.insts[i].pc, t.insts[i].insn, t.insts[i].cls, t.insts[i].rtl - t.insts[i-1].rtl, r.retire[i] - r.retire[i-1], d); prev = d; shown++; }
    }
  }
}
