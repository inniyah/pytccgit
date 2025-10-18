# Minimal TinyCC build: libtcc.so / libtcc.a for the host.
# Usage:
#   make -f Makefile.min            # build shared + static
#   make -f Makefile.min libtcc.so  # just shared
#   make -f Makefile.min install    # install to PREFIX
#   make -f Makefile.min clean

# ---- config -----------------------------------------------------------------
PREFIX      ?= /usr/local
CC          ?= cc
AR          ?= ar
RANLIB      ?= ranlib
CSTD        ?= -std=c11

TINYCC_DIR  ?= tinycc

OPTFLAGS    ?= -O2 -g
WARNFLAGS   ?= -Wall -Wextra -Wno-unused-parameter
PICFLAGS    ?= -fPIC
CPPFLAGS    ?=
CFLAGS      ?= $(CSTD) $(OPTFLAGS) $(WARNFLAGS) $(PICFLAGS) $(CPPFLAGS)
LDFLAGS     ?=
LIBS        ?= -lm -ldl

# rpath for convenience (optional)
LDFLAGS     += -Wl,-rpath,'$$ORIGIN' -Wl,-rpath,$(PREFIX)/lib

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
TCCDIRSTD   ?= $(PREFIX)/lib/tcc      # tccdir for includes + libtcc1-*.a

# Versioned SONAME
SO_MAJOR := 0
SO_NAME  := libtcc.so.$(SO_MAJOR)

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
            $(TINYCC_DIR)/i386-asm.c \
            $(TINYCC_DIR)/tccpe.c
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
all: libtcc.so libtcc.a

# ---- config.h generation ----------------------------------------------------
$(TINYCC_DIR)/config.h: $(TINYCC_DIR)/configure
	@echo ">> running ./configure (once) to generate config.h"
	cd "$(TINYCC_DIR)" && ./configure --prefix=$(PREFIX) --enable-cross=no >/dev/null

# ---- tccdefs_.h (quoted string) generation ----------------------------------
TCCDEFS_BIN = ./c2str
TCCDEFS_SRC = $(TINYCC_DIR)/include/tccdefs.h
TCCDEFS_OUT = $(TINYCC_DIR)/tccdefs_.h

$(TCCDEFS_BIN): c2str.c
	$(CC) -o $@ $<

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
libtcc.so: CFLAGS += -fPIC
libtcc.so: $(LIB_OBJS)
	$(CC) -shared -Wl,-soname,$(SO_NAME) -o $@ $^ $(LDFLAGS) $(LIBS)

# ---- tiny runtime (libtcc1-<arch>.a) for JIT --------------------------------
# Minimal set for x86_64; extend if you need other arches
RTLIB_DIR := rtlib
LIBTCC1   := $(RTLIB_DIR)/libtcc1-$(TARGET).a
RT_OBJS   := $(RTLIB_DIR)/libtcc1.o $(RTLIB_DIR)/va_list.o

ifeq ($(TARGET),x86_64)
  RT_OBJS += $(RTLIB_DIR)/alloca86_64.o $(RTLIB_DIR)/alloca86_64-bt.o
endif
ifneq ($(shell uname -s),Darwin)
  RT_OBJS += $(RTLIB_DIR)/bcheck.o
endif

$(RTLIB_DIR):
	mkdir -p $@

# C runtime bits
$(RTLIB_DIR)/%.o: $(TINYCC_DIR)/lib/%.c | $(RTLIB_DIR)
	$(CC) -c $< -o $@ -O2 -fno-stack-protector

# ASM runtime bits
$(RTLIB_DIR)/%.o: $(TINYCC_DIR)/lib/%.S | $(RTLIB_DIR)
	$(CC) -c $< -o $@

$(LIBTCC1): $(RT_OBJS)
	$(AR) rcs $@ $^

# ---- install ----------------------------------------------------------------
install: libtcc.so libtcc.a $(LIBTCC1)
	@echo ">> installing to $(PREFIX)"
	mkdir -p $(LIBDIR) $(INCLUDEDIR) $(TCCDIRSTD)/include
	install -m 755 libtcc.so $(LIBDIR)/$(SO_NAME)
	ln -sf $(SO_NAME) $(LIBDIR)/libtcc.so
	install -m 644 libtcc.a  $(LIBDIR)/
	install -m 644 $(TINYCC_DIR)/libtcc.h  $(INCLUDEDIR)/
	cp -r $(TINYCC_DIR)/include/. $(TCCDIRSTD)/include/
	install -m 644 $(LIBTCC1) $(TCCDIRSTD)/
	@echo ">> done. Hint: run 'ldconfig' (Linux) or set LD_LIBRARY_PATH=$(LIBDIR)"

# ---- housekeeping -----------------------------------------------------------
clean:
	@rm -f $(LIB_OBJS) libtcc.so libtcc.a
	@rm -f $(TCCDEFS_BIN) $(TCCDEFS_OUT)
	@rm -rf $(RTLIB_DIR)
	@rm -f *~ */*~
	@echo ">> cleaned"

.PHONY: all install clean
