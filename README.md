# pytccgit — a C JIT for Python, powered by TinyCC

[![License: LGPL-2.1+ OR MIT](https://img.shields.io/badge/License-LGPL--2.1%2B%20OR%20MIT-blue.svg)](LICENSE)

**English** | [Español](README.es.md)

`tccjit` is a Python module written in Cython that compiles C code **in memory, at runtime**, using [TinyCC](https://repo.or.cz/tinycc.git) (libtcc), and exposes the result as functions you can call from Python.

No intermediate `.so` files are written and no external compiler is spawned. You pass C source as a string, it compiles in milliseconds, and its functions are available immediately. It also works the other way round: the C code can call Python functions and write to Python's `logging`.

```python
import ctypes
from tccjit import TccJIT

with TccJIT(options=["-nostdlib"], runtime="rtlib/libtcc1.a") as jit:
    jit.compile_string("int add(int a, int b) { return a + b; }")
    jit.relocate()
    add = jit.func("add", ctypes.c_int, ctypes.c_int, ctypes.c_int)
    add(2, 3)   # 5
```

---

## Contents

- [Concept](#concept)
- [Implementation](#implementation)
- [Use cases](#use-cases)
- [Requirements](#requirements)
- [Building](#building)
- [Testing](#testing)
- [Trying it out](#trying-it-out)
- [API reference](#api-reference)
- [Limitations and caveats](#limitations-and-caveats)
- [Repository layout](#repository-layout)
- [License](#license)

---

## Concept

TinyCC is a very small, very fast C compiler. Besides the `tcc` executable it ships **libtcc**, a library that lets another program compile C and run the result straight from memory, JIT-style.

This project embeds libtcc in a Python extension. The lifecycle is always the same:

```mermaid
flowchart LR
    A["TccJIT()<br/>configuration"] --> B["compile_string()<br/>C → machine code"]
    B --> C["relocate()<br/>in-memory linking"]
    C --> D["func() / fast_build()<br/>calls from Python"]
    D --> E["close()<br/>frees the memory"]
```

1. **Configure**: include paths, macros, tcc options and external symbols, which may be Python functions exposed to C.
2. **Compile**: one or more C translation units.
3. **Relocate**: tcc links everything into executable memory and resolves symbols.
4. **Use**: get pointers to the compiled functions and call them from Python.
5. **Close**: free the tcc state and the code memory.

What does this offer over writing a C extension or using `cffi`? The logic can be **generated, changed and reloaded at runtime** without a build step, and compiling takes milliseconds instead of seconds.

## Implementation

The module is made of four pieces:

| File | Role |
|---|---|
| `tccjit.pyx` | Cython wrapper around libtcc: the `TccJIT` class, callbacks, logging bridge and fast path. |
| `tcc_compat.h` | Compatibility shim for `tcc_relocate()`, which went from two arguments to one on TinyCC's *mob* branch (2024). |
| `Makefile.tcc` | Minimal build of libtcc (`libtcc.a`) and its runtime (`rtlib/libtcc1.a`), without going through TinyCC's full `configure`/`make`. |
| `c2str.c` | Turns `tinycc/include/tccdefs.h` into a C string literal (`tccdefs_.h`) so tcc's predefined macros are embedded in the library itself (`CONFIG_TCC_PREDEFS`). |

### Calling C from Python

There are two ways to call compiled code:

- **`func()` / `as_function()`** wraps the symbol address in a `ctypes.CFUNCTYPE`. Any signature works, but every call pays the ctypes conversion cost.
- **`fast_build()`** is an optimized path for one fixed signature, `size_t f(uint32_t id, uint8_t *buf, size_t len)`. It is a Cython object that gets the buffer pointer through the buffer protocol (zero-copy) and calls the function **with the GIL released**. On the development machine it was about 3× faster than the equivalent ctypes call (≈270 ns vs ≈790 ns per call with an 8-byte buffer).

### Calling Python from C

- **`add_callback()`** registers a Python function as a C symbol (via `ctypes.CFUNCTYPE`), and the compiled code declares it `extern`. **`add_callback_safe()`** does the same but catches exceptions and returns an error value instead of propagating them through C.
- **`enable_logging()`** exposes `log_error`, `log_warning`, `log_info` and `log_debug`, which forward messages to Python's `logging` module. These functions are written in Cython and only take the GIL while dispatching.

### Errors and diagnostics

libtcc reports errors and warnings through a callback. `TccJIT` registers it before applying any option, collects the messages in `messages`, and when an operation fails it raises `RuntimeError` with **all** the messages emitted during that operation.

### Lifecycle safety

Several situations that end in a *segfault* or an `exit()` inside libtcc are turned into Python exceptions:

- Using the instance after `close()` → `ValueError`.
- Calling `relocate()` twice, or compiling after `relocate()` → `RuntimeError`. Without this check, libtcc calls `exit()` and kills the interpreter.
- Looking up symbols before `relocate()` → `RuntimeError`.
- Functions obtained with `func()` or `fast_build()` **keep alive** the `TccJIT` instance that created them, so they never point to freed memory even if the reference to the JIT is dropped.

### The `libtcc1` runtime

Some features are not emitted as inline instructions: `long double` conversions, 64-bit division on 32-bit targets, `alloca`, `va_arg` on x86_64, C11 atomics (`<stdatomic.h>`) and bit builtins such as `__builtin_popcount` or `__builtin_clz`. tcc compiles them into calls to functions in `libtcc1.a`. With `-nostdlib`, tcc does **not** link that runtime on its own. That is why `TccJIT` takes a `runtime=` parameter and adds the archive in `relocate()`, right after compilation, when the linker knows which symbols are missing.

The runtime also needs a few libc functions (`memcpy`, `memset`, `memmove`, `memcmp`, `abort`), which do not exist under `-nostdlib`. `TccJIT` registers them as symbols automatically.

## Use cases

- **Generating CAN frames or binary protocol payloads.** This is what `fast_build()` was designed for: the frame-filling logic is written in C, can be hot-swapped from Python, and each call costs a few hundred nanoseconds.
- **Configurable rules, filters and transformations.** Generate C from a configuration or a custom DSL (expressions, masks, checksums…) and compile it on the fly instead of interpreting it in Python.
- **Prototyping and testing embedded code.** C functions meant for a microcontroller can be exercised from pytest, fed with `ctypes` structures, and their results checked.
- **Numeric or byte-processing kernels** generated at runtime, when a pure-Python loop is too slow and setting up a compiled extension is too heavy.
- **Plugin systems** where users provide C snippets that are loaded without restarting the application.
- **Teaching**: see the effect of a C change immediately, from a REPL or a notebook.

> TinyCC favours compilation speed over optimization: the generated code is comparable to `gcc -O0`. If the performance of the C code itself is critical, an extension compiled with gcc/clang is the better fit. This project shines when what matters is **changing code at runtime** or **avoiding the cost of calling from Python**.

## Requirements

- Linux (tested on x86_64; the build also covers i386, arm, arm64 and riscv64).
- `gcc`, `make`, `pkg-config`
- Python 3.10 or later, with its development headers
- Cython 3.x (tested with 3.3)
- `pytest`, for the tests

On Debian/Ubuntu:

```bash
sudo apt install build-essential pkg-config python3-dev cython3 python3-pytest
```

If your distribution's Cython is too old, install a recent one in a virtual environment with `pip install cython pytest`.

## Building

Get the code:

```bash
git clone https://github.com/inniyah/pytccgit.git
cd pytccgit
```

Then build:

```bash
make            # libtcc.a + tccjit module + rtlib/libtcc1.a
make -j$(nproc) # same, in parallel
```

This produces:

- `tccjit.cpython-<version>-<arch>.so`: the Python module.
- `rtlib/libtcc1.a`: the tcc runtime, needed at runtime.
- `libtcc.a`: TinyCC's static library, linked into the module.

Useful variables:

| Variable | Example | Effect |
|---|---|---|
| `OPTS` | `make OPTS=-O0` | Optimization and debug level of the module. |
| `CFLAGS` | `make CFLAGS=-fsanitize=address` | Extra flags; the mandatory ones (`-fPIC`, C standard) are always kept. |
| `PYTHON` | `make PYTHON=python3.13` | Interpreter to build for. |
| `CYTHON` | `make CYTHON=cython` | Cython executable. |

Running a sanitizer build requires preloading the runtime into Python, for example:

```bash
make clean && make OPTS="-O1 -g" CFLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer"
ASAN_OPTIONS=detect_leaks=0 LD_PRELOAD="$(gcc -print-file-name=libasan.so) $(gcc -print-file-name=libubsan.so)" \
    python3 -m pytest -q
```

(`detect_leaks=0` because the Python interpreter itself does not free everything at exit.)

To clean up:

```bash
make clean
```

### Updating TinyCC

`tinycc/` is a plain copy of upstream; to update it, replace the directory and rebuild with `make clean && make && make test`. The public API (`libtcc.h`) is very stable, but upstream occasionally reorganizes the runtime: compare the `OBJ-<arch>` lists in `tinycc/lib/Makefile` against `RT_COMMON` / `RT_ARCH-<arch>` in `Makefile.tcc` and keep them in sync. The `test_runtime_features` tests catch a missing runtime piece.

### Installing libtcc system-wide (optional)

`Makefile.tcc` can also build and install `libtcc.so` and the tcc headers. This is not needed to use the module.

```bash
make -f Makefile.tcc
sudo make -f Makefile.tcc install PREFIX=/usr/local
sudo ldconfig
```

## Testing

```bash
make test
# or directly
python3 -m pytest -q
```

The tests (`test_tccjit.py`) can be run from any directory and cover:

- The fast path: filling buffers, empty or read-only buffers, and full `size_t` return values.
- Symbol lookup, `ctypes` structure round-trips, and Python callbacks passed as arguments or registered as symbols.
- The `libtcc1` runtime (`long double`, atomics, bit builtins, `alloca`, `va_arg`) and the `logging` bridge.
- Compilation errors, warnings and invalid options.
- Lifecycle: use after `close()`, double `relocate()`, and functions outliving their JIT.

`conftest.py` provides the `make_jit()` helper, which creates an instance already configured with the system include paths (Debian/Ubuntu multiarch), `-nostdlib` and the runtime.

## Trying it out

After `make`, from the repository root:

```python
# example.py
import ctypes as c
import logging
from tccjit import TccJIT

logging.basicConfig(level=logging.INFO)

SRC = r"""
#include <stdint.h>
#include <stddef.h>

extern void log_info(const char *);
extern int  on_frame(uint32_t id);      /* implemented in Python */

size_t build(uint32_t can_id, uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; ++i)
        buf[i] = (uint8_t)(can_id + i);
    return len;
}

int add(int a, int b) { return a + b; }

int notify(uint32_t id) {
    log_info("calling Python from C");
    return on_frame(id);
}
"""

with TccJIT(sysinclude_dirs=["/usr/include", "/usr/include/x86_64-linux-gnu"],
            options=["-nostdlib"],
            runtime="rtlib/libtcc1.a") as jit:
    jit.add_include_path("tinycc/include")
    jit.enable_logging()
    jit.add_callback("on_frame", c.c_int, [c.c_uint32], lambda i: i * 2)

    jit.compile_string(SRC)
    jit.relocate()

    build = jit.fast_build("build")
    payload = bytearray(8)
    print(build(0x10, payload), payload.hex())   # 8 1011121314151617

    add = jit.func("add", c.c_int, c.c_int, c.c_int)
    print(add(2, 3))                              # 5

    notify = jit.func("notify", c.c_int, c.c_uint32)
    print(notify(21))                             # 42 (plus an INFO log line)
```

```bash
python3 example.py
```

If you run it from another directory, add the repository root to `PYTHONPATH` and use absolute paths for `tinycc/include` and `rtlib/libtcc1.a`. On other architectures, replace `x86_64-linux-gnu` with the matching triplet (`aarch64-linux-gnu`, `arm-linux-gnueabihf`…).

## API reference

### Constructor

```python
TccJIT(lib_path=None, include_dirs=(), sysinclude_dirs=(), options=(), runtime=None)
```

| Parameter | Description |
|---|---|
| `lib_path` | tcc directory (`CONFIG_TCCDIR`) if tcc is not installed system-wide. |
| `include_dirs` / `sysinclude_dirs` | Include paths (`str` or `pathlib.Path`). |
| `options` | tcc command-line options: `"-nostdlib"`, `"-Wall"`, `"-DFOO=1"`… |
| `runtime` | Path to `libtcc1.a`; linked in `relocate()`. |

The instance is a context manager (`with`) that calls `close()` on exit.

### Configuration (before `relocate()`)

| Method | Description |
|---|---|
| `options(*opts)` | Apply more tcc options. |
| `add_include_path(p)`, `add_sysinclude_path(p)` | Include paths. |
| `add_library_path(p)`, `add_library(name)` | Same as `-L` and `-l`. Call `add_library` *after* compiling. |
| `add_file(path)` | Add a `.c`, `.o`, `.a` or `.so` file. |
| `define(sym, value=None)`, `undef(sym)` | Preprocessor macros. |
| `add_symbol(name, addr)` | Expose an address as a C symbol. |
| `add_callback(name, restype, argtypes, fn)` | Expose a Python function as a C symbol. |
| `add_callback_safe(..., errval=-1)` | Same, but catches exceptions and returns `errval`. |
| `enable_logging(logger=None)` | Expose `log_error/warning/info/debug` to C. |

### Compilation

| Method | Description |
|---|---|
| `compile_string(src)` | Compile C source (`str` or `bytes`). Can be called several times. |
| `compile_file(path)` | Compile a `.c` file. |
| `relocate()` | Link in memory. Can only be called once per instance. |

### Usage (after `relocate()`)

| Method | Description |
|---|---|
| `func(name, restype, *argtypes)` | `ctypes` callable for any signature. Use `restype=None` for `void`. |
| `as_function(name, restype, argtypes)` | Same as `func`, with the argument types as a list. |
| `fast_build(name="build")` | Optimized callable for `size_t f(uint32_t, uint8_t*, size_t)`. |
| `addr(name)`, `jit[name]`, `get(name, default)` | Symbol address as an `int`. |
| `has(name)`, `name in jit` | Whether the symbol exists. |

### Utilities

| Member | Description |
|---|---|
| `messages`, `last_error()`, `clear_messages()` | libtcc diagnostics. |
| `closed`, `relocated` | Instance state. |
| `keep(name, obj)` | Keep an object alive as long as the instance. |
| `u8_buffer(obj)` | `ctypes` array sharing memory with `obj` that pins it (it cannot be resized while the array exists). |
| `as_u8_ptr(obj)` | `POINTER(c_uint8)` to `obj`, pinned in the same way. |
| `view_from_address(addr, n)` | Writable `memoryview` over raw C memory (does not keep it alive). |
| `close()` | Free the state; function objects obtained from it become invalid. |

## Limitations and caveats

- **C code runs without any sandboxing.** A pointer bug in the compiled C can crash the Python process, and compiling untrusted code is equivalent to running it with your program's permissions.
- **`close()` invalidates the obtained functions.** `fast_build()` detects this and raises `ValueError`; `ctypes` functions cannot check it, so calling them after `close()` is undefined behaviour.
- **One instance, one `relocate()`.** To reload code, create a new instance.
- **The `enable_logging()` logger is module-global**, because the C functions receive no context: the last call selects the logger for every instance.
- **`ctypes` functions release the GIL**, but callbacks into Python take it again. `fast_build()` releases the GIL for the whole call.
- **Unoptimized code**: tcc generates code comparable to `gcc -O0`.
- **No `__sync_*` builtins**: TinyCC does not implement them; use `<stdatomic.h>` instead.
- **Linux only** in the current build. `Makefile.tcc` has untested initial support for macOS.

## Repository layout

```
.
├── Makefile          # module build, tests and cleanup
├── Makefile.tcc      # minimal build of libtcc and the libtcc1 runtime
├── c2str.c           # generates tinycc/tccdefs_.h
├── tcc_compat.h      # tcc_relocate() ABI compatibility
├── tccjit.pyx        # the module (Cython)
├── conftest.py       # pytest fixtures
├── test_tccjit.py    # tests
├── README.md         # English documentation
├── README.es.md      # Spanish documentation
├── LICENSE           # dual license: LGPL-2.1-or-later OR MIT
├── LICENSE-LGPL
├── LICENSE-MIT
└── tinycc/           # TinyCC 0.9.28rc (upstream copy)
```

## License

pytccgit is **dual-licensed** under the **GNU Lesser General Public License, version 2.1 or (at your option) any later version**, or the **MIT License**, at your option (`LGPL-2.1-or-later OR MIT`). See [`LICENSE`](LICENSE), [`LICENSE-LGPL`](LICENSE-LGPL) and [`LICENSE-MIT`](LICENSE-MIT). Each source file carries an `SPDX-License-Identifier` header.

The dual license is meant to impose no more restrictions than TinyCC itself: the LGPL matches TinyCC's license, and the MIT option follows the direction of its ongoing relicensing effort (see below).

Bundled third-party code keeps its own license:

- **TinyCC** (`tinycc/`) is distributed under the GNU LGPL (see `tinycc/COPYING`). Some of its authors have also agreed to relicense their contributions under an MIT-style license (see `tinycc/RELICENSING`), but that does not cover the whole code base, so the LGPL still applies to it as a whole.
- **`tinycc/lib/atomic.S`**, part of the `libtcc1` runtime, is extracted from GCC's `libatomic` and is licensed under `GPL-3.0-or-later WITH GCC-exception-3.1`. The GCC Runtime Library Exception allows linking it into code under any license.

Choosing the MIT option for pytccgit does not change TinyCC's terms: since the module links `libtcc.a` statically, anyone who distributes binaries must make the corresponding TinyCC source available, including any modifications to it, as the LGPL requires. Pointing to this public repository at the matching version is enough.
