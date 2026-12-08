#define _GNU_SOURCE
#include "standard.h"
#include <dlfcn.h>
#include <math.h>
#include <errno.h>
#include <spawn.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;
int two_std_io(two_registry *registry);
int two_std_fs(two_registry *registry);

WORD(os_args) {
    (void)input;
    two_answer(out, two_program_args(vm));
}

WORD(os_env) {
    char *name = text(vm, input, NULL);
    const char *result = name ? getenv(name) : NULL;
    if (result) tagged(vm, out, "std/os:ok", lossy_text(vm, result, strlen(result)));
    else tag(vm, out, "std/os:none");
    free(name);
}

WORD(os_cwd) {
    (void)input;
    char *cwd = getcwd(NULL, 0);
    if (cwd) two_answer(out, lossy_text(vm, cwd, strlen(cwd)));
    else two_error(out, strerror(errno));
    free(cwd);
}

WORD(os_exit) {
    int64_t status;
    if (two_get_int64(vm, input, &status) && status >= 0 && status <= 255) {
        fflush(NULL);
        two_program_exit(out, (uint8_t)status);
        return;
    }
    char *object = formatted(vm, input);
    char *message = NULL;
    if (object && asprintf(&message, "std/os!exit takes a status from 0 to 255, not %s", object) >= 0)
        two_error(out, message);
    else two_answer(out, TWO_NONE);
    free(message);
    free(object);
}

WORD(time_now) {
    (void)input;
    struct timespec t;
    clock_gettime(CLOCK_REALTIME, &t);
    two_answer(out, two_int(vm, t.tv_sec * INT64_C(1000) + (t.tv_nsec + 500000) / 1000000));
}

WORD(time_sleep) {
    int64_t ms;
    if (!two_get_int64(vm, input, &ms) || ms < 0 || ms > INT64_MAX / 2) return;
    if (!two_timer_elapsed(out)) {
        if (two_has_other_jobs(out)) {
            two_wait_ms(out, (uint64_t)ms);
            return;
        }
        struct timespec wait = {.tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1000000};
        while (nanosleep(&wait, &wait) < 0 && errno == EINTR) {}
    }
    two_answer(out, two_retain(vm, input));
}

WORD(job_self) { (void)vm; two_job_operation(out, TWO_SELF, input); }
WORD(job_send) { (void)vm; two_job_operation(out, TWO_SEND, input); }
WORD(job_take) { (void)vm; two_job_operation(out, TWO_TAKE, input); }
WORD(job_wait) { (void)vm; two_job_operation(out, TWO_WAIT, input); }

static void proc_error(two_vm *vm, two_out *out, const char *why) {
    problem(vm, out, "std/proc:error", why);
}

static char *read_output(FILE *file, size_t *n) {
    off_t size = lseek(fileno(file), 0, SEEK_END);
    if (size < 0 || (uintmax_t)size >= SIZE_MAX || fseeko(file, 0, SEEK_SET) < 0) return NULL;
    char *s = malloc((size_t)size + 1);
    if (!s) return NULL;
    *n = fread(s, 1, (size_t)size, file);
    if (*n != (size_t)size) { free(s); return NULL; }
    s[*n] = 0;
    return s;
}

static void run_process(two_vm *vm, two_out *out, char *const *args, const char *data, size_t n) {
    FILE *files[] = {tmpfile(), tmpfile(), tmpfile()};
    posix_spawn_file_actions_t actions;
    int error = 0;
    if (!files[0] || !files[1] || !files[2] || fwrite(data, 1, n, files[0]) != n ||
        fflush(files[0]) == EOF || fseeko(files[0], 0, SEEK_SET) < 0) {
        proc_error(vm, out, strerror(errno));
        goto cleanup;
    }
    fflush(NULL);
    error = posix_spawn_file_actions_init(&actions);
    if (error) { proc_error(vm, out, strerror(error)); goto cleanup; }
    for (int i = 0; i < 3 && !error; i++)
        error = posix_spawn_file_actions_adddup2(&actions, fileno(files[i]), i);
    for (int i = 0; i < 3 && !error; i++)
        error = posix_spawn_file_actions_addclose(&actions, fileno(files[i]));
    pid_t pid;
    if (!error) error = posix_spawnp(&pid, args[0], &actions, NULL, args, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (error) { proc_error(vm, out, strerror(error)); goto cleanup; }
    int status;
    pid_t result;
    do result = waitpid(pid, &status, 0); while (result < 0 && errno == EINTR);
    if (result < 0) proc_error(vm, out, strerror(errno));
    else if (WIFEXITED(status)) {
        size_t stdout_n, stderr_n;
        char *stdout_data = read_output(files[1], &stdout_n);
        char *stderr_data = read_output(files[2], &stderr_n);
        int code = WEXITSTATUS(status);
        if (!stdout_data || !stderr_data) proc_error(vm, out, strerror(errno));
        else if (code == 127 && !stdout_n && !stderr_n) path_problem(vm, out, "std/proc:error", args[0], "command not found");
        else {
            two_value answer[] = {two_sym(vm, "std/proc:ok"), two_int(vm, code),
                lossy_text(vm, stdout_data, stdout_n), lossy_text(vm, stderr_data, stderr_n)};
            list_answer(vm, out, answer, COUNT(answer));
        }
        free(stdout_data);
        free(stderr_data);
    } else {
        char *message = NULL;
        int sig = WIFSIGNALED(status) ? WTERMSIG(status) : WSTOPSIG(status);
        // OCaml's portable signal numbers, then native numbers for other signals.
        const int signals[] = {SIGHUP, SIGINT, SIGQUIT, SIGILL, SIGABRT, SIGFPE, SIGKILL, SIGSEGV,
            SIGPIPE, SIGALRM, SIGTERM, SIGUSR1, SIGUSR2, SIGCHLD, SIGCONT, SIGSTOP, SIGTSTP, SIGTTIN,
            SIGTTOU, SIGVTALRM, SIGPROF, SIGBUS, SIGPOLL, SIGSYS, SIGTRAP, SIGURG, SIGXCPU, SIGXFSZ};
        const int portable[] = {-4, -6, -9, -5, -1, -3, -7, -10, -8, -2, -11, -12, -13,
            -14, -15, -16, -17, -18, -19, -20, -21, -22, -23, -24, -25, -26, -27, -28};
        for (size_t i = 0; i < COUNT(signals); i++) if (sig == signals[i]) { sig = portable[i]; break; }
        if (asprintf(&message, "%s: stopped by signal %d", args[0], sig) >= 0) {
            proc_error(vm, out, message);
            free(message);
        } else two_answer(out, TWO_NONE);
    }
cleanup:
    for (size_t i = 0; i < COUNT(files); i++) if (files[i]) fclose(files[i]);
}

WORD(proc_run) {
    const char *shape = "!run expects [program [arguments] input], all strings";
    if (!list_of(vm, input, 3) || !kind(vm, two_at(vm, input, 0), TWO_STR) ||
        !kind(vm, two_at(vm, input, 1), TWO_LIST) || !kind(vm, two_at(vm, input, 2), TWO_STR)) {
        proc_error(vm, out, shape);
        return;
    }
    two_value list = two_at(vm, input, 1);
    size_t argc = two_len(vm, list);
    for (size_t i = 0; i < argc; i++) {
        if (!kind(vm, two_at(vm, list, i), TWO_STR)) { proc_error(vm, out, shape); return; }
    }
    char **argv = calloc(argc + 2, sizeof(*argv));
    if (!argv) { two_answer(out, TWO_NONE); return; }
    size_t n;
    char *data = text(vm, two_at(vm, input, 2), &n);
    bool ok = data != NULL;
    for (size_t i = 0; i <= argc && ok; i++) {
        argv[i] = text(vm, i ? two_at(vm, list, i - 1) : two_at(vm, input, 0), NULL);
        ok = argv[i] != NULL;
    }
    if (ok) run_process(vm, out, argv, data, n);
    else two_answer(out, TWO_NONE);
    for (size_t i = 0; i <= argc; i++) free(argv[i]);
    free(argv);
    free(data);
}

int two_std_init(two_registry *registry, int abi_version) {
    static const two_word os[] = {{"!args", os_args}, {"!env", os_env}, {"!cwd", os_cwd}, {"!exit", os_exit}};
    static const two_word proc[] = {{"!run", proc_run}};
    static const two_word time[] = {{"!now", time_now}, {"!sleep", time_sleep}};
    static const two_word job[] = {{"!self", job_self}, {"!send", job_send}, {"!take", job_take}, {"!wait", job_wait}};
    if (abi_version != TWO_ABI_VERSION) return -1;
    return two_std_io(registry) || two_std_fs(registry)
        || two_register_module(registry, "std/os", os, COUNT(os))
        || two_register_module(registry, "std/proc", proc, COUNT(proc))
        || two_register_module(registry, "std/time", time, COUNT(time))
        || two_register_module(registry, "std/job", job, COUNT(job));
}

void two_std_flush(void) {
    fflush(NULL);
}

// Zig's compiler runtime can provide these names inside the executable.
// Resolve the platform implementations that OCaml calls for f64 words.
#define LIBM_UNARY(name) \
    double two_libm_##name(double x) { \
        double (*fn)(double) = (double (*)(double))dlsym(RTLD_NEXT, #name); \
        return fn ? fn(x) : name(x); \
    }
LIBM_UNARY(exp)
LIBM_UNARY(log)
LIBM_UNARY(sin)
LIBM_UNARY(cos)
LIBM_UNARY(tan)
#undef LIBM_UNARY

double two_libm_fmod(double x, double y) {
    double (*fn)(double, double) = (double (*)(double, double))dlsym(RTLD_NEXT, "fmod");
    return fn ? fn(x, y) : fmod(x, y);
}
