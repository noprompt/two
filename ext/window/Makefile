CC ?= cc
PKG_CONFIG ?= pkg-config

.PHONY: all check clean
all: zig-out/lib/libtwo_window.so

zig-out/lib/libtwo_window.so: window.c ../../zig/include/two.h Makefile
	@$(PKG_CONFIG) --exists sdl3 || { echo "SDL3 development files are required (Arch package: sdl3)" >&2; exit 1; }
	mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) -Wall -Wextra -Werror -fPIC -shared -I../../zig/include \
		$$($(PKG_CONFIG) --cflags sdl3) $(LDFLAGS) -o $@ window.c $$($(PKG_CONFIG) --libs sdl3)

check: all
	./test.sh

clean:
	rm -f zig-out/lib/libtwo_window.so
