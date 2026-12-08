// A small parent keeps the harness's RSS out of Linux's child high-water mark.
#define _GNU_SOURCE
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    struct timespec start, stop;
    if (clock_gettime(CLOCK_MONOTONIC, &start) < 0) return 2;
    pid_t child = fork();
    if (child < 0) { perror("fork"); return 2; }
    if (child == 0) {
        if (!freopen(argv[1], "wb", stdout)) { perror(argv[1]); _exit(125); }
        execv(argv[2], argv + 2);
        perror(argv[2]);
        _exit(126);
    }
    struct rusage usage;
    int status;
    if (wait4(child, &status, 0, &usage) < 0) { perror("wait4"); return 2; }
    if (clock_gettime(CLOCK_MONOTONIC, &stop) < 0) return 2;
    if (WIFSIGNALED(status)) {
        fprintf(stderr, "%s terminated by signal %d\n", argv[2], WTERMSIG(status));
        return 128 + WTERMSIG(status);
    }
    if (WEXITSTATUS(status)) return WEXITSTATUS(status);
    double ms = (stop.tv_sec - start.tv_sec) * 1000.0
        + (stop.tv_nsec - start.tv_nsec) / 1000000.0;
    printf("%.6f %ld\n", ms, usage.ru_maxrss);
    return 0;
}
