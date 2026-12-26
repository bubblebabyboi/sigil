// Named configurations of both models and their options.
#ifndef SLOP_CORE_MODEL_CONFIG_H_
#define SLOP_CORE_MODEL_CONFIG_H_

#include <map>
#include <string>
#include <vector>

#include "model.h"

struct Config {
  std::string label;
  bool ooo = false;
  InOrderConfig in;
  OooConfig out;
};

struct Preset {
  const char* name;
  const char* what;
  bool ooo;
  const char* options;
};

struct Option {
  int* value;
  int least;
};

extern const std::vector<Preset> kPresets;

[[noreturn]] void Fail(const std::string& why);
std::vector<std::string> Split(const std::string& s, char at);
std::map<std::string, Option> Options(Config* c);  // all but pred
void Set(Config* c, const std::string& key, const std::string& value);
Config FromPreset(const std::string& name);
Result Run(const Trace& t, const Config& c);

// Prints what fails and the cycles of every preset; returns the number of
// failures.
int Check(const std::vector<Trace>& traces);

#endif  // SLOP_CORE_MODEL_CONFIG_H_
