#!/usr/bin/env python3

from tccjit import TccJIT
import platform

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

C = b"""
#include <stdint.h>
#include <stddef.h>

size_t build(uint32_t can_id, uint8_t* buf, size_t len) {
    for (int i=0; i<len; i++) {
        buf[i] = 0xFF;
    }
    return len;
}
"""

jit.compile_string(C)
jit.relocate()

# direct binding still works
jit.bind("build")

# registry style:
build = jit["build"]          # returns callable
p = bytearray([0x11,0x22,0x33,0x44,0xAA,0xBB,0,0])
print(build(0x123, p))        # -> 8
print(p)

print("build" in jit)         # True
print(hex(jit.addr("build"))) # raw address, if you need it