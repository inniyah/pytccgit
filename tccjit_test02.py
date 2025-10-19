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
    uint8_t  data[8];
    size_t   len;
} frame_t;

int fill(frame_t* f, uint32_t id) {
    f->id = id;
    for (size_t i = 0; i < 8 && i < f->len; ++i) f->data[i] = (uint8_t)(i);
    return (int)f->len;
}

int consume(const frame_t* f) {
    return (int)(f->id ^ (f->len & 0xFF));
}
"""

jit.compile_string(C_SRC)
jit.relocate()

class Frame(c.Structure):
    _fields_ = [
        ("id",   c.c_uint32),
        ("data", c.c_uint8 * 8),
        ("len",  c.c_size_t),
    ]

fill    = jit.as_function("fill",    c.c_int, [c.POINTER(Frame), c.c_uint32])
consume = jit.as_function("consume", c.c_int, [c.POINTER(Frame)])

f = Frame(0, (c.c_uint8*8)(), 8)
n = fill(c.byref(f), 0x123)
print("filled:", n, list(f.data))
print("consume:", consume(c.byref(f)))
