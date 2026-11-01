# SPDX-FileCopyrightText: 2025-2026 Miriam Ruiz <miriam@debian.org>
# SPDX-License-Identifier: LGPL-2.1-or-later OR MIT
# Part of pytccgit: https://github.com/inniyah/pytccgit

# Minimal TinyCC build: libtcc.so / libtcc.a for the host.
# Usage:
#   make -f Makefile.tcc            # build shared + static + runtime
#   make -f Makefile.tcc libtcc.so  # just shared
#   make -f Makefile.tcc install    # install to PREFIX
#   make -f Makefile.tcc clean

# ---- config -----------------------------------------------------------------

PREFIX      ?= /usr/local
CC          ?= cc
AR          ?= ar
RANLIB      ?= ranlib
CSTD        ?= -std=c11

TINYCC_DIR  ?= tinycc

OPTFLAGS    ?= -O2 -g
# Upstream TinyCC is not -Wextra clean; silence the noisy, harmless categories.
WARNFLAGS   ?= -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare -Wno-implicit-fallthrough
PICFLAGS    ?= -fPIC
CPPFLAGS    ?=
CFLAGS      ?= $(OPTFLAGS) $(WARNFLAGS)
# Mandatory even if the environment or command line sets CFLAGS:
# without -fPIC, libtcc.a cannot be linked into the Python module.
override CFLAGS += $(CSTD) $(PICFLAGS) $(CPPFLAGS)
LDFLAGS     ?=
LIBS        ?= -lm -ldl

# Pick shared lib name/flags per OS
UNAME_S := $(shell uname -s)
ifeq ($(UNAME_S),Darwin)
  SO_MAJOR ?= 0
  SO_NAME  ?= libtcc.$(SO_MAJOR).dylib
  SO_FILE  ?= libtcc.dylib
  SO_LDFLAGS = -dynamiclib -Wl,-install_name,@rpath/$(SO_NAME) -Wl,-compatibility_version,$(SO_MAJOR).0 -Wl,-current_version,$(SO_MAJOR).0
else
  SO_MAJOR ?= 0
  SO_NAME  ?= libtcc.so.$(SO_MAJOR)
  SO_FILE  ?= libtcc.so
  SO_LDFLAGS = -shared -Wl,-soname,$(SO_NAME)
endif

# rpath for convenience (optional)
#~ LDFLAGS     += -Wl,-rpath,'$$ORIGIN' -Wl,-rpath,$(PREFIX)/lib

# Normalize TARGET from uname -m
TARGET      ?= $(shell uname -m)
ifeq ($(TARGET),aarch64)
  TARGET := arm64
endif
ifeq ($(TARGET),x86-64)
  TARGET := x86_64
endif

# Where to install headers and libs
INCLUDEDIR  ?= $(PREFIX)/include
LIBDIR      ?= $(PREFIX)/lib
# tccdir for includes + libtcc1-*.a
# (keep comments on their own line: a trailing comment would make the
#  preceding spaces part of the value)
TCCDIRSTD   ?= $(PREFIX)/lib/tcc

# ---- sources ----------------------------------------------------------------

CORE_SRCS = \
  $(TINYCC_DIR)/tcc.c \
  $(TINYCC_DIR)/tcctools.c \
  $(TINYCC_DIR)/libtcc.c \
  $(TINYCC_DIR)/tccpp.c \
  $(TINYCC_DIR)/tccgen.c \
  $(TINYCC_DIR)/tccdbg.c \
  $(TINYCC_DIR)/tccelf.c \
  $(TINYCC_DIR)/tccasm.c \
  $(TINYCC_DIR)/tccrun.c

# Per-arch generator/linker
ifeq ($(TARGET),x86_64)
ARCH_SRCS = $(TINYCC_DIR)/x86_64-gen.c \
            $(TINYCC_DIR)/x86_64-link.c \
            $(TINYCC_DIR)/i386-asm.c
DEFINES   = -DTCC_TARGET_X86_64
else ifeq ($(TARGET),i386)
ARCH_SRCS = $(TINYCC_DIR)/i386-gen.c \
            $(TINYCC_DIR)/i386-link.c \
            $(TINYCC_DIR)/i386-asm.c
DEFINES   = -DTCC_TARGET_I386
else ifeq ($(TARGET),arm64)
ARCH_SRCS = $(TINYCC_DIR)/arm64-gen.c \
            $(TINYCC_DIR)/arm64-link.c \
            $(TINYCC_DIR)/arm64-asm.c
DEFINES   = -DTCC_TARGET_ARM64
else ifeq ($(TARGET),arm)
ARCH_SRCS = $(TINYCC_DIR)/arm-gen.c \
            $(TINYCC_DIR)/arm-link.c \
            $(TINYCC_DIR)/arm-asm.c
DEFINES   = -DTCC_TARGET_ARM -DTCC_ARM_VFP -DTCC_ARM_EABI
else ifeq ($(TARGET),riscv64)
ARCH_SRCS = $(TINYCC_DIR)/riscv64-gen.c \
            $(TINYCC_DIR)/riscv64-link.c \
            $(TINYCC_DIR)/riscv64-asm.c
DEFINES   = -DTCC_TARGET_RISCV64
else
$(error Unsupported TARGET='$(TARGET)'. Set TARGET=x86_64|i386|arm64|arm|riscv64)
endif

# OS flavor (optional; Linux works fine without extra)
ifeq ($(shell uname -s),Darwin)
  DEFINES += -DTCC_TARGET_MACHO
endif

# Use embedded predefs and be conservative on fortify
DEFINES  += -DCONFIG_TCC_PREDEFS -D_FORTIFY_SOURCE=0

# Separate objects build: force ONE_SOURCE=0 for everything under tinycc/
$(TINYCC_DIR)/%.o: DEFINES += -DONE_SOURCE=0

# Full list for the library (exclude the front-end tcc.c + tcctools.c)
LIB_SRCS = $(filter-out $(TINYCC_DIR)/tcc.c $(TINYCC_DIR)/tcctools.c,$(CORE_SRCS)) $(ARCH_SRCS)
LIB_OBJS = $(LIB_SRCS:.c=.o)

# ---- includes ---------------------------------------------------------------

INCLUDES = -I$(TINYCC_DIR) -I$(TINYCC_DIR)/include

# ---- default targets --------------------------------------------------------

all: $(SO_FILE) libtcc.a runtime

# ---- config.h generation ----------------------------------------------------

$(TINYCC_DIR)/config.h: $(TINYCC_DIR)/configure
	@echo ">> running ./configure (once) to generate config.h"
	cd "$(TINYCC_DIR)" && ./configure --prefix=$(PREFIX) --enable-cross=no >/dev/null

# ---- tccdefs_.h (quoted string) generation ----------------------------------

TCCDEFS_BIN = ./c2str
TCCDEFS_SRC = $(TINYCC_DIR)/include/tccdefs.h
TCCDEFS_OUT = $(TINYCC_DIR)/tccdefs_.h

$(TCCDEFS_BIN): c2str.c
	$(CC) -DC2STR -o $@ $<

$(TCCDEFS_OUT): $(TCCDEFS_SRC) $(TCCDEFS_BIN)
	@echo ">> generating $@ from $<"
	$(TCCDEFS_BIN) $< > $@

# ---- compile / link ---------------------------------------------------------

# Object rule (depends on generated headers)
%.o: %.c $(TINYCC_DIR)/config.h $(TCCDEFS_OUT)
	$(CC) -c $< -o $@ $(CFLAGS) $(INCLUDES) $(DEFINES)

# Static lib
libtcc.a: $(LIB_OBJS)
	$(AR) rcs $@ $^
	$(RANLIB) $@

# Shared lib (versioned SONAME)
$(SO_FILE): $(LIB_OBJS)
	$(CC) $(SO_LDFLAGS) -o $@ $^ $(LDFLAGS) $(LIBS)

# ---- runtime libtcc1 (per-arch) ---------------------------------------------

RTLIB_DIR := rtlib
LIBTCC1   := $(RTLIB_DIR)/libtcc1-$(TARGET).a

# Runtime sources, mirroring OBJ-<arch> in tinycc/lib/Makefile (Linux targets).
# Keep this in sync when updating tinycc/.
RT_COMMON := stdatomic.c atomic.S builtin.c alloca.S alloca-bt.S dsohandle.c

RT_ARCH-i386    := libtcc1.c pic86.S
RT_ARCH-x86_64  := libtcc1.c va_list.c
RT_ARCH-arm     := libtcc1.c armeabi.c armflush.c
RT_ARCH-arm64   := lib-arm64.c armflush.c
RT_ARCH-riscv64 := lib-arm64.c armflush.c

ifeq ($(RT_ARCH-$(TARGET)),)
  $(error unsupported runtime target '$(TARGET)')
endif

RT_SRC := $(addprefix $(TINYCC_DIR)/lib/,$(RT_ARCH-$(TARGET)) $(RT_COMMON))

# bounds-check helpers (only pulled in when code is compiled with -b)
ifneq ($(shell uname -s),Darwin)
  RT_SRC += $(TINYCC_DIR)/lib/bcheck.c
endif

# compile runtime objects
RT_OBJS := $(patsubst $(TINYCC_DIR)/lib/%.c,$(RTLIB_DIR)/%.o,$(filter %.c,$(RT_SRC))) \
           $(patsubst $(TINYCC_DIR)/lib/%.S,$(RTLIB_DIR)/%.o,$(filter %.S,$(RT_SRC)))

# C runtime objects (no PIC / no stack protector / no _FORTIFY_SOURCE: the
# JIT links them without libc, so __*_chk helpers would be unresolved)
$(RTLIB_DIR)/%.o: $(TINYCC_DIR)/lib/%.c $(TINYCC_DIR)/config.h
	@mkdir -p $(RTLIB_DIR)
	$(CC) -c $< -o $@ -O2 -fno-stack-protector -U_FORTIFY_SOURCE $(INCLUDES)

# ASM runtime objects
$(RTLIB_DIR)/%.o: $(TINYCC_DIR)/lib/%.S $(TINYCC_DIR)/config.h
	@mkdir -p $(RTLIB_DIR)
	$(CC) -c $< -o $@ $(INCLUDES)

# final archive
$(LIBTCC1): $(RT_OBJS)
	$(AR) rcs $@ $^
	$(RANLIB) $@

# convenience symlink
$(RTLIB_DIR)/libtcc1.a: $(LIBTCC1)
	ln -sf $(notdir $(LIBTCC1)) $@

runtime: $(LIBTCC1) $(RTLIB_DIR)/libtcc1.a

# ---- install ----------------------------------------------------------------

# Linux install
install: $(SO_FILE) libtcc.a runtime
	@echo ">> installing to $(DESTDIR)$(PREFIX)"
	# libs
	install -d "$(DESTDIR)$(LIBDIR)"
	install -m 755 $(SO_FILE) "$(DESTDIR)$(LIBDIR)/$(SO_NAME)"
	ln -sfn "$(SO_NAME)" "$(DESTDIR)$(LIBDIR)/$(SO_FILE)"
	install -m 644 libtcc.a  "$(DESTDIR)$(LIBDIR)/"
	# public header
	install -d "$(DESTDIR)$(INCLUDEDIR)"
	install -m 644 "$(TINYCC_DIR)/libtcc.h" "$(DESTDIR)$(INCLUDEDIR)/"
	# tccdir headers + runtime lib
	install -d "$(DESTDIR)$(TCCDIRSTD)/include"
	cp -r "$(TINYCC_DIR)/include/." "$(DESTDIR)$(TCCDIRSTD)/include/"
	install -m 644 "$(LIBTCC1)" "$(DESTDIR)$(TCCDIRSTD)/"
	ln -sfn "$(notdir $(LIBTCC1))" "$(DESTDIR)$(TCCDIRSTD)/libtcc1.a"
	@echo ">> done. On Linux, consider: sudo ldconfig"

# ---- housekeeping -----------------------------------------------------------

clean:
	@rm -f $(LIB_OBJS) $(SO_FILE) libtcc.a
	@rm -f $(TCCDEFS_BIN) $(TCCDEFS_OUT)
	@rm -f $(TINYCC_DIR)/config.h $(TINYCC_DIR)/config.mak $(TINYCC_DIR)/config.texi
	@rm -rf $(RTLIB_DIR)
	@rm -f *~ */*~
	@echo ">> cleaned"

.PHONY: all runtime install clean
