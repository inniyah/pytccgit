# distutils: language = c
# cython: language_level=3, boundscheck=False, wraparound=False, cdivision=True

from libc.stdint          cimport uint64_t, uint32_t, uint16_t, uint8_t, uintptr_t
from libc.stdint          cimport int64_t, int32_t, int16_t, int8_t, intptr_t
from libc.stdlib          cimport calloc, malloc, free
from libc.string          cimport memset, strcmp, memcpy, memcmp, memmove, strlen
from libc.stdio           cimport printf

from cpython.mem          cimport PyMem_Malloc, PyMem_Realloc, PyMem_Free
from cpython.bytes        cimport PyBytes_FromStringAndSize

from cython               cimport bint

# --- Python imports ----------------------------------------------------------
import ctypes
import logging

# --- libtcc core API ---------------------------------------------------------
cdef extern from "libtcc.h":
    ctypedef struct TCCState: pass

    TCCState *tcc_new()
    void      tcc_delete(TCCState *s)

    void tcc_set_lib_path(TCCState *s, const char *path)
    int  tcc_set_options(TCCState *s, const char *str)

    int  tcc_add_include_path(TCCState *s, const char *pathname)
    int  tcc_add_sysinclude_path(TCCState *s, const char *pathname)

    void tcc_define_symbol(TCCState *s, const char *sym, const char *value)
    void tcc_undefine_symbol(TCCState *s, const char *sym)

    int  tcc_set_output_type(TCCState *s, int output_type)
    int  tcc_add_library_path(TCCState *s, const char *pathname)
    int  tcc_add_library(TCCState *s, const char *libraryname)
    int  tcc_add_symbol(TCCState *s, const char *name, const void *val)

    int  tcc_compile_string(TCCState *s, const char *buf)
    void *tcc_get_symbol(TCCState *s, const char *name)

    ctypedef void TCCErrorFunc(void *opaque, const char *msg)
    void tcc_set_error_func(TCCState *s, void *error_opaque, TCCErrorFunc *error_func)

# ABI-agnostic relocate shim (handles old/new libtcc ABI)
cdef extern from "tcc_compat.h":
    int tcc_relocate_compat(TCCState *s)

# constants we use
cdef int TCC_OUTPUT_MEMORY = 1

# CAN fast-path C signature
ctypedef size_t (*build_fn_t)(uint32_t, uint8_t*, size_t) nogil

# --- forward declare class so callbacks can cast it --------------------------
cdef class TccJIT

# --- libtcc error callback (noexcept/nogil; stores utf-8 text into self._msgs)
cdef void _tcc_err_cb(void *opaque, const char *msg) noexcept nogil:
    if msg == NULL:
        return
    with gil:
        try:
            o = <TccJIT>opaque
            if o is not None and o._msgs is not None:
                # defensive decode
                b = PyBytes_FromStringAndSize(msg, strlen(msg))
                o._msgs.append((<object>b).decode('utf-8', 'replace'))
        except:
            pass

# --- internal fast callable for the CAN prototype ----------------------------
cdef class _CBuildFunc:
    cdef build_fn_t fn

    def __cinit__(self):
        self.fn = NULL

    @staticmethod
    cdef _CBuildFunc from_ptr(void* p):
        cdef _CBuildFunc o = _CBuildFunc.__new__(_CBuildFunc)
        o.fn = <build_fn_t>p
        return o

    def __call__(self, unsigned int can_id, buf):
        cdef unsigned char[::1] mv = buf
        cdef size_t n = mv.shape[0]
        cdef unsigned char* data = &mv[0] if n else NULL
        cdef build_fn_t f = self.fn
        cdef size_t ret
        with nogil:
            ret = f(<uint32_t>can_id, data, n)
        return <int>ret

# --- Python logging bridge ----------------------------------------------------
cdef object _py_logger = None  # optional user-supplied logger, else default

cdef inline void _emit_log(int level, const char* msg) noexcept nogil:
    with gil:
        try:
            logger = _py_logger if _py_logger is not None else logging.getLogger("tccjit.c")
            py_msg = (<bytes>msg).decode('utf-8', 'replace')
            logger.log(level, py_msg)
        except Exception:
            pass

cdef void _log_error   (const char* msg) noexcept nogil: _emit_log(40, msg)  # logging.ERROR
cdef void _log_warning (const char* msg) noexcept nogil: _emit_log(30, msg)  # logging.WARNING
cdef void _log_info    (const char* msg) noexcept nogil: _emit_log(20, msg)  # logging.INFO
cdef void _log_debug   (const char* msg) noexcept nogil: _emit_log(10, msg)  # logging.DEBUG


# =============================================================================
#                                   TccJIT
# =============================================================================
cdef class TccJIT:
    """
    Minimal, fast libtcc wrapper:

      Setup
        - add_include_path(), add_sysinclude_path(), add_library_path(), add_library()
        - define()/undef(), add_symbol(), add_callback()/add_callback_safe()
        - enable_logging()

      Build
        - compile_string()/compile_file()
        - relocate()

      Interop
        - func(name, restype, *argtypes) -> ctypes callable (generic)
        - fast_build(name="build")        -> optimized CAN fast path
        - addr(name) -> int (raw addr), has(name) -> bool
    """
    cdef TCCState* S
    cdef dict  _registry          # cache for helpers (e.g., fast_build)
    cdef list  _msgs              # last errors/warnings reported by libtcc
    cdef dict  _keepalive         # keep CFUNCTYPE and buffers alive

    def __cinit__(self,
                  lib_path: str = "",
                  include_dirs=(),
                  sysinclude_dirs=(),
                  options=()):
        self.S = tcc_new()
        if self.S == NULL:
            raise MemoryError("tcc_new failed")

        if lib_path:
            tcc_set_lib_path(self.S, lib_path.encode())

        if tcc_set_output_type(self.S, TCC_OUTPUT_MEMORY) != 0:
            tcc_delete(self.S); self.S = NULL
            raise RuntimeError("tcc_set_output_type failed")

        for p in include_dirs:
            tcc_add_include_path(self.S, (<str>p).encode())
        for p in sysinclude_dirs:
            tcc_add_sysinclude_path(self.S, (<str>p).encode())
        for opt in options:
            tcc_set_options(self.S, (<str>opt).encode())

        # Preload common libc helpers the compiler may emit implicitly
        tcc_add_symbol(self.S, b"memcpy",  <void*>memcpy)
        tcc_add_symbol(self.S, b"memset",  <void*>memset)
        tcc_add_symbol(self.S, b"memmove", <void*>memmove)
        tcc_add_symbol(self.S, b"memcmp",  <void*>memcmp)

        self._registry = {}
        self._msgs = []
        tcc_set_error_func(self.S, <void*>self, _tcc_err_cb)

        self._keepalive = {}   # name -> CFUNCTYPE instance, buffers, etc.

    def __dealloc__(self):
        if self.S != NULL:
            tcc_delete(self.S)
            self.S = NULL

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()

    def close(self):
        if self.S != NULL:
            tcc_delete(self.S)
            self.S = NULL
        self._keepalive.clear()

    def __contains__(self, name):
        """Support:  'symbol' in jit"""
        cdef bytes key
        if isinstance(name, (bytes, bytearray)):
            key = bytes(name)
        elif isinstance(name, str):
            key = (<str>name).encode()
        else:
            raise TypeError("name must be str or bytes")
        return tcc_get_symbol(self.S, key) != NULL

    def __getitem__(self, name):
        """Registry access: jit['symbol'] -> callable"""
        cdef bytes key
        if isinstance(name, (bytes, bytearray)):
            key = bytes(name)
        elif isinstance(name, str):
            key = (<str>name).encode()
        else:
            raise TypeError("name must be str or bytes")

        cdef object cached = self._registry.get(name, None)
        if cached is not None:
            return cached

        cdef void* p = tcc_get_symbol(self.S, key)
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found — did you call relocate()?")

        cdef _CBuildFunc cb = _CBuildFunc.from_ptr(p)
        self._registry[name] = cb
        return cb

    def get(self, name: str, default=None):
        try: return self[name]
        except KeyError: return default

    def addr(self, name) -> int:
        """Return raw address of a compiled symbol."""
        cdef bytes key
        if isinstance(name, (bytes, bytearray)):
            key = bytes(name)
        elif isinstance(name, str):
            key = (<str>name).encode()
        else:
            raise TypeError("name must be str or bytes")

        cdef void* p = tcc_get_symbol(self.S, key)
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found — did you call relocate()?") 
        return <uintptr_t>p

    # ---- diagnostics ---------------------------------------------------------
    cdef void _raise_last(self, what) except *:
        cdef object last = None
        cdef Py_ssize_t n = 0
        if self._msgs is not None:
            n = len(self._msgs)
            if n > 0:
                last = self._msgs[n - 1]   # avoid negative index
        if last is not None:
            raise RuntimeError(f"{what}: {last}")
        else:
            raise RuntimeError(what)

    def last_error(self) -> str|None:
        return self._msgs[-1] if self._msgs else None

    # ---- config API ----------------------------------------------------------
    def add_sysinclude_path(self, path: str):
        if tcc_add_sysinclude_path(self.S, path.encode()) != 0:
            raise RuntimeError("tcc_add_sysinclude_path failed")

    def add_include_path(self, path: str):
        if tcc_add_include_path(self.S, path.encode()) != 0:
            raise RuntimeError("tcc_add_include_path failed")

    def add_library_path(self, path: str):
        if tcc_add_library_path(self.S, path.encode()) != 0:
            raise RuntimeError("tcc_add_library_path failed")

    def add_library(self, name: str):
        if tcc_add_library(self.S, name.encode()) != 0:
            raise RuntimeError("tcc_add_library failed")

    def define(self, sym: str, value: str | None = None):
        if value is None:
            tcc_define_symbol(self.S, sym.encode(), NULL)
        else:
            tcc_define_symbol(self.S, sym.encode(), (<str>value).encode())

    def undef(self, sym: str):
        tcc_undefine_symbol(self.S, sym.encode())

    def add_symbol(self, name: str, addr):
        cdef void* ptr = <void*><uintptr_t>addr
        if tcc_add_symbol(self.S, name.encode(), ptr) != 0:
            raise RuntimeError(f"tcc_add_symbol({name}) failed")

    def add_callback(self, name: str, restype, argtypes, pyfunc):
        """
        Expose a Python callable as a C symbol so JITed code can call it.
          cb = jit.add_callback("on_frame", ctypes.c_int, [ctypes.c_void_p], pyfunc)
        """
        CB = ctypes.CFUNCTYPE(restype, *argtypes)
        c_cb = CB(pyfunc)
        self.add_symbol(name, ctypes.cast(c_cb, ctypes.c_void_p).value)
        self._keepalive[name] = c_cb
        return c_cb

    def add_callback_safe(self, name, restype, argtypes, pyfunc, errval=-1):
        """
        Like add_callback, but catches exceptions in Python and returns `errval`.
        """
        CB = ctypes.CFUNCTYPE(restype, *argtypes)
        def wrapper(*args):
            try:
                return pyfunc(*args)
            except Exception as e:
                self._msgs.append(f"callback {name} error: {e!r}")
                return restype(errval)
        c_cb = CB(wrapper)
        self.add_symbol(name, ctypes.cast(c_cb, ctypes.c_void_p).value)
        self._keepalive[name] = c_cb
        return c_cb

    def enable_logging(self, logger=None):
        """
        Make C-callable logging functions available to compiled code:
            extern void log_error  (const char*);
            extern void log_warning(const char*);
            extern void log_info   (const char*);
            extern void log_debug  (const char*);
        """
        global _py_logger
        _py_logger = logger
        if tcc_add_symbol(self.S, b"log_error",   <void*>_log_error)   != 0: raise RuntimeError("tcc_add_symbol(log_error) failed")
        if tcc_add_symbol(self.S, b"log_warning", <void*>_log_warning) != 0: raise RuntimeError("tcc_add_symbol(log_warning) failed")
        if tcc_add_symbol(self.S, b"log_info",    <void*>_log_info)    != 0: raise RuntimeError("tcc_add_symbol(log_info) failed")
        if tcc_add_symbol(self.S, b"log_debug",   <void*>_log_debug)   != 0: raise RuntimeError("tcc_add_symbol(log_debug) failed")

    # ---- build API -----------------------------------------------------------
    def options(self, *opts):
        for o in opts:
            tcc_set_options(self.S, (<str>o).encode())

    def compile_string(self, src: bytes | str):
        cdef bytes b = src if isinstance(src, (bytes, bytearray)) else (<str>src).encode()
        self._msgs.clear()
        if tcc_compile_string(self.S, b) != 0:
            self._raise_last("tcc_compile_string failed")

    def compile_file(self, path: str):
        with open(path, "rb") as f:
            self.compile_string(f.read())

    def relocate(self):
        self._msgs.clear()
        if tcc_relocate_compat(self.S) != 0:
            self._raise_last("tcc_relocate failed")

    # ---- symbol/interop helpers ---------------------------------------------
    def has(self, name: str) -> bool:
        return tcc_get_symbol(self.S, name.encode()) != NULL

    def addr(self, name: str) -> int:
        """Return raw address of a compiled symbol."""
        cdef void* p = tcc_get_symbol(self.S, name.encode())
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found — did you call relocate()?") 
        return <uintptr_t>p

    def keep(self, name: str, obj):
        """Store any object to keep it alive as long as the JIT instance lives."""
        self._keepalive[name] = obj
        return obj

    # generic: any signature via ctypes
    def as_function(self, name: str, restype, argtypes):
        addr = self.addr(name)
        FUNCTYPE = ctypes.CFUNCTYPE(restype, *argtypes)
        return FUNCTYPE(addr)

    def func(self, name: str, restype, *argtypes):
        return self.as_function(name, restype, list(argtypes))

    # fast path for: size_t build(uint32_t id, uint8_t* buf, size_t len)
    def fast_build(self, name: str = "build"):
        cdef object key = ("__fast__", name)
        cdef object cached = self._registry.get(key, None)
        if cached is not None:
            return cached
        cdef void* p = tcc_get_symbol(self.S, name.encode())
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found — did you call relocate()?") 
        cdef _CBuildFunc cb = _CBuildFunc.from_ptr(p)
        self._registry[key] = cb
        return cb

    # pointers / buffers -------------------------------------------------------
    def view_from_address(self, addr: int, nbytes: int) -> memoryview:
        """
        Create a writable memoryview over a raw C pointer (use with caution).
        Backed by a ctypes array; kept alive in _keepalive so it won’t be GC’d.
        """
        BUF = (ctypes.c_ubyte * nbytes)
        arr = BUF.from_address(addr)
        key = f"_buf_{addr:x}_{nbytes}"
        self._keepalive[key] = arr
        return memoryview(arr)

    def u8_buffer(self, obj) -> tuple[int,int]:
        mv = memoryview(obj)
        if not mv.contiguous or mv.readonly:
            raise ValueError("need contiguous, writable buffer")
        addr = ctypes.addressof(ctypes.c_ubyte.from_buffer(mv))
        return addr, mv.nbytes

    def as_u8_ptr(self, obj):
        addr, _ = self.u8_buffer(obj)
        return ctypes.cast(addr, ctypes.POINTER(ctypes.c_uint8))
