/* Uses the runtime only through two.h, as an extension would. */
#include <stdio.h>
#include <string.h>
#include "two.h"

static int failures = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static int released = 0;
static void release_window(void *data) { (void)data; released++; }
static const two_handle_type window = { "test/window", release_window };

static void echo(two_vm *vm, two_value input, two_out *out) {
    two_answer(out, two_retain(vm, input));
}

int main(void) {
    two_vm *vm = two_vm_new();

    two_value items[3] = { two_int(vm, 2), two_sym(vm, "gl/window:closed"), two_str(vm, "h\xc3\xa9", 3) };
    two_value list = two_list(vm, items, 3);
    char buf[128];
    size_t n = two_format(vm, list, buf, sizeof buf);
    CHECK(n < sizeof buf && strncmp(buf, "[2 gl/window:closed \"h\xc3\xa9\"]", n) == 0);
    CHECK(two_kind_of(vm, list) == TWO_LIST && two_len(vm, list) == 3);
    int64_t x = 0;
    CHECK(two_get_int64(vm, two_at(vm, list, 0), &x) && x == 2);

    /* a set sorts its elements; one key with two values is a conflict */
    two_value s[3] = { two_int(vm, 3), two_int(vm, 1), two_int(vm, 3) };
    two_value set = two_set(vm, s, 3);
    n = two_format(vm, set, buf, sizeof buf);
    CHECK(strncmp(buf, "{1 3}", n) == 0 && n == 5);
    two_value k = two_sym(vm, "k");
    two_value bad[2] = { two_entry(vm, k, two_int(vm, 1)), two_entry(vm, k, two_int(vm, 2)) };
    CHECK(two_set(vm, bad, 2) == TWO_NONE);
    CHECK(two_str(vm, "\xff", 1) == TWO_NONE);

    /* Described sets have kind TWO_SET and no listed elements. */
    two_value large = two_range(vm, two_int(vm, INT64_MIN), two_int(vm, INT64_MAX), NULL, 0);
    CHECK(large != TWO_NONE && two_kind_of(vm, large) == TWO_SET);
    CHECK(two_len(vm, large) == 0 && two_at(vm, large, 0) == TWO_NONE);
    n = two_format(vm, large, buf, sizeof buf);
    CHECK(n == sizeof "^i64" - 1 && memcmp(buf, "^i64", n) == 0);
    two_release(vm, large);

    const two_interval digit_interval = {'0', '9'};
    two_value digits = two_chars(vm, &digit_interval, 1);
    n = two_format(vm, digits, buf, sizeof buf);
    CHECK(n == sizeof "std/ascii^digit" - 1 && memcmp(buf, "std/ascii^digit", n) == 0);
    CHECK(two_len(vm, digits) == 10);
    two_release(vm, digits);

    two_value format = two_float_set(vm, "f16");
    n = two_format(vm, format, buf, sizeof buf);
    CHECK(n == sizeof "^f16" - 1 && memcmp(buf, "^f16", n) == 0);
    two_value named = two_named_set(vm, "gl/key^code");
    CHECK(named != TWO_NONE && two_kind_of(vm, named) == TWO_SET);
    two_value described = two_union(vm, named, format);
    CHECK(described != TWO_NONE && two_kind_of(vm, described) == TWO_SET);
    CHECK(two_at(vm, described, 0) == TWO_NONE);
    two_release(vm, described);

    two_value invalid_bound = two_float(vm, 1.0);
    CHECK(two_range(vm, invalid_bound, two_int(vm, INT64_MAX), NULL, 0) == TWO_NONE);
    CHECK(two_union(vm, two_float_set(vm, "f64"), two_float(vm, 1.0)) == TWO_NONE);

    /* a handle is released once, when its last reference goes */
    two_value h = two_handle(vm, &window, &failures);
    CHECK(two_handle_data(vm, h, &window) == &failures);
    two_value pair[2] = { two_retain(vm, h), h };
    two_value both = two_list(vm, pair, 2);
    CHECK(released == 0);
    two_release(vm, both);
    CHECK(released == 1);

    static const two_word words[] = { { ".echo", echo } };
    two_registry *registry = two_registry_new(vm);
    CHECK(registry != NULL);
    CHECK(two_register_module(registry, "test/native", words, 1) == 0);
    CHECK(two_register_module(registry, "test/native", words, 1) != 0);
    two_value echoed = two_call(registry, "test/native", ".echo", list);
    CHECK(echoed == list);
    two_release(vm, echoed);
    CHECK(two_register_set(registry, "test/native", "numbers", two_retain(vm, set)) == 0);
    CHECK(two_register_set(registry, "test/native", "numbers", two_retain(vm, set)) != 0);
    two_registry_free(registry);

    two_release(vm, list);
    two_release(vm, set);
    CHECK(two_vm_live(vm) == 0);
    two_vm_free(vm);
    if (failures == 0) printf("abi: all checks passed\n");
    return failures != 0;
}
