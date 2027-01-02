// SPDX-License-Identifier: GPL-2.0-or-later
// Loopback only. One complete, byte-checked HTTP exchange per connection.
#include <arpa/inet.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define MAX_CLIENTS 8
#define BINS 100001
static const char request[] = "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
static const char ok[] = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 12\r\nConnection: close\r\n\r\n{\"ok\":true}\n";
static const char missing[] = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
static struct sockaddr_in addr;
static struct timeval timeout = {.tv_sec=2};
static pthread_barrier_t ready;
static uint64_t deadline;
static struct result { uint32_t bins[BINS], success, errors; } clients[MAX_CLIENTS];

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec*1000000 + t.tv_nsec/1000;
}

static int exchange(const char *req, const char *expected, int split) {
    int fd = socket(AF_INET, SOCK_STREAM, 0), valid = 0;
    if (fd < 0) return 0;
    char response[256];
    size_t used = 0;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        connect(fd, (struct sockaddr *)&addr, sizeof(addr))) goto done;
    if (split) {
        if (send(fd, req, 6, MSG_NOSIGNAL) != 6) goto done;
        usleep(10000);
        req += 6;
    }
    if (send(fd, req, strlen(req), MSG_NOSIGNAL) != (ssize_t)strlen(req)) goto done;
    while (used < sizeof(response)) {
        ssize_t n = read(fd, response+used, sizeof(response)-used);
        if (n < 0) goto done;
        if (n == 0) {
            valid = used == strlen(expected) && !memcmp(response, expected, used);
            break;
        }
        used += n;
    }
done:
    close(fd);
    return valid;
}

static void *worker(void *arg) {
    struct result *r = arg;
    pthread_barrier_wait(&ready);
    uint64_t t;
    while ((t = now()) < deadline) {
        if (!exchange(request, ok, 0)) {
            if (++r->errors > 10) break;
            continue;
        }
        uint64_t us = now()-t;
        r->bins[us < BINS ? us : BINS-1]++;
        r->success++;
    }
    return NULL;
}

static int percentile(int n, int pct) {
    uint32_t sum=0;
    for (int i=0; i<BINS; i++) {
        sum += clients[0].bins[i];
        if ((uint64_t)sum*100 >= (uint64_t)n*pct) return i;
    }
    return -1;
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    int count=atoi(argv[1]), secs=atoi(argv[2]);
    if (count < 1 || count > MAX_CLIENTS || secs<1 || secs>60) return 2;
    addr.sin_family=AF_INET;
    addr.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    addr.sin_port=htons(18361);
    if (!exchange(request,ok,1) || !exchange("GET /other HTTP/1.1\r\nHost: localhost\r\n\r\n",missing,0))
        return 3;
    pthread_t workers[MAX_CLIENTS];
    if (pthread_barrier_init(&ready,NULL,count+1)) return 4;
    for (int j=0; j<count; j++)
        if (pthread_create(workers+j,NULL,worker,clients+j)) return 4;
    uint64_t start=now();
    deadline=start+(uint64_t)secs*1000000;
    pthread_barrier_wait(&ready);
    for (int j=0; j<count; j++) pthread_join(workers[j],NULL);
    double seconds=(now()-start)/1000000.0;
    int n=0, errors=0;
    for (int j=0; j<count; j++) {
        n+=clients[j].success;
        errors+=clients[j].errors;
        if (j) for (int i=0; i<BINS; i++) clients[0].bins[i]+=clients[j].bins[i];
    }
    printf("load %d %.5f %d %d %.1f %d %d\n",count,seconds,n,errors,n/seconds,percentile(n,50),percentile(n,95));
    return errors || !n;
}
