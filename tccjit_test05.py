#!/usr/bin/env python3

from tccjit import TccJIT
import platform
import logging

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
extern void log_error  (const char*);
extern void log_warning(const char*);
extern void log_info   (const char*);
extern void log_debug  (const char*);

void run_logging_demo(void) {
    log_error("E: something happened");
    log_warning("W: please check");
    log_info("I: hello world");
    log_debug("D: internal details");
}
"""

logging.basicConfig(level=logging.DEBUG, format="[%(levelname)s] %(name)s: %(message)s")
logger = logging.getLogger("my_c_logger")

with TccJIT(sysinclude_dirs=sysinc, options=["-nostdlib"]) as jit:
    jit.add_include_path("tinycc/include")
    jit.add_library_path("rtlib")

    # expose logging functions to C (route to our logger)
    jit.enable_logging(logger)

    jit.compile_string(C_SRC)
    jit.relocate()

    #~ run = jit["run_logging_demo"]      # registry lookup
    #~ run()                              # -> logs from Python side

    run = jit.func("run_logging_demo", c.c_void_p)  # or c.c_int if it returns int
    run()
