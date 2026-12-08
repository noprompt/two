#ifndef TWO_STANDARD_H
#define TWO_STANDARD_H

#include "two.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
#define WORD(name) static void name(two_vm *vm, two_value input, two_out *out)

static inline bool kind(two_vm *vm, two_value value, two_kind type) {
    return value != TWO_NONE && two_kind_of(vm, value) == type;
}

static inline bool list_of(two_vm *vm, two_value value, size_t size) {
    return kind(vm, value, TWO_LIST) && two_len(vm, value) == size;
}

static inline char *text(two_vm *vm, two_value value, size_t *length) {
    if (!kind(vm, value, TWO_STR)) return NULL;
    size_t n = two_str_utf8(vm, value, NULL, 0);
    char *result = malloc(n + 1);
    if (!result) return NULL;
    two_str_utf8(vm, value, result, n);
    result[n] = 0;
    if (length) *length = n;
    return result;
}

static inline char *formatted(two_vm *vm, two_value value) {
    size_t n = two_format(vm, value, NULL, 0);
    char *result = malloc(n + 1);
    if (!result) return NULL;
    two_format(vm, value, result, n);
    result[n] = 0;
    return result;
}

static inline two_value string(two_vm *vm, const char *s) {
    return two_str(vm, s, strlen(s));
}

static inline two_value lossy_text(two_vm *vm, const char *s, size_t n) {
    two_value result = two_str(vm, s, n);
    if (result != TWO_NONE) return result;
    // OCaml's built-in diagnostic text falls back to Latin-1 as a whole.
    if (n > SIZE_MAX / 2) return TWO_NONE;
    char *utf8 = malloc(n * 2 + 1);
    if (!utf8) return TWO_NONE;
    size_t used = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char byte = (unsigned char)s[i];
        if (byte >= 128) utf8[used++] = (char)(0xc0 | (byte >> 6));
        utf8[used++] = (char)(byte < 128 ? byte : 0x80 | (byte & 0x3f));
    }
    result = two_str(vm, utf8, used);
    free(utf8);
    return result;
}

static inline void list_answer(two_vm *vm, two_out *out, const two_value *items, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (items[i] == TWO_NONE) {
            for (size_t j = 0; j < n; j++) if (items[j] != TWO_NONE) two_release(vm, items[j]);
            two_answer(out, TWO_NONE);
            return;
        }
    }
    two_answer(out, two_list(vm, items, n));
}

static inline void tag(two_vm *vm, two_out *out, const char *name) {
    two_value items[] = {two_sym(vm, name)};
    list_answer(vm, out, items, COUNT(items));
}

static inline void tagged(two_vm *vm, two_out *out, const char *name, two_value payload) {
    two_value items[] = {two_sym(vm, name), payload};
    list_answer(vm, out, items, COUNT(items));
}

static inline void problem(two_vm *vm, two_out *out, const char *name, const char *reason) {
    tagged(vm, out, name, lossy_text(vm, reason, strlen(reason)));
}

static inline void path_problem(two_vm *vm, two_out *out, const char *tag_name, const char *path, const char *reason) {
    char *message;
    if (asprintf(&message, "%s: %s", path, reason) < 0) {
        two_answer(out, TWO_NONE);
        return;
    }
    problem(vm, out, tag_name, message);
    free(message);
}

#endif
