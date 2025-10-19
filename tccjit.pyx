# distutils: language = c
# cython: language_level=3, boundscheck=False, wraparound=False, cdivision=True

from libc.stdint          cimport uint64_t, uint32_t, uint16_t, uint8_t, uintptr_t
from libc.stdint          cimport int64_t, int32_t, int16_t, int8_t, intptr_t
from libc.stdlib          cimport calloc, malloc, free
from libc.string          cimport memset, strcmp, memcpy, memcmp, memmove
from libc.stdio           cimport printf

from libcpp               cimport bool as cpp_bool
from libcpp.memory        cimport unique_ptr, shared_ptr, make_shared, allocator
from libcpp.string        cimport string
from libcpp.vector        cimport vector
from libcpp.functional    cimport function
from libcpp.map           cimport map
from libcpp.unordered_map cimport unordered_map
from libcpp.utility       cimport pair

from cpython              cimport array
from cpython.ref          cimport PyObject
from cpython.mem          cimport PyMem_Malloc, PyMem_Realloc, PyMem_Free
from cpython.bytes        cimport PyBytes_FromStringAndSize

from cython               cimport bint
from cython.operator      cimport address
from cython.operator      cimport dereference as deref

from cpython.pycapsule    cimport PyCapsule_New, PyCapsule_IsValid, PyCapsule_GetPointer, PyCapsule_GetName
from cpython.buffer       cimport PyBUF_SIMPLE, Py_buffer, PyObject_GetBuffer, PyBuffer_Release

# libtcc core API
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

# ABI-agnostic relocate shim
cdef extern from "tcc_compat.h":
    int tcc_relocate_compat(TCCState *s)

# constants we use
cdef int TCC_OUTPUT_MEMORY = 1

ctypedef size_t (*build_fn_t)(uint32_t, uint8_t*, size_t) nogil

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
        cdef unsigned char[:] mv = buf
        cdef size_t n = mv.shape[0]
        cdef unsigned char* data = NULL
        if n:
            data = &mv[0]
        cdef build_fn_t f = self.fn
        cdef size_t ret
        with nogil:
            ret = f(<uint32_t>can_id, data, n)
        return <int>ret

cdef class TccJIT:
    """
    Minimal, fast libtcc wrapper:
      - compile_string(C),
      - relocate(),
      - bind("build"),
      - build_in_place(can_id, bytearray/memoryview)
    """
    cdef TCCState* S
    cdef build_fn_t fn
    cdef dict _registry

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

        self.fn = NULL
        self._registry = {}

    def __contains__(self, name):
        cdef void* p = tcc_get_symbol(self.S, (<str>name).encode())
        return p != NULL

    def addr(self, name: str) -> int:
        """Return raw address of a compiled symbol."""
        cdef void* p = tcc_get_symbol(self.S, name.encode())
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found — did you call relocate()?") 
        return <uintptr_t>p

    def __getitem__(self, name: str):
        cdef object cached = self._registry.get(name, None)
        if cached is not None:
            return cached

        cdef void* p = tcc_get_symbol(self.S, name.encode())
        if p == NULL:
            raise KeyError(f"symbol {name!r} not found — did you call relocate()?")

        cdef _CBuildFunc cb = _CBuildFunc.from_ptr(p)
        self._registry[name] = cb
        return cb

    def add_sysinclude_path(self, path: str):
        if tcc_add_sysinclude_path(self.S, path.encode()) != 0:
            raise RuntimeError("tcc_add_sysinclude_path failed")

    def add_include_path(self, path: str):
        if tcc_add_include_path(self.S, path.encode()) != 0:
            raise RuntimeError("tcc_add_include_path failed")

    def add_symbol(self, name: str, addr):
        cdef void* ptr = <void*><uintptr_t>addr
        if tcc_add_symbol(self.S, name.encode(), ptr) != 0:
            raise RuntimeError(f"tcc_add_symbol({name}) failed")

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

    def compile_string(self, src: bytes | str):
        cdef bytes b = src if isinstance(src, (bytes, bytearray)) else (<str>src).encode()
        if tcc_compile_string(self.S, b) != 0:
            raise RuntimeError("tcc_compile_string failed")

    def relocate(self):
        if tcc_relocate_compat(self.S) != 0:
            raise RuntimeError("tcc_relocate failed")

    def bind(self, symbol: str = "build"):
        cdef void* p = tcc_get_symbol(self.S, symbol.encode())
        if p == NULL:
            raise KeyError(f"symbol {symbol!r} not found — did you call relocate()?")
        self.fn = <build_fn_t>p

    def build_in_place(self, unsigned int can_id, buf):
        if self.fn == NULL:
            raise RuntimeError("bind('build') first")

        cdef unsigned char[::1] mv = buf   # enforce contiguous view
        cdef size_t n = mv.shape[0]
        cdef unsigned char* data = &mv[0] if n else NULL

        cdef build_fn_t fn = self.fn       # cache before nogil
        cdef size_t ret
        with nogil:
            ret = fn(<uint32_t>can_id, data, n)
        return <int>ret

    def __dealloc__(self):
        if self.S != NULL:
            tcc_delete(self.S)
            self.S = NULL
