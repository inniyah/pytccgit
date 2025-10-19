#!/usr/bin/env python3

from tccjit import TccJIT
import platform

# --- sysinclude discovery (Debian/Ubuntu-style multiarch) ---
sysinc = ["/usr/include"]
arch = platform.machine()
if arch == "x86_64":
    sysinc.append("/usr/include/x86_64-linux-gnu")
elif arch in ("aarch64", "arm64"):
    sysinc.append("/usr/include/aarch64-linux-gnu")
elif arch.startswith("arm"):
    sysinc.append("/usr/include/arm-linux-gnueabihf")
elif arch == "riscv64":
    sysinc.append("/usr/include/riscv64-linux-gnu")

jit = TccJIT(sysinclude_dirs=sysinc, options=["-nostdlib"])
jit.add_include_path("tinycc/include")
jit.add_library_path("rtlib")

C = b"""
#include <stdint.h>
#include <stddef.h>

size_t build(uint32_t can_id, uint8_t* buf, size_t len) {
    (void)can_id;
    for (size_t i = 0; i < len; ++i) buf[i] = 0xFF;
    return len;
}
"""
jit.compile_string(C)
jit.relocate()

build = jit["build"]  # returns callable: (uint32, writable buffer) -> int
p = bytearray([0x11,0x22,0x33,0x44,0xAA,0xBB,0x00,0x00])
print(build(0x123, p))         # -> 8
print(p)                       # -> bytearray(b'\xff'*8)

print("build" in jit)          # True
print(hex(jit.addr("build")))  # raw address if you need it
