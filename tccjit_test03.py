#!/usr/bin/env python3

from tccjit import TccJIT
import platform

import ctypes as c

sysinc = ["/usr/include"]
arch = platform.machine()

# add the multiarch include dir (Debian/Ubuntu)
if arch == "x86_64":
    sysinc.append("/usr/include/x86_64-linux-gnu")
elif arch in ("aarch64", "arm64"):
    sysinc.append("/usr/include/aarch64-linux-gnu")
elif arch.startswith("arm"):
    sysinc.append("/usr/include/arm-linux-gnueabihf")
elif arch == "riscv64":
    sysinc.append("/usr/include/riscv64-linux-gnu")

jit = TccJIT(
    #~ lib_path="rtlib",
    sysinclude_dirs=sysinc,
    options=["-nostdlib"], # Suppress linking -lc
)

jit.add_include_path("tinycc/include/")

# Make libtcc1 visible (you built it in ./rtlib)
jit.add_library_path("rtlib")

C_SRC = b"""
#include <stdint.h>
#include <stddef.h>

typedef struct {
    uint32_t id;
    uint8_t* data;
    size_t   len;
} view_t;

typedef int (*cb_t)(view_t*);

int process(view_t* v, cb_t cb) {
    // mutate then call back
    for (size_t i = 0; i < v->len; ++i) v->data[i] ^= (uint8_t)(v->id + i);
    return cb(v);
}
"""

jit.compile_string(C_SRC)
jit.relocate()

class View(c.Structure):
    _fields_ = [
        ("id",   c.c_uint32),
        ("data", c.POINTER(c.c_uint8)),
        ("len",  c.c_size_t),
    ]

# Build callback type and register Python callback as a C symbol if needed
CB = c.CFUNCTYPE(c.c_int, c.POINTER(View))

def py_cb(v_ptr):
    v = v_ptr.contents
    payload = bytes((v.data[i] for i in range(v.len)))
    print("py_cb got:", v.id, payload)
    return int(sum(payload) & 0x7FFFFFFF)

# Option 1: pass callback directly as argument (preferred)
process = jit.as_function("process", c.c_int, [c.POINTER(View), CB])
cb = CB(py_cb)                       # keep a reference!
jit.keepalive("py_cb", cb)

# Prepare a Python-managed buffer for data:
buf = bytearray(b"\x11\x22\x33\x44\x55\x66\x77\x88")
DATA_ARR = (c.c_ubyte * len(buf)).from_buffer(buf)  # zero-copy view
view = View(0x123, DATA_ARR, len(buf))

ret = process(c.byref(view), cb)
print("C->py->C returned:", ret)
print("mutated payload:", buf)
