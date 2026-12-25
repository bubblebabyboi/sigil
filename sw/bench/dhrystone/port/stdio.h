/* Slopcore port of Dhrystone 2.1 (README.md). dhry.h includes <stdio.h>
 * "for strcpy, strcmp" (and dhry_1.c prints with printf); the SDK has
 * no stdio, so this header (found first via -Iport) maps printf onto
 * the SDK console and declares the port glue in slop_port.c. */
#ifndef SLOP_DHRY_STDIO_H
#define SLOP_DHRY_STDIO_H

#include "slop.h" /* slop_printf, strcmp, slop_perf_begin/end */

#define printf slop_printf

char *strcpy(char *dst, const char *src);

/* Region delta from slop_perf_end() (mcycle/minstret). */
extern slop_perf_t slop_dhry_perf;
/* Checks every final value dhry_1.c prints against its "should be"
 * value, prints the result line and passes or fails the test. */
__attribute__((noreturn)) void slop_dhry_finish(int int_1_loc, int int_2_loc,
                                                 int int_3_loc, int enum_loc,
                                                 const char *str_1_loc,
                                                 const char *str_2_loc,
                                                 int number_of_runs);
#endif
