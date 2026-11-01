# SPDX-FileCopyrightText: 2025-2026 Miriam Ruiz <miriam@debian.org>
# SPDX-License-Identifier: LGPL-2.1-or-later OR MIT
# Part of pytccgit: https://github.com/inniyah/pytccgit
import ctypes as c
import gc
import logging

import pytest

from conftest import make_jit

FILL_FF = b"""
#include <stdint.h>
#include <stddef.h>
size_t build(uint32_t can_id, uint8_t *buf, size_t len) {
    (void)can_id;
    for (size_t i = 0; i < len; ++i) buf[i] = 0xFF;
    return len;
}
"""


def compiled(src, *opts):
    j = make_jit(*opts)
    j.compile_string(src)
    j.relocate()
    return j


# ---- fast path ----------------------------------------------------------------

def test_fast_build_fills_buffer(jit):
    jit.compile_string(FILL_FF)
    jit.relocate()
    build = jit.fast_build("build")
    p = bytearray([0x11, 0x22, 0x33, 0x44, 0xAA, 0xBB, 0x00, 0x00])
    for _ in range(3):
        assert build(0x123, p) == 8
        assert p == b"\xff" * 8
    assert jit.fast_build("build") is build  # cached


def test_fast_build_empty_and_readonly_buffers(jit):
    jit.compile_string(FILL_FF)
    jit.relocate()
    build = jit.fast_build()
    assert build(1, bytearray()) == 0
    with pytest.raises((BufferError, ValueError)):
        build(1, b"readonly")


def test_fast_build_returns_full_size_t(jit):
    jit.compile_string(b"""
        #include <stdint.h>
        #include <stddef.h>
        size_t build(uint32_t id, uint8_t *b, size_t n) { return (size_t)1 << 40; }
    """)
    jit.relocate()
    assert jit.fast_build()(0, bytearray(1)) == 1 << 40


# ---- symbols ------------------------------------------------------------------

def test_symbol_lookup(jit):
    jit.compile_string(FILL_FF)
    jit.relocate()
    assert "build" in jit
    assert b"build" in jit
    assert "nope" not in jit
    assert jit["build"] == jit.addr("build") == jit.addr(b"build") > 0
    assert jit.get("nope") is None
    with pytest.raises(KeyError):
        jit.addr("nope")


def test_lookup_before_relocate_raises(jit):
    jit.compile_string(FILL_FF)
    with pytest.raises(RuntimeError, match="relocate"):
        jit.addr("build")


# ---- ctypes interop -------------------------------------------------------------

class Frame(c.Structure):
    _fields_ = [("id", c.c_uint32), ("data", c.c_uint8 * 8), ("len", c.c_size_t)]


def test_struct_roundtrip(jit):
    jit.compile_string(b"""
        #include <stdint.h>
        #include <stddef.h>
        typedef struct { uint32_t id; uint8_t data[8]; size_t len; } frame_t;
        int fill(frame_t *f, uint32_t id) {
            f->id = id;
            for (size_t i = 0; i < 8 && i < f->len; ++i) f->data[i] = (uint8_t)i;
            return (int)f->len;
        }
        int consume(const frame_t *f) { return (int)(f->id ^ (f->len & 0xFF)); }
    """)
    jit.relocate()
    fill = jit.func("fill", c.c_int, c.POINTER(Frame), c.c_uint32)
    consume = jit.func("consume", c.c_int, c.POINTER(Frame))
    f = Frame(0, (c.c_uint8 * 8)(), 8)
    assert fill(c.byref(f), 0x123) == 8
    assert list(f.data) == list(range(8))
    assert consume(c.byref(f)) == 0x123 ^ 8


class View(c.Structure):
    _fields_ = [("id", c.c_uint32), ("data", c.POINTER(c.c_uint8)), ("len", c.c_size_t)]


CB = c.CFUNCTYPE(c.c_int, c.POINTER(View))


def test_python_callback_as_argument(jit):
    jit.compile_string(b"""
        #include <stdint.h>
        #include <stddef.h>
        typedef struct { uint32_t id; uint8_t *data; size_t len; } view_t;
        typedef int (*cb_t)(view_t *);
        int process(view_t *v, cb_t cb) {
            for (size_t i = 0; i < v->len; ++i) v->data[i] ^= (uint8_t)(v->id + i);
            return cb(v);
        }
    """)
    jit.relocate()
    process = jit.func("process", c.c_int, c.POINTER(View), CB)
    cb = jit.keep("py_cb", CB(lambda vp: sum(vp.contents.data[i] for i in range(vp.contents.len))))

    buf = bytearray(b"\x11\x22\x33\x44\x55\x66\x77\x88")
    arr = jit.u8_buffer(buf)
    expected = bytes(b ^ ((0x123 + i) & 0xFF) for i, b in enumerate(buf))
    ret = process(c.byref(View(0x123, arr, len(buf))), cb)
    assert bytes(buf) == expected
    assert ret == sum(expected)


def test_add_callback_and_safe_callback():
    j = make_jit()
    j.add_callback("twice", c.c_int, [c.c_int], lambda x: 2 * x)
    j.add_callback_safe("boom", c.c_int, [c.c_int], lambda x: 1 // 0, errval=-7)
    j.compile_string(b"""
        extern int twice(int); extern int boom(int);
        int run(int x) { return twice(x) + boom(x); }
    """)
    j.relocate()
    assert j.func("run", c.c_int, c.c_int)(5) == 10 - 7
    assert "ZeroDivisionError" in j.last_error()


def test_u8_buffer_pins_bytearray():
    buf = bytearray(4)
    arr = make_jit().u8_buffer(buf)
    with pytest.raises(BufferError):
        buf.extend(b"xx")  # cannot resize while pinned
    del arr
    buf.extend(b"xx")


# ---- libtcc1 runtime ------------------------------------------------------------

def test_runtime_helpers_are_linked(jit):
    # On x86_64 this conversion needs __fixunsxfdi from libtcc1.
    jit.compile_string(b"unsigned long long f(long double x) { return x; }")
    jit.relocate()
    assert jit.func("f", c.c_ulonglong, c.c_longdouble)(1e18) == 10**18


@pytest.mark.parametrize("src", [
    # <stdatomic.h> -> __atomic_* helpers (atomic.S / stdatomic.c)
    b"""#include <stdatomic.h>
        int f(void) { static _Atomic int x = 40; atomic_fetch_add(&x, 2); return atomic_load(&x); }""",
    b"""#include <stdatomic.h>
        #include <stdint.h>
        int f(void) { _Atomic uint64_t v = 5; uint64_t e = 5;
                      return atomic_compare_exchange_strong(&v, &e, 42) ? (int)v : -1; }""",
    # __builtin_* bit helpers (builtin.c)
    b"int f(void) { return __builtin_clz(1u) + __builtin_popcount(0xFFu) + 3; }",
    # alloca (alloca.S)
    b"""#include <alloca.h>
        int f(void) { volatile char *p = alloca(42); int s = 0;
                      for (int i = 0; i < 42; ++i) { p[i] = 1; s += p[i]; } return s; }""",
    # va_arg (va_list.c on x86_64, which references abort())
    b"""#include <stdarg.h>
        static int sum(int n, ...) { va_list ap; va_start(ap, n); int s = 0;
                                     while (n--) s += va_arg(ap, int); va_end(ap); return s; }
        int f(void) { return sum(3, 40, 1, 1); }""",
], ids=["atomic_int", "atomic_cas_u64", "bit_builtins", "alloca", "va_arg"])
def test_runtime_features(src):
    j = make_jit()
    j.compile_string(src)
    j.relocate()
    assert j.func("f", c.c_int)() == 42


# ---- logging ------------------------------------------------------------------------

def test_logging_bridge(caplog):
    logger = logging.getLogger("my_c_logger")
    j = make_jit()
    j.enable_logging(logger)
    j.compile_string(b"""
        extern void log_error(const char*); extern void log_warning(const char*);
        extern void log_info(const char*);  extern void log_debug(const char*);
        void run(void) { log_error("E"); log_warning("W"); log_info("I"); log_debug("D"); }
    """)
    j.relocate()
    with caplog.at_level(logging.DEBUG, logger="my_c_logger"):
        j.func("run", None)()
    assert [(r.levelname, r.message) for r in caplog.records] == [
        ("ERROR", "E"), ("WARNING", "W"), ("INFO", "I"), ("DEBUG", "D")]


# ---- diagnostics and lifecycle (these used to segfault or exit) -----------------

def test_compile_error_reports_all_messages(jit):
    with pytest.raises(RuntimeError) as ei:
        jit.compile_string("int f(void) { return x + y; }")
    assert "'x' undeclared" in str(ei.value)
    assert jit.last_error() is not None


def test_last_error_with_warnings_does_not_crash():
    j = make_jit("-Wall")
    j.compile_string("int g(void) { int *p = 3; return 0; }")
    assert j.last_error() is not None
    assert j.messages


def test_invalid_option_raises():
    with pytest.raises(RuntimeError, match="invalid tcc option"):
        make_jit("--no-such-option")


def test_relocate_twice_raises_instead_of_exiting(jit):
    jit.compile_string(FILL_FF)
    jit.relocate()
    with pytest.raises(RuntimeError, match="already relocated"):
        jit.relocate()
    with pytest.raises(RuntimeError, match="already relocated"):
        jit.compile_string("int x;")


def test_use_after_close_raises():
    j = compiled(FILL_FF)
    build = j.fast_build()
    j.close()
    assert j.closed
    with pytest.raises(ValueError, match="closed"):
        j.has("build")
    with pytest.raises(ValueError, match="closed"):
        build(1, bytearray(4))


def test_functions_keep_jit_alive():
    build = compiled(FILL_FF).fast_build()
    f = compiled(b"int seven(void) { return 7; }").func("seven", c.c_int)
    gc.collect()
    assert build(1, bytearray(3)) == 3
    assert f() == 7
