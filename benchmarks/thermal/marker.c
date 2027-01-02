// SPDX-License-Identifier: GPL-2.0-or-later
// Independent wall-clock probes of userspace math and guest system calls.
#include <inttypes.h>
#include <stdio.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>

static int64_t micros(clockid_t clock) {
    struct timespec t;
    clock_gettime(clock, &t);
    return (int64_t)t.tv_sec*1000000+t.tv_nsec/1000;
}
int main(void) {
    uint64_t x=1;
    int64_t start=micros(CLOCK_REALTIME), t=micros(CLOCK_MONOTONIC);
    for(int i=0;i<2000000;i++) x=x*6364136223846793005ull+(x>>13)+1;
    int64_t math=micros(CLOCK_MONOTONIC);
    for(int i=0;i<1000;i++) syscall(SYS_getpid);
    int64_t system=micros(CLOCK_MONOTONIC);
    printf("%" PRId64 " %" PRId64 " %" PRId64 " %" PRIu64 "\n",start,math-t,system-math,x);
}
