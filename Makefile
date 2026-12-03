CC      ?= cc
CFLAGS  ?= -O2 -g
# `override`, so that `make CFLAGS=...` adds to these settings instead of replacing them
override CFLAGS += -std=c11 -Wall -Wextra -Wno-unused-parameter -Wno-initializer-overrides -Wno-override-init \
           -Wno-override-init-side-effects -Wno-unknown-warning-option \
           -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE -D_DEFAULT_SOURCE
PREFIX  ?= /usr/local

SRC := src/util.c src/lex.c src/parse.c src/gen.c src/asm.c src/x64asm.c src/a64asm.c \
       src/back.c src/opt.c src/vectorize.c src/regalloc.c src/code.c src/x86_64.c src/x64.c src/aarch64.c src/a64.c src/macho_dyld.c \
       src/dwarf.c src/exe.c src/main.c
OBJ := $(SRC:src/%.c=build/%.o)

all: magnesium

magnesium: $(OBJ)
	$(CC) $(CFLAGS) -o $@ $(OBJ)

build/%.o: src/%.c src/magnesium.h src/target.h src/backend.h src/x64.h src/a64.h src/asm.h
	@mkdir -p build
	$(CC) $(CFLAGS) -c $< -o $@

test: magnesium
	./tests/run.sh

# everything: the test suite plus every check script (nasm, objdump, radare2 etc. are used
# where installed; the last two take a few minutes)
check: test
	./tests/check_encoder.sh
	./tests/check_tools.sh
	./tests/check_bounds.sh
	sh tests/check_docs.sh
	sh tests/check_mgdis.sh
	sh tests/check_mgfmt.sh
	./tests/check_a64_encoder.sh
	./tests/check_a64_listing.sh
	sh tests/check_asm_forms.sh
	sh tests/check_layout.sh
	sh tests/check_volatile.sh
	sh tests/check_lsp.sh
	sh tests/check_heap_pages.sh

# a short differential-fuzzing run against clang
fuzz: magnesium
	python3 tools/fuzz/mgfuzz.py --count 200 --seed 1

bench: magnesium
	python3 bench/run.py

install: magnesium
	install -d $(DESTDIR)$(PREFIX)/bin $(DESTDIR)$(PREFIX)/lib/magnesium/std
	install -m 755 magnesium $(DESTDIR)$(PREFIX)/bin/magnesium
	install -m 644 lib/std/*.mg $(DESTDIR)$(PREFIX)/lib/magnesium/std/

clean:
	rm -rf build magnesium

.PHONY: all test check fuzz bench install clean
