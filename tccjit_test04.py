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

C_SRC = b"""
#include <stdint.h>
#include <stddef.h>
typedef struct { uint32_t id; uint8_t* data; size_t len; } view_t;
typedef int (*cb_t)(view_t*);
int mutate_then_cb(view_t* v, cb_t cb) {
    for (size_t i=0;i<v->len;i++) v->data[i] ^= (uint8_t)(v->id+i);
    return cb(v);
}
"""

class View(c.Structure):
    _fields_ = [("id", c.c_uint32), ("data", c.POINTER(c.c_uint8)), ("len", c.c_size_t)]

with TccJIT(sysinclude_dirs=sysinc, options=["-nostdlib"]) as jit:
    jit.add_include_path("tinycc/include")
    jit.add_library_path("rtlib")
    jit.compile_string(C_SRC)
    jit.relocate()

    mutate_then_cb = jit.func("mutate_then_cb", c.c_int, c.POINTER(View), c.CFUNCTYPE(c.c_int, c.POINTER(View)))

    def py_cb(vp):
        v = vp.contents
        return int(sum(v.data[i] for i in range(v.len)))

    cb = jit.keep("py_cb", c.CFUNCTYPE(c.c_int, c.POINTER(View))(py_cb))

    buf = bytearray(b"\x11\x22\x33\x44\x55\x66\x77\x88")
    arr = (c.c_ubyte * len(buf)).from_buffer(buf)
    v = View(0x123, arr, len(buf))

    ret = mutate_then_cb(c.byref(v), cb)
    print("ret", ret, "buf", buf)
