#include <cstdlib>
#include <cstring>
#include "trace.h"
int main(int argc, char** argv) {
  if (argc > 1 && !std::strcmp(argv[1], "pack")) return Pack(stdin, stdout, argc > 2 ? atoll(argv[2]) : 0, argc > 3 ? atoll(argv[3]) : 0) ? 0 : 1;
  Trace t = LoadTrace(argv[1], 0);
  for (auto& r : t.regions) std::printf("%s region %d: %zu instructions, %llu cycles\n", t.name.c_str(), r.id, r.last - r.first, (unsigned long long)(t.insts[r.last].rtl - t.insts[r.first].rtl));
  int n[kClasses] = {}; for (auto& x : t.insts) n[x.cls]++;
  for (int i = 0; i < kClasses; i++) std::printf("%d:%d ", i, n[i]);
  std::puts("");
}
