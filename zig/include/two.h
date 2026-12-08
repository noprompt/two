/* two.h: the interface for native extensions (doc/two.md §13).
 *
 * An extension is a shared library that exports two_extension_init, or a
 * static library linked into the runtime. It registers modules; a module's
 * words are C functions from an object to its answers. The standard library
 * is written against this same interface.
 *
 */
#ifndef TWO_H
#define TWO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TWO_ABI_VERSION 1

/* ---- values ----
 *
 * A value is one word. Treat it as opaque: what it holds is the runtime's
 * business. TWO_NONE is no value: what a constructor gives when it cannot
 * make one.
 *
 * Ownership: a constructor takes ownership of the values passed to it and
 * returns an owned value. An accessor returns a borrowed value, valid while
 * the object it came from is. Retain what you keep beyond a call; release
 * what you own and no longer need.
 */
typedef uint64_t two_value;
#define TWO_NONE ((two_value)0)

/* The runtime a word runs in. */
typedef struct two_vm two_vm;

two_value two_retain(two_vm *vm, two_value v);
void two_release(two_vm *vm, two_value v);

/* What kind of object a value is. The order is the canonical order of
 * kinds (doc/two.md §2). */
typedef enum two_kind {
    TWO_INT = 0,
    TWO_SYM = 1,
    TWO_STR = 2,
    TWO_LIST = 3,
    TWO_ENTRY = 4,
    TWO_SET = 5,
    TWO_HANDLE = 6,
    TWO_VEC = 7,
    TWO_FLOAT = 8,
    TWO_BYTES = 9,
    TWO_JOB = 10
} two_kind;

two_kind two_kind_of(two_vm *vm, two_value v);

/* constructors */
two_value two_int(two_vm *vm, int64_t n);
two_value two_float(two_vm *vm, double x);
two_value two_sym(two_vm *vm, const char *full_name);               /* "gl/window:closed" */
two_value two_str(two_vm *vm, const char *utf8, size_t len);       /* TWO_NONE if not UTF-8 */
two_value two_bytes(two_vm *vm, const void *data, size_t len);
two_value two_list(two_vm *vm, const two_value *items, size_t n);  /* takes the items */
two_value two_vec(two_vm *vm, const two_value *items, size_t n);   /* takes the items */
two_value two_entry(two_vm *vm, two_value key, two_value val);     /* takes both */
two_value two_set(two_vm *vm, const two_value *items, size_t n);   /* takes the items; TWO_NONE on a conflict */

/* Described sets still have kind TWO_SET. Small ranges and character sets
 * are normalized to listed sets. The range takes both bounds and all exclusions. */
typedef struct two_interval {
    uint32_t lo;
    uint32_t hi;
} two_interval;

two_value two_range(two_vm *vm, two_value lo, two_value hi, const two_value *excluded, size_t n);
two_value two_chars(two_vm *vm, const two_interval *intervals, size_t n);
two_value two_named_set(two_vm *vm, const char *full_name);         /* "gl/key^code" */
two_value two_float_set(two_vm *vm, const char *format);            /* "f16", etc. */
two_value two_union(two_vm *vm, two_value a, two_value b);          /* takes both sets */

/* accessors: 1 and the result if v is of that kind, 0 otherwise */
int two_get_int64(two_vm *vm, two_value v, int64_t *out);
int two_get_float(two_vm *vm, two_value v, double *out);
int two_get_bytes(two_vm *vm, two_value v, const uint8_t **data, size_t *len);
size_t two_len(two_vm *vm, two_value v);                 /* elements of a list, vector or listed set */
two_value two_at(two_vm *vm, two_value v, size_t i);     /* borrowed */
two_value two_key(two_vm *vm, two_value entry);          /* borrowed */
two_value two_val(two_vm *vm, two_value entry);          /* borrowed */

/* A string as UTF-8, or any object as the text two prints for it: writes
 * at most cap bytes and returns the length the whole text needs. */
size_t two_str_utf8(two_vm *vm, two_value v, char *buf, size_t cap);
size_t two_format(two_vm *vm, two_value v, char *buf, size_t cap);

/* Borrowed contiguous values or Unicode code points, valid while v lives. */
const two_value *two_elements(two_vm *vm, two_value v, size_t *len);
const uint32_t *two_text_points(two_vm *vm, two_value v, size_t *len);
/* Borrows v and returns an owned slice. */
two_value two_slice(two_vm *vm, two_value v, size_t start, size_t len);

two_value two_uint(two_vm *vm, uint64_t n);
int two_get_uint64(two_vm *vm, two_value v, uint64_t *out);
two_value two_int_text(two_vm *vm, two_value v, uint8_t base);

/* Return 1 and an owned result, 0 for an inapplicable operation, or -1
 * on allocation failure. Pass TWO_NONE for unused right operands. */
typedef enum two_number_op {
    TWO_ADD, TWO_SUB, TWO_MUL, TWO_AND, TWO_OR, TWO_XOR, TWO_SHL, TWO_SHR, TWO_POPCOUNT, TWO_TO_FLOAT
} two_number_op;
int two_numeric(two_vm *vm, two_number_op op, two_value a, two_value b, size_t shift, two_value *out);
int two_float_parse(two_vm *vm, const char *bytes, size_t len, double *out);

/* ---- handles ---- */

typedef struct two_handle_type {
    const char *name;
    void (*release)(void *data);   /* called once, when the last reference goes */
} two_handle_type;

two_value two_handle(two_vm *vm, const two_handle_type *type, void *data);
void *two_handle_data(two_vm *vm, two_value v, const two_handle_type *type);  /* NULL if not this type */

/* ---- words ---- */

/* Where a word puts its answers: call two_answer none, one or several
 * times, or two_die, or one of the two_wait_ functions. */
typedef struct two_out two_out;

void two_answer(two_out *out, two_value v);              /* takes v */
void two_die(two_out *out, const char *message);         /* the program cannot run */
void two_error(two_out *out, const char *message);       /* runtime diagnostic */
int two_has_other_jobs(const two_out *out);
void two_wait_readable(two_out *out, int fd);            /* call me again when fd may be readable */
void two_wait_writable(two_out *out, int fd);
void two_wait_ms(two_out *out, uint64_t ms);

/* input is borrowed */
typedef void (*two_word_fn)(two_vm *vm, two_value input, two_out *out);

typedef struct two_word {
    const char *name;   /* ".blend" for a pure word, "!open" for an effect word */
    two_word_fn fn;
} two_word;

typedef struct two_registry two_registry;

/* The path and word descriptors must remain valid for the registry lifetime. */
int two_register_module(two_registry *r, const char *path, const two_word *words, size_t n);
int two_register_set(two_registry *r, const char *path, const char *name, two_value set);  /* takes set, bare name */

/* On a retry after two_wait_ms, test this before completing the word. */
int two_timer_elapsed(const two_out *out);
void two_program_exit(two_out *out, uint8_t status);
two_value two_program_args(two_vm *vm);
typedef enum two_job_op { TWO_SELF, TWO_SEND, TWO_TAKE, TWO_WAIT } two_job_op;
void two_job_operation(two_out *out, two_job_op op, two_value input);

/* An independently allocated registry borrows its VM. */
two_registry *two_registry_new(two_vm *vm);
void two_registry_free(two_registry *registry);   /* free before its VM */

/* Invoke a registered word with a borrowed input and return one owned
 * immediate answer, or TWO_NONE if the call does not produce exactly one. */
two_value two_call(two_registry *registry, const char *path, const char *name, two_value input);

/* Per-VM native state. The token must have a static address and the
 * destructor runs at VM teardown. */
void *two_native_state(two_vm *vm, const void *token, void *(*create)(void), void (*release)(void *));

/* Borrow the registry's VM to construct values for two_register_set. */
two_vm *two_registry_vm(two_registry *registry);

/* What an extension exports. Check abi_version against TWO_ABI_VERSION
 * before registering anything. Return 0 on success. */
#define TWO_EXTENSION_ABI_MISMATCH 1
typedef int (*two_extension_init_fn)(two_registry *r, int abi_version);

/* For tests and embedding: a runtime of its own. */
two_vm *two_vm_new(void);
void two_vm_free(two_vm *vm);
size_t two_vm_live(two_vm *vm);   /* blocks alive: 0 once everything is released */

#ifdef __cplusplus
}
#endif

#endif
