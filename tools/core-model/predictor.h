// Branch predictors of the core model (docs/CORE_MODEL.md).
#ifndef SLOP_CORE_MODEL_PREDICTOR_H_
#define SLOP_CORE_MODEL_PREDICTOR_H_

#include <cstdint>
#include <string>
#include <vector>

#include "trace.h"

struct PredictorConfig {
  // perfect, counters:N, gshare:N, tage:N (4 tagged tables of N, 6 to 128
  // branches of history) or tagebig:N (6 tables, 5 to 200).
  std::string direction = "counters:64";
  int indirect = 0;  // indirect jumps: 0 not predicted, 1 last target, 2 path history
  int returns = 4;   // return stack entries
};

struct TaggedEntry {
  int16_t tag = -1;
  int8_t counter = 0;  // -4..3, taken if >= 0
  uint8_t useful = 0;
};

struct Predictor {
  enum Kind { kPerfect, kCounters, kGshare, kTage } kind;
  int indirect;
  std::vector<int8_t> base;                       // two-bit counters, 0..3
  std::vector<std::vector<TaggedEntry>> tables;   // TAGE
  std::vector<int> lengths;                       // history bits of each table
  int8_t distrust = 0;                            // new entries guess worse than
                                                  // the next table if >= 0 (-8..7)
  std::vector<uint8_t> history;                   // newest last
  uint64_t recent = 0;                            // newest 64 outcomes (gshare)
  std::vector<uint64_t> stack;                    // return stack, circular
  size_t top = 0;
  struct Target { uint64_t pc = ~UINT64_C(0), to = 0; };
  std::vector<Target> last, near_path, far_path;  // indirect jumps
  uint64_t path = 0;                              // hash of recent indirect targets
};

// What a guess was based on; training needs the same entries later.
struct Guess {
  bool wrong = false;
  bool taken = false;
  int8_t provider = -1;
  bool provider_taken = false, other_taken = false;
  bool fresh = false;  // the entry has not been right often enough yet
  uint32_t base;      // index of the two-bit counter
  uint32_t index[6];  // and of the entries in the history tables
  int16_t tag[6];
};

Predictor MakePredictor(const PredictorConfig& cfg);
// Guesses x at fetch. Histories and the return stack continue with what
// really happened: a wrong path is flushed and they are restored.
Guess Predict(Predictor* p, const Inst& x);
// Whether fetch would leave the straight line at x now. Changes nothing.
bool LooksTaken(const Predictor& p, const Inst& x);
// Trains the direction tables, when the branch executes or retires.
void Train(Predictor* p, const Inst& x, const Guess& g);

#endif  // SLOP_CORE_MODEL_PREDICTOR_H_
