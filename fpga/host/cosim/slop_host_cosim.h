// XSIM co-simulation hooks for slop_host.c (issue #54): compiled into
// the HDK testbench by fpga/cl_slop/verif (test_slop_host_cosim),
// with SV_TEST defined by the HDK XSIM flow.
#ifndef SLOP_HOST_COSIM_H_
#define SLOP_HOST_COSIM_H_
#include <stdint.h>
double slop_cosim_now_s(void);          // simulation time in seconds
void slop_cosim_usleep(unsigned us);    // advance simulation time
void slop_cosim_exit(int code);         // unwinds to the cosim driver
#define now_s slop_cosim_now_s
#define slop_usleep slop_cosim_usleep
#define slop_exit slop_cosim_exit
#endif
