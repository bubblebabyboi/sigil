# Core model: how many cycles a program takes on today's core and on the
# planned out-of-order core. See docs/CORE_MODEL.md.

BUILD    ?= ../../build/core-model
CXX      ?= c++
CXXFLAGS ?= -O2
CXXFLAGS += -std=c++17 -Wall -Wextra

SRCS := main.cpp config.cpp check.cpp trace.cpp predictor.cpp inorder.cpp ooo.cpp

all: $(BUILD)/core-model

$(BUILD)/core-model: $(SRCS) config.h trace.h predictor.h cache.h model.h
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) $(SRCS) -o $@

# Seconds, no simulator. New numbers after a wanted change of the model:
# make check-accept.
check: $(BUILD)/core-model
	$(BUILD)/core-model check : tests/*.trc.gz > $(BUILD)/check.txt || { cat $(BUILD)/check.txt; false; }
	diff tests/expected.txt $(BUILD)/check.txt
	@tail -1 $(BUILD)/check.txt

check-accept: $(BUILD)/core-model
	$(BUILD)/core-model check : tests/*.trc.gz > tests/expected.txt

.PHONY: all check check-accept
