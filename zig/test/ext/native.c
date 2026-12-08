#include <stdio.h>
#include <stdlib.h>
#include "two.h"

static void release(void *data) {
    (void)data;
    fputs("native handle released\n", stderr);
}

static const two_handle_type resource = { "test/native", release };

static void echo(two_vm *vm, two_value input, two_out *out) {
    two_answer(out, two_retain(vm, input));
}

static void fail(two_vm *vm, two_value input, two_out *out) {
    (void)vm;
    (void)input;
    (void)out;
}

static void open_handle(two_vm *vm, two_value input, two_out *out) {
    (void)input;
    two_answer(out, two_handle(vm, &resource, NULL));
}

struct saved_handle {
    two_vm *vm;
    two_value value;
};

static void *new_saved_handle(void) {
    return calloc(1, sizeof(struct saved_handle));
}

static void release_saved_handle(void *data) {
    struct saved_handle *saved = data;
    if (saved->value != TWO_NONE) two_release(saved->vm, saved->value);
    free(saved);
}

static void keep_handle(two_vm *vm, two_value input, two_out *out) {
    static const char token;
    struct saved_handle *saved = two_native_state(vm, &token, new_saved_handle, release_saved_handle);
    if (!saved) {
        two_answer(out, TWO_NONE);
        return;
    }
    if (saved->value != TWO_NONE) two_release(vm, saved->value);
    saved->vm = vm;
    saved->value = two_retain(vm, input);
    two_answer(out, two_retain(vm, input));
}

static void stop(two_vm *vm, two_value input, two_out *out) {
    (void)vm;
    (void)input;
    two_die(out, "native failure");
}

int two_extension_init(two_registry *registry, int abi_version) {
    if (abi_version != TWO_ABI_VERSION) return TWO_EXTENSION_ABI_MISMATCH;
    static const two_word words[] = {
        { ".echo", echo }, { ".fail", fail }, { "!open", open_handle },
        { "!keep", keep_handle }, { "!stop", stop },
    };
    if (two_register_module(registry, "test/native", words, sizeof words / sizeof words[0])) return -1;

    two_vm *vm = two_registry_vm(registry);
    two_value item = two_str(vm, "native", 6);
    if (item == TWO_NONE) return -1;
    return two_register_set(registry, "test/native", "labels", two_set(vm, &item, 1));
}
