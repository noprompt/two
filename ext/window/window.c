#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <SDL3/SDL.h>
#include "two.h"

struct window {
    SDL_Window *surface_window;
    bool close_requested;
};

/* SDL video and all window words run on the runtime thread. */
static struct window *active_window;

static void close_window(struct window *window) {
    if (!window->surface_window) return;
    SDL_DestroyWindow(window->surface_window);
    window->surface_window = NULL;
    active_window = NULL;
    SDL_QuitSubSystem(SDL_INIT_VIDEO);
}

static void release_window(void *data) {
    struct window *window = data;
    close_window(window);
    free(window);
}

static const two_handle_type window_type = { "gfx/window", release_window };

static void result(two_vm *vm, two_out *out, const char *name) {
    two_answer(out, two_sym(vm, name));
}

static void window_error(two_vm *vm, two_out *out, const char *message) {
    two_value reason = two_str(vm, message, strlen(message));
    if (reason == TWO_NONE) {
        two_die(out, "gfx/window: could not represent error");
        return;
    }
    two_value items[] = { two_sym(vm, "gfx/window:error"), reason };
    if (items[0] == TWO_NONE) {
        two_release(vm, reason);
        two_answer(out, TWO_NONE);
        return;
    }
    two_answer(out, two_list(vm, items, 2));
}

static bool bounded_int(two_vm *vm, two_value value, int min, int max, int *out) {
    int64_t n;
    if (!two_get_int64(vm, value, &n) || n < min || n > max) return false;
    *out = (int)n;
    return true;
}

static void open_word(two_vm *vm, two_value input, two_out *out) {
    int width, height;
    if (two_kind_of(vm, input) != TWO_LIST || two_len(vm, input) != 2 ||
        !bounded_int(vm, two_at(vm, input, 0), 1, INT_MAX, &width) ||
        !bounded_int(vm, two_at(vm, input, 1), 1, INT_MAX, &height)) return;
    if (active_window) {
        window_error(vm, out, "a window is already open");
        return;
    }
    struct window *window = calloc(1, sizeof *window);
    if (!window) {
        two_answer(out, TWO_NONE);
        return;
    }
    if (!SDL_InitSubSystem(SDL_INIT_VIDEO)) {
        window_error(vm, out, SDL_GetError());
        free(window);
        return;
    }
    window->surface_window = SDL_CreateWindow("Two", width, height, 0);
    if (!window->surface_window) {
        window_error(vm, out, SDL_GetError());
        SDL_QuitSubSystem(SDL_INIT_VIDEO);
        free(window);
        return;
    }
    active_window = window;
    two_value handle = two_handle(vm, &window_type, window);
    two_answer(out, handle);
}

static void clear_word(two_vm *vm, two_value input, two_out *out) {
    if (two_kind_of(vm, input) != TWO_LIST || two_len(vm, input) != 4) return;
    struct window *window = two_handle_data(vm, two_at(vm, input, 0), &window_type);
    int red, green, blue;
    if (!window || !window->surface_window ||
        !bounded_int(vm, two_at(vm, input, 1), 0, 255, &red) ||
        !bounded_int(vm, two_at(vm, input, 2), 0, 255, &green) ||
        !bounded_int(vm, two_at(vm, input, 3), 0, 255, &blue)) return;
    SDL_Surface *surface = SDL_GetWindowSurface(window->surface_window);
    if (!surface || !SDL_FillSurfaceRect(surface, NULL, SDL_MapSurfaceRGB(surface, red, green, blue))) {
        window_error(vm, out, SDL_GetError());
        return;
    }
    result(vm, out, "gfx/window:ok");
}

static void present_word(two_vm *vm, two_value input, two_out *out) {
    struct window *window = two_handle_data(vm, input, &window_type);
    if (!window || !window->surface_window) return;
    if (!SDL_UpdateWindowSurface(window->surface_window)) {
        window_error(vm, out, SDL_GetError());
        return;
    }
    result(vm, out, "gfx/window:ok");
}

static void poll_word(two_vm *vm, two_value input, two_out *out) {
    struct window *window = two_handle_data(vm, input, &window_type);
    if (!window || !window->surface_window) return;
    SDL_WindowID id = SDL_GetWindowID(window->surface_window);
    SDL_Event event;
    while (SDL_PollEvent(&event)) {
        if (event.type == SDL_EVENT_QUIT ||
            (event.type == SDL_EVENT_WINDOW_CLOSE_REQUESTED && event.window.windowID == id)) {
            window->close_requested = true;
        }
    }
    result(vm, out, window->close_requested ? "gfx/window:close-requested" : "gfx/window:open");
}

static void close_word(two_vm *vm, two_value input, two_out *out) {
    struct window *window = two_handle_data(vm, input, &window_type);
    if (!window) return;
    close_window(window);
    result(vm, out, "gfx/window:ok");
}

int two_extension_init(two_registry *registry, int abi_version) {
    if (abi_version != TWO_ABI_VERSION) return TWO_EXTENSION_ABI_MISMATCH;
    static const two_word words[] = {
        { "!open", open_word }, { "!clear", clear_word }, { "!present", present_word },
        { "!poll", poll_word }, { "!close", close_word },
    };
    return two_register_module(registry, "gfx/window", words, sizeof words / sizeof words[0]);
}
