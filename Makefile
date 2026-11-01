#!/usr/bin/make -f
#
# Construye el módulo de Python tccjit y el runtime libtcc1.
#   sudo apt install pkg-config cython3 libpython3-dev
#
#   make            # módulo + rtlib/libtcc1.a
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

# Sufijo del módulo (PEP 3149), p. ej. .cpython-312-x86_64-linux-gnu.so
PY_EXT_SUFFIX := $(shell $(PYTHON) -c "import sysconfig; print(sysconfig.get_config_var('EXT_SUFFIX'))")
PY_CFLAGS     := $(shell $(PKGCONFIG) --cflags python3-embed)
PY_LIBS       := $(shell $(PKGCONFIG) --libs python3-embed)

# Ajustables desde la línea de comandos (make OPTS=-O0 CFLAGS=...)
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

# Sub-make de TinyCC: siempre con $(MAKE) para heredar el jobserver.
TCC_MAKE := $(MAKE) -f Makefile.tcc CC=$(CC) AR=$(AR) RANLIB=$(RANLIB)
TCC_SRCS := $(wildcard tinycc/*.c tinycc/*.h tinycc/include/*.h tinycc/lib/*.c tinycc/lib/*.S)

all: $(MODULE) runtime

$(MODULE): tccjit.o $(LIBTCC)
	$(CC) -shared $(LDFLAGS) -o $@ $^ $(LIBS) $(PY_LIBS)

tccjit.o: tccjit.c tcc_compat.h tinycc/libtcc.h
	$(CC) $(CSTD) $(OPTS) $(WARN) $(HARDEN) $(DEFS) $(INCS) $(PY_CFLAGS) $(CFLAGS) -c -o $@ $<

tccjit.c: tccjit.pyx
	$(CYTHON) $(CYFLAGS) -o $@ $<

$(LIBTCC): $(TCC_SRCS) Makefile.tcc c2str.c
	+$(TCC_MAKE) $@

# Depende de $(LIBTCC) para no lanzar dos sub-makes en paralelo sobre tinycc/
# (ambos ejecutarían ./configure a la vez).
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
