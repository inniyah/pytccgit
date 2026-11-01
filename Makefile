#!/usr/bin/make -f
# SPDX-FileCopyrightText: 2025-2026 Miriam Ruiz <miriam@debian.org>
# SPDX-License-Identifier: LGPL-2.1-or-later OR MIT
# Part of pytccgit: https://github.com/inniyah/pytccgit
#
# Builds the tccjit Python module and the libtcc1 runtime.
#   sudo apt install pkg-config cython3 libpython3-dev
#
#   make            # module + rtlib/libtcc1.a
#   make test       # pytest
#   make clean

TRGT      ?=
CC        := $(TRGT)gcc
AR        := $(TRGT)ar
RANLIB    := $(TRGT)ranlib
PYTHON    ?= python3
CYTHON    ?= cython3
PKGCONFIG ?= pkg-config
RM        := rm -f

# Module suffix (PEP 3149), e.g. .cpython-312-x86_64-linux-gnu.so
PY_EXT_SUFFIX := $(shell $(PYTHON) -c "import sysconfig; print(sysconfig.get_config_var('EXT_SUFFIX'))")
PY_CFLAGS     := $(shell $(PKGCONFIG) --cflags python3-embed)
PY_LIBS       := $(shell $(PKGCONFIG) --libs python3-embed)

# Tunable from the command line (make OPTS=-O0 CFLAGS=...)
OPTS   ?= -O2 -g
CFLAGS ?=

CSTD     := -std=gnu17
WARN     := -Wall -Wno-deprecated-declarations -Werror=format-security
HARDEN   := -fwrapv -fstack-protector-strong -D_FORTIFY_SOURCE=2 -fPIC
DEFS     := -DNDEBUG
INCS     := -I. -Itinycc
LDFLAGS  := -Wl,-O1 -Wl,-z,relro -Wl,--as-needed -Wl,--no-undefined -Wl,-Bsymbolic-functions
LIBS     := -lm -ldl -lpthread

CYFLAGS  := -3

MODULE   := tccjit$(PY_EXT_SUFFIX)
LIBTCC   := libtcc.a

# TinyCC sub-make: always via $(MAKE) so it inherits the jobserver.
TCC_MAKE := $(MAKE) -f Makefile.tcc CC=$(CC) AR=$(AR) RANLIB=$(RANLIB)
TCC_SRCS := $(wildcard tinycc/*.c tinycc/*.h tinycc/include/*.h tinycc/lib/*.c tinycc/lib/*.S)

all: $(MODULE) runtime

$(MODULE): tccjit.o $(LIBTCC)
	$(CC) -shared $(CFLAGS) $(LDFLAGS) -o $@ $^ $(LIBS) $(PY_LIBS)

tccjit.o: tccjit.c tcc_compat.h tinycc/libtcc.h
	$(CC) $(CSTD) $(OPTS) $(WARN) $(HARDEN) $(DEFS) $(INCS) $(PY_CFLAGS) $(CFLAGS) -c -o $@ $<

tccjit.c: tccjit.pyx
	$(CYTHON) $(CYFLAGS) -o $@ $<

$(LIBTCC): $(TCC_SRCS) Makefile.tcc c2str.c
	+$(TCC_MAKE) $@

# Depends on $(LIBTCC) so two sub-makes never run in parallel on tinycc/
# (both would run ./configure at the same time).
runtime: $(LIBTCC)
	+$(TCC_MAKE) runtime

test: all
	$(PYTHON) -m pytest -q

clean:
	+$(MAKE) -f Makefile.tcc clean
	$(RM) tccjit.c tccjit.cpp tccjit.o tccjit*.so
	find . -name '__pycache__' -type d -prune -exec rm -rf {} +
	find . \( -name '*.pyc' -o -name '*~' -o -name '*.bak' \) -exec $(RM) {} +
	$(RM) -r .pytest_cache

.PHONY: all runtime test clean
