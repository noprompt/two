#define _GNU_SOURCE
#include "standard.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static void fs_error(two_vm *vm, two_out *out, const char *why) {
    problem(vm, out, "std/fs:error", why);
}

static void fs_path_error(two_vm *vm, two_out *out, const char *path, int code) {
    path_problem(vm, out, "std/fs:error", path, strerror(code));
}

static void fs_ok(two_vm *vm, two_out *out) {
    tag(vm, out, "std/fs:ok");
}

static char *path_arg(two_vm *vm, two_out *out, two_value input, const char *shape) {
    if (!kind(vm, input, TWO_STR)) {
        fs_error(vm, out, shape);
        return NULL;
    }
    char *path = text(vm, input, NULL);
    if (!path) two_answer(out, TWO_NONE);
    return path;
}

static int cmp_names(const void *a, const void *b) {
    const char *const *left = a, *const *right = b;
    return strcmp(*left, *right);
}

WORD(fs_list) {
    char *path = path_arg(vm, out, input, "!list expects a directory name");
    if (!path) return;
    DIR *dir = opendir(path);
    if (!dir) { fs_path_error(vm, out, path, errno); free(path); return; }
    char **names = NULL;
    size_t length = 0, capacity = 0;
    bool ok = true;
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(dir)) != NULL) {
        const char *name = entry->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        if (length == capacity) {
            capacity = capacity ? capacity * 2 : 16;
            char **items = realloc(names, capacity * sizeof(*names));
            if (!items) { ok = false; break; }
            names = items;
        }
        names[length] = strdup(name);
        if (!names[length]) { ok = false; break; }
        length++;
        errno = 0;
    }
    int saved = errno;
    closedir(dir);
    if (!ok) two_answer(out, TWO_NONE);
    else if (saved) fs_path_error(vm, out, path, saved);
    else {
        if (length) qsort(names, length, sizeof(*names), cmp_names);
        two_value *items = calloc(length ? length : 1, sizeof(*items));
        if (!items) two_answer(out, TWO_NONE);
        else {
            size_t i = 0;
            for (; i < length; i++) {
                items[i] = lossy_text(vm, names[i], strlen(names[i]));
                if (!items[i]) break;
            }
            if (i == length) tagged(vm, out, "std/fs:ok", two_list(vm, items, length));
            else {
                for (size_t j = 0; j < i; j++) two_release(vm, items[j]);
                two_answer(out, TWO_NONE);
            }
            free(items);
        }
    }
    for (size_t i = 0; i < length; i++) free(names[i]);
    free(names);
    free(path);
}

WORD(fs_info) {
    char *path = path_arg(vm, out, input, "!info expects a name");
    if (!path) return;
    struct stat st;
    if (lstat(path, &st) < 0) {
        if (errno == ENOENT) tag(vm, out, "std/fs:none");
        else fs_path_error(vm, out, path, errno);
    } else {
        const char *file_kind = S_ISREG(st.st_mode) ? "std/fs:file" : S_ISDIR(st.st_mode) ? "std/fs:dir" :
                                S_ISLNK(st.st_mode) ? "std/fs:link" : "std/fs:other";
        int64_t ms = st.st_mtim.tv_sec * INT64_C(1000) + (st.st_mtim.tv_nsec + 500000) / 1000000;
        two_value items[] = {two_sym(vm, file_kind), two_int(vm, st.st_size), two_int(vm, ms)};
        bool ok = true;
        for (size_t i = 0; i < COUNT(items); i++) if (!items[i]) ok = false;
        if (ok) tagged(vm, out, "std/fs:ok", two_list(vm, items, COUNT(items)));
        else {
            for (size_t i = 0; i < COUNT(items); i++) if (items[i]) two_release(vm, items[i]);
            two_answer(out, TWO_NONE);
        }
    }
    free(path);
}

static void read_file(two_vm *vm, two_value input, two_out *out, bool binary) {
    char *path = path_arg(vm, out, input, binary ? "!read-bytes expects a name" : "!read-file expects a name");
    if (!path) return;
    FILE *file = fopen(path, "rbe");
    if (!file) { fs_path_error(vm, out, path, errno); free(path); return; }
    struct stat st;
    if (fstat(fileno(file), &st) < 0) fs_path_error(vm, out, path, errno);
    else if (S_ISDIR(st.st_mode)) fs_error(vm, out, "Invalid argument");
    else if (st.st_size < 0 || (uintmax_t)st.st_size >= SIZE_MAX) two_answer(out, TWO_NONE);
    else {
        size_t n = (size_t)st.st_size;
        char *data = malloc(n + 1);
        if (!data) two_answer(out, TWO_NONE);
        else {
            if (fread(data, 1, n, file) != n) {
                if (ferror(file)) fs_error(vm, out, strerror(errno));
                else two_error(out, "End_of_file");
            } else if (binary) tagged(vm, out, "std/fs:ok", two_bytes(vm, data, n));
            else {
                two_value result = two_str(vm, data, n);
                if (result) tagged(vm, out, "std/fs:ok", result);
                else path_problem(vm, out, "std/fs:error", path, "not valid UTF-8");
            }
            free(data);
        }
    }
    fclose(file);
    free(path);
}

WORD(fs_read_file) { read_file(vm, input, out, false); }
WORD(fs_read_bytes) { read_file(vm, input, out, true); }

static void write_file(two_vm *vm, two_value input, two_out *out, bool binary, bool append) {
    if (!list_of(vm, input, 2) || !kind(vm, two_at(vm, input, 0), TWO_STR) ||
        !kind(vm, two_at(vm, input, 1), binary ? TWO_BYTES : TWO_STR)) {
        fs_error(vm, out, binary ? "!write-bytes expects [name bytes]" :
                          append ? "!append-file expects [name text]" : "!write-file expects [name text]");
        return;
    }
    char *path = text(vm, two_at(vm, input, 0), NULL);
    char *allocated = NULL;
    const uint8_t *data;
    size_t length;
    if (binary) two_get_bytes(vm, two_at(vm, input, 1), &data, &length);
    else {
        allocated = text(vm, two_at(vm, input, 1), &length);
        data = (const uint8_t *)allocated;
    }
    if (!path || !data) two_answer(out, TWO_NONE);
    else {
        int fd = open(path, O_CLOEXEC | O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC), 0644);
        if (fd < 0) fs_path_error(vm, out, path, errno);
        else {
            int error = 0;
            while (length > 0) {
                ssize_t n = write(fd, data, length);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    error = errno;
                    break;
                }
                length -= (size_t)n;
                data += n;
            }
            if (close(fd) < 0 && !error) error = errno;
            if (error) fs_error(vm, out, strerror(error));
            else fs_ok(vm, out);
        }
    }
    free(allocated);
    free(path);
}

WORD(fs_write_file) { write_file(vm, input, out, false, false); }
WORD(fs_append_file) { write_file(vm, input, out, false, true); }
WORD(fs_write_bytes) { write_file(vm, input, out, true, false); }

static bool make_parents(two_vm *vm, two_out *out, char *path) {
    if (!*path || strcmp(path, ".") == 0 || access(path, F_OK) == 0) return true;
    size_t end = strlen(path);
    while (end > 0 && path[end - 1] == '/') end--;
    char *separator = memrchr(path, '/', end);
    if (separator && separator != path) {
        *separator = 0;
        bool ok = make_parents(vm, out, path);
        *separator = '/';
        if (!ok) return false;
    }
    if (mkdir(path, 0755) == 0 || errno == EEXIST) return true;
    fs_path_error(vm, out, path, errno);
    return false;
}

WORD(fs_mkdir) {
    char *path = path_arg(vm, out, input, "!mkdir expects a directory name");
    if (!path) return;
    if (make_parents(vm, out, path)) fs_ok(vm, out);
    free(path);
}

WORD(fs_remove) {
    char *path = path_arg(vm, out, input, "!remove expects a name");
    if (!path) return;
    struct stat st;
    if (lstat(path, &st) < 0 || (S_ISDIR(st.st_mode) ? rmdir(path) : unlink(path)) < 0)
        fs_path_error(vm, out, path, errno);
    else fs_ok(vm, out);
    free(path);
}

WORD(fs_rename) {
    if (!list_of(vm, input, 2) || !kind(vm, two_at(vm, input, 0), TWO_STR) ||
        !kind(vm, two_at(vm, input, 1), TWO_STR)) {
        fs_error(vm, out, "!rename expects [from to]");
        return;
    }
    char *source = text(vm, two_at(vm, input, 0), NULL), *target = text(vm, two_at(vm, input, 1), NULL);
    if (!source || !target) two_answer(out, TWO_NONE);
    else if (rename(source, target) < 0) fs_path_error(vm, out, source, errno);
    else fs_ok(vm, out);
    free(source);
    free(target);
}

WORD(fs_temp_dir) {
    (void)input;
    const char *tmp = getenv("TMPDIR");
    if (!tmp) tmp = "/tmp";
    for (unsigned i = 0; ; i++) {
        char *path = NULL;
        if (asprintf(&path, "%s%stwo-%ld-%u", tmp, *tmp && tmp[strlen(tmp) - 1] != '/' ? "/" : "", (long)getpid(), i) < 0) {
            two_answer(out, TWO_NONE);
            return;
        }
        if (mkdir(path, 0700) == 0) {
            tagged(vm, out, "std/fs:ok", lossy_text(vm, path, strlen(path)));
            free(path);
            return;
        }
        int saved = errno;
        if (saved != EEXIST) fs_path_error(vm, out, path, saved);
        free(path);
        if (saved != EEXIST) return;
    }
}

int two_std_fs(two_registry *registry) {
    static const two_word fs[] = {
        {"!list", fs_list}, {"!info", fs_info}, {"!read-file", fs_read_file}, {"!read-bytes", fs_read_bytes},
        {"!write-file", fs_write_file}, {"!append-file", fs_append_file}, {"!write-bytes", fs_write_bytes},
        {"!mkdir", fs_mkdir}, {"!remove", fs_remove}, {"!rename", fs_rename}, {"!temp-dir", fs_temp_dir}
    };
    return two_register_module(registry, "std/fs", fs, COUNT(fs));
}
