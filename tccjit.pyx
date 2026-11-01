# cython: language_level=3, boundscheck=False, cdivision=True
# SPDX-FileCopyrightText: 2025-2026 Miriam Ruiz <miriam@debian.org>
# SPDX-License-Identifier: LGPL-2.1-or-later OR MIT
# Part of pytccgit: https://github.com/inniyah/pytccgit
#
# NOTE: wraparound=False is deliberately NOT set at module level: it turns any
# negative index on a list (e.g. msgs[-1]) into an out-of-bounds read.
"""
tccjit — minimal, fast libtcc wrapper to compile C code in memory.

Typical usage::

    with TccJIT(options=["-nostdlib"], runtime="rtlib/libtcc1.a") as jit:
        jit.add_include_path("tinycc/include")
        jit.compile_string(src)
        jit.relocate()
        build = jit.fast_build("build")      # size_t build(uint32_t, uint8_t*, size_t)
        f = jit.func("f", ctypes.c_int, ctypes.c_int)   # any signature via ctypes

Function objects keep their TccJIT alive. Calling them after close() raises
ValueError (fast_build) or is undefined behaviour (ctypes, which cannot check
it); do not call close() while they are still in use.
"""

from libc.stdint cimport uint8_t, uint32_t, uintptr_t
from libc.string cimport memcpy, memset, memmove, memcmp, strlen
from libc.stdlib cimport abort
from cpython.bytes cimport PyBytes_FromStringAndSize

import ctypes
import logging
import os

# --- libtcc core API ---------------------------------------------------------
cdef extern from "libtcc.h":
    ctypedef struct TCCState:
        pass

    enum: TCC_OUTPUT_MEMORY

    ctypedef void TCCErrorFunc(void *opaque, const char *msg) noexcept nogil

    TCCState *tcc_new()
    void tcc_delete(TCCState *s)
    void tcc_set_lib_path(TCCState *s, const char *path)
    void tcc_set_error_func(TCCState *s, void *error_opaque, TCCErrorFunc *error_func)
    int  tcc_set_options(TCCState *s, const char *str)

    int  tcc_add_include_path(TCCState *s, const char *pathname)
    int  tcc_add_sysinclude_path(TCCState *s, const char *pathname)
    void tcc_define_symbol(TCCState *s, const char *sym, const char *value)
    void tcc_undefine_symbol(TCCState *s, const char *sym)

    int  tcc_compile_string(TCCState *s, const char *buf)
    int  tcc_add_file(TCCState *s, const char *filename)

    int  tcc_set_output_type(TCCState *s, int output_type)
    int  tcc_add_library_path(TCCState *s, const char *pathname)
    int  tcc_add_library(TCCState *s, const char *libraryname)
    int  tcc_add_symbol(TCCState *s, const char *name, const void *val)

    void *tcc_get_symbol(TCCState *s, const char *name)

# Shim independiente de la ABI (tcc_relocate con 1 o 2 argumentos)
cdef extern from "tcc_compat.h":
    int tcc_relocate_compat(TCCState *s)

# Fast-path CAN signature. noexcept: otherwise Cython re-acquires the GIL after
# every call to check whether an exception was raised.
ctypedef size_t (*build_fn_t)(uint32_t, uint8_t*, size_t) noexcept nogil


cdef class TccJIT


# --- helpers -----------------------------------------------------------------
cdef bytes _symname(object name):
    if isinstance(name, str):
        return (<str>name).encode()
    if isinstance(name, (bytes, bytearray)):
        return bytes(name)
    raise TypeError("name must be str or bytes")


cdef str _decode(const char *msg):
    return PyBytes_FromStringAndSize(msg, strlen(msg)).decode("utf-8", "replace")


# --- libtcc error/warning callback -------------------------------------------
cdef void _tcc_err_cb(void *opaque, const char *msg) noexcept nogil:
    if opaque == NULL or msg == NULL:
        return
    with gil:
        try:
            (<TccJIT>opaque)._msgs.append(_decode(msg))
        except Exception:
            pass


# --- logging bridge (C -> Python logging) ------------------------------------
# Module-global because the C functions receive no context: the last call to
# enable_logging() selects the logger for every instance.
cdef object _py_logger = None

cdef void _emit_log(int level, const char *msg) noexcept nogil:
    if msg == NULL:
        return
    with gil:
        try:
            logger = _py_logger if _py_logger is not None else logging.getLogger("tccjit.c")
            logger.log(level, _decode(msg))
        except Exception:
            pass

cdef void _log_error  (const char *msg) noexcept nogil: _emit_log(40, msg)
cdef void _log_warning(const char *msg) noexcept nogil: _emit_log(30, msg)
cdef void _log_info   (const char *msg) noexcept nogil: _emit_log(20, msg)
cdef void _log_debug  (const char *msg) noexcept nogil: _emit_log(10, msg)


# --- fast path: size_t build(uint32_t id, uint8_t *buf, size_t len) ----------
cdef class _CBuildFunc:
    cdef build_fn_t fn
    cdef TccJIT owner          # keeps the JIT code alive
    cdef readonly str name

    @staticmethod
    cdef _CBuildFunc create(TccJIT owner, void *p, str name):
        cdef _CBuildFunc o = _CBuildFunc.__new__(_CBuildFunc)
        o.fn = <build_fn_t>p
        o.owner = owner
        o.name = name
        return o

    def __call__(self, uint32_t can_id, buf):
        if self.owner.S == NULL:
            raise ValueError(f"TccJIT is closed; cannot call {self.name!r}")
        cdef unsigned char[::1] mv = buf      # requires a writable, contiguous buffer
        cdef size_t n = mv.shape[0]
        cdef unsigned char *data = NULL
        cdef size_t ret
        if n:
            data = &mv[0]
        with nogil:
            ret = self.fn(can_id, data, n)
        return ret

    def __repr__(self):
        return f"<tccjit fast_build {self.name!r}>"


# =============================================================================
#                                   TccJIT
# =============================================================================
cdef class TccJIT:
    """
    libtcc wrapper with in-memory output.

    Parameters:
      lib_path         tcc directory (CONFIG_TCCDIR) if tcc is not installed
      include_dirs     user include paths
      sysinclude_dirs  system include paths
      options          command-line style options ("-nostdlib", "-Wall", ...)
      runtime          path to libtcc1.a, linked in relocate(). Required with
                       -nostdlib if the code needs runtime helpers (long double
                       conversions, 64-bit division on 32-bit targets, alloca...)
    """
    cdef TCCState *S
    cdef list  _msgs          # errors/warnings reported by libtcc
    cdef dict  _keepalive     # CFUNCTYPE callbacks and other objects to keep alive
    cdef dict  _fast          # fast_build cache
    cdef bint  _relocated
    cdef bytes _runtime

    def __cinit__(self, lib_path=None, include_dirs=(), sysinclude_dirs=(),
                  options=(), runtime=None):
        self._msgs = []
        self._keepalive = {}
        self._fast = {}
        self._relocated = False
        self._runtime = os.fsencode(runtime) if runtime is not None else None

        self.S = tcc_new()
        if self.S == NULL:
            raise MemoryError("tcc_new failed")
        # Register the callback first so option errors are captured too.
        tcc_set_error_func(self.S, <void*>self, _tcc_err_cb)

        if lib_path:
            tcc_set_lib_path(self.S, os.fsencode(lib_path))
        # Options go BEFORE tcc_set_output_type (as tcc.c does): some of them,
        # such as -Wl,-nostdlib, only take effect if applied first.
        self.options(*options)
        if tcc_set_output_type(self.S, TCC_OUTPUT_MEMORY) != 0:
            self._raise("tcc_set_output_type failed", 0)
        for p in include_dirs:
            self.add_include_path(p)
        for p in sysinclude_dirs:
            self.add_sysinclude_path(p)

        # libc functions that compiled code or the libtcc1 runtime may reference
        # implicitly (e.g. va_arg on x86_64 calls abort()); needed with -nostdlib.
        tcc_add_symbol(self.S, b"memcpy",  <void*>memcpy)
        tcc_add_symbol(self.S, b"memset",  <void*>memset)
        tcc_add_symbol(self.S, b"memmove", <void*>memmove)
        tcc_add_symbol(self.S, b"memcmp",  <void*>memcmp)
        tcc_add_symbol(self.S, b"abort",   <void*>abort)
        # If anything above raises, __dealloc__ still frees self.S.

    def __dealloc__(self):
        if self.S != NULL:
            tcc_delete(self.S)
            self.S = NULL

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()

    def close(self):
        """Free the tcc state. Function objects obtained from it become invalid."""
        if self.S != NULL:
            tcc_delete(self.S)
            self.S = NULL
        self._keepalive.clear()
        self._fast.clear()

    @property
    def closed(self):
        return self.S == NULL

    @property
    def relocated(self):
        return bool(self._relocated)

    # ---- state checks -----------------------------------------------------------
    cdef TCCState* _state(self) except NULL:
        if self.S == NULL:
            raise ValueError("TccJIT is closed")
        return self.S

    cdef TCCState* _building(self) except NULL:
        cdef TCCState *s = self._state()
        if self._relocated:
            raise RuntimeError("TccJIT is already relocated; create a new instance")
        return s

    cdef TCCState* _linked(self) except NULL:
        cdef TCCState *s = self._state()
        if not self._relocated:
            raise RuntimeError("call relocate() before looking up symbols")
        return s

    # ---- diagnostics ------------------------------------------------------------
    cdef int _raise(self, str what, Py_ssize_t start) except -1:
        """Raise RuntimeError with the libtcc messages emitted since `start`."""
        new = self._msgs[start:]
        if new:
            raise RuntimeError(what + ":\n" + "\n".join(new))
        raise RuntimeError(what)

    @property
    def messages(self):
        """Copy of every error/warning reported by libtcc."""
        return list(self._msgs)

    def last_error(self):
        cdef Py_ssize_t n = len(self._msgs)
        return self._msgs[n - 1] if n else None

    def clear_messages(self):
        self._msgs.clear()

    # ---- configuration ----------------------------------------------------------
    def options(self, *opts):
        cdef TCCState *s = self._building()
        cdef Py_ssize_t start
        for o in opts:
            start = len(self._msgs)
            if tcc_set_options(s, (<str?>o).encode()) < 0:
                self._raise(f"invalid tcc option {o!r}", start)

    def add_include_path(self, path):
        if tcc_add_include_path(self._building(), os.fsencode(path)) != 0:
            raise RuntimeError(f"tcc_add_include_path({path!r}) failed")

    def add_sysinclude_path(self, path):
        if tcc_add_sysinclude_path(self._building(), os.fsencode(path)) != 0:
            raise RuntimeError(f"tcc_add_sysinclude_path({path!r}) failed")

    def add_library_path(self, path):
        if tcc_add_library_path(self._building(), os.fsencode(path)) != 0:
            raise RuntimeError(f"tcc_add_library_path({path!r}) failed")

    def add_library(self, name: str):
        """Same as -lname. Call it after compiling the code that needs it."""
        cdef Py_ssize_t start = len(self._msgs)
        if tcc_add_library(self._building(), name.encode()) != 0:
            self._raise(f"tcc_add_library({name!r}) failed", start)

    def add_file(self, path):
        """Add a .c, .o, .a or .so file to the link."""
        cdef Py_ssize_t start = len(self._msgs)
        if tcc_add_file(self._building(), os.fsencode(path)) != 0:
            self._raise(f"tcc_add_file({path!r}) failed", start)

    def define(self, sym: str, value: str | None = None):
        cdef TCCState *s = self._building()
        if value is None:
            tcc_define_symbol(s, sym.encode(), NULL)
        else:
            tcc_define_symbol(s, sym.encode(), (<str?>value).encode())

    def undef(self, sym: str):
        tcc_undefine_symbol(self._building(), sym.encode())

    def add_symbol(self, name, addr):
        """Expose an address (int) as a C symbol. Must be done before relocate()."""
        cdef TCCState *s = self._building()
        cdef void *ptr = <void*><uintptr_t>addr
        if tcc_add_symbol(s, _symname(name), ptr) != 0:
            raise RuntimeError(f"tcc_add_symbol({name!r}) failed")

    def add_callback(self, name: str, restype, argtypes, pyfunc):
        """
        Expose a Python callable as a C symbol:
            jit.add_callback("on_frame", ctypes.c_int, [ctypes.c_void_p], pyfunc)
        """
        c_cb = ctypes.CFUNCTYPE(restype, *argtypes)(pyfunc)
        self.add_symbol(name, ctypes.cast(c_cb, ctypes.c_void_p).value)
        self._keepalive[("callback", name)] = c_cb
        return c_cb

    def add_callback_safe(self, name: str, restype, argtypes, pyfunc, errval=-1):
        """Like add_callback, but catches exceptions and returns `errval`."""
        msgs = self._msgs
        def wrapper(*args):
            try:
                return pyfunc(*args)
            except Exception as e:
                msgs.append(f"callback {name} error: {e!r}")
                return None if restype is None else errval
        return self.add_callback(name, restype, argtypes, wrapper)

    def enable_logging(self, logger=None):
        """
        Make these available to compiled code:
            extern void log_error  (const char*);
            extern void log_warning(const char*);
            extern void log_info   (const char*);
            extern void log_debug  (const char*);
        The logger is module-global (it affects every instance).
        """
        global _py_logger
        cdef TCCState *s = self._building()
        _py_logger = logger
        if tcc_add_symbol(s, b"log_error",   <void*>_log_error)   != 0 or \
           tcc_add_symbol(s, b"log_warning", <void*>_log_warning) != 0 or \
           tcc_add_symbol(s, b"log_info",    <void*>_log_info)    != 0 or \
           tcc_add_symbol(s, b"log_debug",   <void*>_log_debug)   != 0:
            raise RuntimeError("tcc_add_symbol(log_*) failed")

    # ---- compilation ------------------------------------------------------------
    def compile_string(self, src):
        cdef TCCState *s = self._building()
        cdef bytes b = bytes(src) if isinstance(src, (bytes, bytearray)) else (<str?>src).encode()
        cdef Py_ssize_t start = len(self._msgs)
        if tcc_compile_string(s, b) != 0:
            self._raise("tcc_compile_string failed", start)

    def compile_file(self, path):
        with open(path, "rb") as f:
            self.compile_string(f.read())

    def relocate(self):
        # _building() rejects a second call: libtcc calls exit() if
        # tcc_relocate() is called twice, which would kill the interpreter.
        cdef TCCState *s = self._building()
        cdef Py_ssize_t start = len(self._msgs)
        if self._runtime is not None:
            # Added after compiling so the archive resolves what is missing.
            if tcc_add_file(s, self._runtime) != 0:
                self._raise(f"cannot add runtime {self._runtime.decode(errors='replace')!r}", start)
        if tcc_relocate_compat(s) != 0:
            self._raise("tcc_relocate failed", start)
        self._relocated = True

    # ---- symbols ----------------------------------------------------------------
    def has(self, name) -> bool:
        return tcc_get_symbol(self._linked(), _symname(name)) != NULL

    def __contains__(self, name):
        return self.has(name)

    def addr(self, name) -> int:
        """Raw address of a compiled symbol."""
        cdef void *p = tcc_get_symbol(self._linked(), _symname(name))
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found")
        return <uintptr_t>p

    def __getitem__(self, name):
        """jit['sym'] -> address (int). To call it, use func() or fast_build()."""
        return self.addr(name)

    def get(self, name, default=None):
        try:
            return self.addr(name)
        except KeyError:
            return default

    def keep(self, name, obj):
        """Keep `obj` alive as long as this instance (or until close())."""
        self._keepalive[name] = obj
        return obj

    def as_function(self, name, restype, argtypes):
        """ctypes callable for any signature. Keeps this TccJIT alive."""
        fn = ctypes.CFUNCTYPE(restype, *argtypes)(self.addr(name))
        fn._tccjit_owner = self
        return fn

    def func(self, name, restype, *argtypes):
        """Shortcut: jit.func("f", c_int, c_int, c_void_p). Use restype=None for void."""
        return self.as_function(name, restype, argtypes)

    def fast_build(self, name="build"):
        """Optimized callable for size_t name(uint32_t id, uint8_t *buf, size_t len)."""
        cdef bytes key = _symname(name)
        cached = self._fast.get(key)
        if cached is not None:
            return cached
        cdef void *p = tcc_get_symbol(self._linked(), key)
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found")
        cb = _CBuildFunc.create(self, p, key.decode("utf-8", "replace"))
        self._fast[key] = cb
        return cb

    # ---- pointers / buffers -----------------------------------------------------
    @staticmethod
    def view_from_address(addr: int, nbytes: int) -> memoryview:
        """
        Writable memoryview over raw C memory. It does NOT keep that memory
        alive: the caller must ensure it stays valid.
        """
        if addr == 0:
            raise ValueError("NULL address")
        if nbytes < 0:
            raise ValueError("nbytes must be >= 0")
        return memoryview((ctypes.c_ubyte * nbytes).from_address(addr))

    @staticmethod
    def u8_buffer(obj):
        """
        Return a ctypes c_ubyte array sharing memory with `obj` that keeps it
        pinned (a bytearray cannot be resized while the array exists).
        Address: ctypes.addressof(arr); size: len(arr).
        """
        mv = memoryview(obj)
        if mv.readonly:
            raise ValueError("need a writable buffer")
        if not mv.c_contiguous:
            raise ValueError("need a C-contiguous buffer")
        mv = mv.cast("B")
        return (ctypes.c_ubyte * mv.nbytes).from_buffer(mv)

    @staticmethod
    def as_u8_ptr(obj):
        """POINTER(c_uint8) to `obj`; the pointer keeps the buffer pinned."""
        return ctypes.cast(TccJIT.u8_buffer(obj), ctypes.POINTER(ctypes.c_uint8))
