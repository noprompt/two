#include "two.h"

#if defined(NO_ENTRY)
int another_symbol(void) { return 0; }
#else
int two_extension_init(two_registry *registry, int abi_version) {
#if defined(WRONG_ABI)
    (void)registry;
    return abi_version == TWO_ABI_VERSION + 1 ? -1 : TWO_EXTENSION_ABI_MISMATCH;
#else
    if (abi_version != TWO_ABI_VERSION) return TWO_EXTENSION_ABI_MISMATCH;
#if defined(STD_CLASH)
    return two_register_module(registry, "std/io", NULL, 0);
#else
    static const two_word bad[] = { { ".bad", NULL } };
    /* Even an ignored registration failure must reject the library. */
    two_register_module(registry, "test/bad", bad, 1);
    return 0;
#endif
#endif
}
#endif
