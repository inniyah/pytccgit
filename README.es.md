# pytccgit — JIT de C para Python con TinyCC

[![License: LGPL-2.1+ OR MIT](https://img.shields.io/badge/License-LGPL--2.1%2B%20OR%20MIT-blue.svg)](LICENSE)

[English](README.md) | **Español**

`tccjit` es un módulo de Python escrito en Cython que compila código C **en memoria y en tiempo de ejecución** con [TinyCC](https://repo.or.cz/tinycc.git) (libtcc) y lo expone como funciones llamables desde Python.

No se generan ficheros `.so` intermedios ni se lanza un compilador externo. El código fuente C se pasa como cadena, se compila en milisegundos y sus funciones quedan disponibles al instante. También funciona en sentido inverso: el código C puede llamar a funciones de Python y escribir en el `logging` de Python.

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

## Índice

- [Concepto](#concepto)
- [Implementación](#implementación)
- [Posibles usos](#posibles-usos)
- [Requisitos](#requisitos)
- [Compilación](#compilación)
- [Tests](#tests)
- [Probarlo](#probarlo)
- [Referencia de la API](#referencia-de-la-api)
- [Limitaciones y advertencias](#limitaciones-y-advertencias)
- [Estructura del repositorio](#estructura-del-repositorio)
- [Licencia](#licencia)

---

## Concepto

TinyCC es un compilador de C muy pequeño y rápido. Además del ejecutable `tcc`, ofrece **libtcc**, una biblioteca que permite compilar C desde otro programa y ejecutar el resultado directamente en memoria, como un JIT.

Este proyecto incrusta libtcc dentro de una extensión de Python. El ciclo de vida es siempre el mismo:

```mermaid
flowchart LR
    A["TccJIT()<br/>configuración"] --> B["compile_string()<br/>C → código máquina"]
    B --> C["relocate()<br/>enlazado en memoria"]
    C --> D["func() / fast_build()<br/>llamadas desde Python"]
    D --> E["close()<br/>libera la memoria"]
```

1. **Configuración**: rutas de include, macros, opciones de tcc y símbolos externos, que pueden ser funciones de Python expuestas al C.
2. **Compilación**: una o varias unidades de código C.
3. **Reubicación**: tcc enlaza todo en memoria ejecutable y resuelve los símbolos.
4. **Uso**: se obtienen punteros a las funciones compiladas y se llaman desde Python.
5. **Cierre**: se libera el estado de tcc y la memoria del código.

¿Qué aporta frente a escribir una extensión en C o usar `cffi`? La lógica se puede **generar, modificar y recargar en tiempo de ejecución** sin pasar por un paso de build, y la compilación tarda milisegundos en lugar de segundos.

## Implementación

El módulo tiene cuatro piezas:

| Fichero | Papel |
|---|---|
| `tccjit.pyx` | Wrapper Cython de libtcc: clase `TccJIT`, callbacks, puente de logging y camino rápido. |
| `tcc_compat.h` | Capa de compatibilidad para `tcc_relocate()`, que cambió de dos a un argumento en la rama *mob* de TinyCC (2024). |
| `Makefile.tcc` | Build mínimo de libtcc (`libtcc.a`) y de su runtime (`rtlib/libtcc1.a`) sin pasar por el `configure`/`make` completo de TinyCC. |
| `c2str.c` | Convierte `tinycc/include/tccdefs.h` en un literal C (`tccdefs_.h`) para incrustar las macros predefinidas de tcc dentro de la propia biblioteca (`CONFIG_TCC_PREDEFS`). |

### Llamadas de Python a C

Hay dos formas de llamar al código compilado:

- **`func()` / `as_function()`**: crea un `ctypes.CFUNCTYPE` sobre la dirección del símbolo. Admite cualquier firma, pero paga el coste de conversión de ctypes en cada llamada.
- **`fast_build()`**: camino optimizado para una firma fija, `size_t f(uint32_t id, uint8_t *buf, size_t len)`. Es un objeto Cython que obtiene el puntero del buffer mediante el protocolo de buffer (sin copias) y llama a la función **liberando el GIL**. En la máquina de desarrollo resultó unas 3 veces más rápido que la llamada equivalente con ctypes (≈270 ns frente a ≈790 ns por llamada con un buffer de 8 bytes).

### Llamadas de C a Python

- **`add_callback()`** registra una función de Python como símbolo C (vía `ctypes.CFUNCTYPE`), y el código compilado la declara con `extern`. **`add_callback_safe()`** hace lo mismo, pero captura las excepciones y devuelve un valor de error en lugar de propagarlas a través del C.
- **`enable_logging()`** expone `log_error`, `log_warning`, `log_info` y `log_debug`, que reenvían los mensajes al módulo `logging` de Python. Esas funciones están escritas en Cython y readquieren el GIL solo durante el envío.

### Errores y diagnósticos

libtcc informa de errores y warnings mediante un callback. `TccJIT` lo registra antes de aplicar cualquier opción, acumula los mensajes en `messages` y, cuando una operación falla, lanza `RuntimeError` con **todos** los mensajes emitidos durante esa operación.

### Seguridad del ciclo de vida

Hay varias situaciones que en libtcc terminan en *segfault* o en `exit()`. El wrapper las convierte en excepciones de Python:

- Usar la instancia después de `close()` → `ValueError`.
- Llamar a `relocate()` dos veces, o compilar después de `relocate()` → `RuntimeError`. Sin esta comprobación, libtcc ejecuta `exit()` y cierra el intérprete.
- Buscar símbolos antes de `relocate()` → `RuntimeError`.
- Las funciones obtenidas con `func()` o `fast_build()` **mantienen viva** la instancia `TccJIT` que las creó, así que no quedan apuntando a memoria liberada aunque se pierda la referencia al JIT.

### Runtime `libtcc1`

Algunas funcionalidades no se generan como instrucciones en línea: conversiones de `long double`, divisiones de 64 bits en 32 bits, `alloca`, `va_arg` en x86_64, atómicos de C11 (`<stdatomic.h>`) y builtins de bits como `__builtin_popcount` o `__builtin_clz`. tcc las traduce a llamadas a funciones de `libtcc1.a`. Con `-nostdlib`, tcc **no** enlaza ese runtime por su cuenta. Por eso `TccJIT` acepta el parámetro `runtime=` y añade el archivo en `relocate()`, justo después de compilar, que es cuando el enlazador sabe qué símbolos faltan.

El runtime necesita además algunas funciones de libc (`memcpy`, `memset`, `memmove`, `memcmp`, `abort`) que con `-nostdlib` no existen. `TccJIT` las registra como símbolos automáticamente.

## Posibles usos

- **Generación de tramas CAN o de protocolos binarios.** Es el caso para el que se diseñó `fast_build()`: la lógica que rellena cada trama se escribe en C, se puede cambiar en caliente desde Python, y cada llamada cuesta unos cientos de nanosegundos.
- **Reglas, filtros y transformaciones configurables.** Se genera C a partir de una configuración o de un DSL propio (expresiones, máscaras, checksums…) y se compila al vuelo en lugar de interpretarlo en Python.
- **Prototipado y pruebas de código embebido.** Funciones C pensadas para un microcontrolador se pueden ejercitar desde pytest, alimentándolas con estructuras `ctypes` y comprobando los resultados.
- **Kernels numéricos o de procesado de bytes** generados en tiempo de ejecución, cuando el bucle en Python puro es demasiado lento y montar una extensión compilada es demasiado pesado.
- **Sistemas de plugins** en los que el usuario aporta fragmentos C que se cargan sin reiniciar la aplicación.
- **Docencia**: ver el efecto de un cambio en C de forma inmediata, desde un REPL o un notebook.

> TinyCC prioriza la velocidad de compilación sobre la optimización: el código generado se parece al de `gcc -O0`. Si el rendimiento del código C en sí es crítico, compensa más una extensión compilada con gcc/clang. Este proyecto brilla cuando lo que importa es **poder cambiar el código en tiempo de ejecución** o **evitar el coste de llamar desde Python**.

## Requisitos

- Linux (probado en x86_64; el build contempla también i386, arm, arm64 y riscv64).
- `gcc`, `make`, `pkg-config`
- Python 3.10 o posterior, con sus cabeceras de desarrollo
- Cython 3.x (probado con 3.3)
- `pytest`, para los tests

En Debian/Ubuntu:

```bash
sudo apt install build-essential pkg-config python3-dev cython3 python3-pytest
```

Si la versión de Cython de tu distribución es antigua, puedes instalar una reciente en un entorno virtual con `pip install cython pytest`.

## Compilación

Obtén el código:

```bash
git clone https://github.com/inniyah/pytccgit.git
cd pytccgit
```

Y compila:

```bash
make            # libtcc.a + módulo tccjit + rtlib/libtcc1.a
make -j$(nproc) # lo mismo, en paralelo
```

El resultado es:

- `tccjit.cpython-<versión>-<arquitectura>.so`: el módulo de Python.
- `rtlib/libtcc1.a`: el runtime de tcc, necesario en tiempo de ejecución.
- `libtcc.a`: la biblioteca estática de TinyCC, enlazada dentro del módulo.

Variables útiles:

| Variable | Ejemplo | Efecto |
|---|---|---|
| `OPTS` | `make OPTS=-O0` | Nivel de optimización y depuración del módulo. |
| `CFLAGS` | `make CFLAGS=-fsanitize=address` | Flags adicionales; los imprescindibles (`-fPIC`, estándar de C) se mantienen siempre. |
| `PYTHON` | `make PYTHON=python3.13` | Intérprete para el que se compila. |
| `CYTHON` | `make CYTHON=cython` | Ejecutable de Cython. |

Para ejecutar un build con sanitizers hay que precargar su runtime en Python, por ejemplo:

```bash
make clean && make OPTS="-O1 -g" CFLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer"
ASAN_OPTIONS=detect_leaks=0 LD_PRELOAD="$(gcc -print-file-name=libasan.so) $(gcc -print-file-name=libubsan.so)" \
    python3 -m pytest -q
```

(`detect_leaks=0` porque el propio intérprete de Python no libera toda su memoria al salir.)

Para limpiar:

```bash
make clean
```

### Actualizar TinyCC

`tinycc/` es una copia sin modificar de upstream; para actualizarlo, sustituye el directorio y recompila con `make clean && make && make test`. La API pública (`libtcc.h`) es muy estable, pero upstream reorganiza a veces el runtime: compara las listas `OBJ-<arquitectura>` de `tinycc/lib/Makefile` con `RT_COMMON` / `RT_ARCH-<arquitectura>` de `Makefile.tcc` y mantenlas sincronizadas. Los tests `test_runtime_features` detectan si falta alguna pieza del runtime.

### Instalar libtcc en el sistema (opcional)

`Makefile.tcc` también puede construir e instalar `libtcc.so` y las cabeceras de tcc. No hace falta para usar el módulo.

```bash
make -f Makefile.tcc
sudo make -f Makefile.tcc install PREFIX=/usr/local
sudo ldconfig
```

## Tests

```bash
make test
# o directamente
python3 -m pytest -q
```

Los tests (`test_tccjit.py`) se pueden ejecutar desde cualquier directorio y cubren:

- El camino rápido: relleno de buffers, buffers vacíos o de solo lectura y valores de retorno `size_t` completos.
- Búsqueda de símbolos, estructuras `ctypes` de ida y vuelta, y callbacks de Python pasados como argumento o registrados como símbolos.
- El runtime `libtcc1` (`long double`, atómicos, builtins de bits, `alloca`, `va_arg`) y el puente de `logging`.
- Errores de compilación, warnings y opciones inválidas.
- Ciclo de vida: uso tras `close()`, doble `relocate()` y funciones que sobreviven a su JIT.

`conftest.py` incluye el helper `make_jit()`, que crea una instancia ya configurada con las rutas de include del sistema (multiarch de Debian/Ubuntu), `-nostdlib` y el runtime.

## Probarlo

Tras `make`, desde la raíz del repositorio:

```python
# ejemplo.py
import ctypes as c
import logging
from tccjit import TccJIT

logging.basicConfig(level=logging.INFO)

SRC = r"""
#include <stdint.h>
#include <stddef.h>

extern void log_info(const char *);
extern int  on_frame(uint32_t id);      /* implementada en Python */

size_t build(uint32_t can_id, uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; ++i)
        buf[i] = (uint8_t)(can_id + i);
    return len;
}

int add(int a, int b) { return a + b; }

int notify(uint32_t id) {
    log_info("llamando a Python desde C");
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
    print(notify(21))                             # 42 (y un log INFO)
```

```bash
python3 ejemplo.py
```

Si ejecutas desde otro directorio, añade la raíz del repo a `PYTHONPATH` y usa rutas absolutas para `tinycc/include` y `rtlib/libtcc1.a`. En otras arquitecturas, sustituye `x86_64-linux-gnu` por el triplete correspondiente (`aarch64-linux-gnu`, `arm-linux-gnueabihf`…).

## Referencia de la API

### Constructor

```python
TccJIT(lib_path=None, include_dirs=(), sysinclude_dirs=(), options=(), runtime=None)
```

| Parámetro | Descripción |
|---|---|
| `lib_path` | Directorio de tcc (`CONFIG_TCCDIR`) si no está instalado en el sistema. |
| `include_dirs` / `sysinclude_dirs` | Rutas de include (acepta `str` o `pathlib.Path`). |
| `options` | Opciones de línea de comandos de tcc: `"-nostdlib"`, `"-Wall"`, `"-DFOO=1"`… |
| `runtime` | Ruta a `libtcc1.a`; se enlaza en `relocate()`. |

Se puede usar como gestor de contexto (`with`), que llama a `close()` al salir.

### Configuración (antes de `relocate()`)

| Método | Descripción |
|---|---|
| `options(*opts)` | Aplica más opciones de tcc. |
| `add_include_path(p)`, `add_sysinclude_path(p)` | Rutas de include. |
| `add_library_path(p)`, `add_library(name)` | Equivalen a `-L` y `-l`. Llama a `add_library` *después* de compilar. |
| `add_file(path)` | Añade un `.c`, `.o`, `.a` o `.so`. |
| `define(sym, value=None)`, `undef(sym)` | Macros del preprocesador. |
| `add_symbol(name, addr)` | Expone una dirección como símbolo C. |
| `add_callback(name, restype, argtypes, fn)` | Expone una función de Python como símbolo C. |
| `add_callback_safe(..., errval=-1)` | Igual, pero captura excepciones y devuelve `errval`. |
| `enable_logging(logger=None)` | Expone `log_error/warning/info/debug` al C. |

### Compilación

| Método | Descripción |
|---|---|
| `compile_string(src)` | Compila código C (`str` o `bytes`). Se puede llamar varias veces. |
| `compile_file(path)` | Compila un fichero `.c`. |
| `relocate()` | Enlaza en memoria. Solo se puede llamar una vez por instancia. |

### Uso (después de `relocate()`)

| Método | Descripción |
|---|---|
| `func(name, restype, *argtypes)` | Callable `ctypes` para cualquier firma. Usa `restype=None` para `void`. |
| `as_function(name, restype, argtypes)` | Igual que `func`, con los tipos de argumento en una lista. |
| `fast_build(name="build")` | Callable optimizado para `size_t f(uint32_t, uint8_t*, size_t)`. |
| `addr(name)`, `jit[name]`, `get(name, default)` | Dirección del símbolo como `int`. |
| `has(name)`, `name in jit` | Comprueba si el símbolo existe. |

### Utilidades

| Miembro | Descripción |
|---|---|
| `messages`, `last_error()`, `clear_messages()` | Diagnósticos de libtcc. |
| `closed`, `relocated` | Estado de la instancia. |
| `keep(name, obj)` | Mantiene vivo un objeto mientras viva la instancia. |
| `u8_buffer(obj)` | Array `ctypes` que comparte memoria con `obj` y lo ancla (no se puede redimensionar mientras exista). |
| `as_u8_ptr(obj)` | `POINTER(c_uint8)` a `obj`, anclado igual que el anterior. |
| `view_from_address(addr, n)` | `memoryview` escribible sobre memoria C cruda (no la mantiene viva). |
| `close()` | Libera el estado; las funciones obtenidas dejan de ser válidas. |

## Limitaciones y advertencias

- **El código C se ejecuta sin aislamiento.** Un error de punteros en el C compilado puede tumbar el proceso de Python, y compilar código no confiable equivale a ejecutarlo con los permisos de tu programa.
- **`close()` invalida las funciones obtenidas.** `fast_build()` lo detecta y lanza `ValueError`; las funciones `ctypes` no pueden comprobarlo, así que llamarlas después de `close()` es comportamiento indefinido.
- **Una instancia, un `relocate()`.** Para recargar código, crea una instancia nueva.
- **El logger de `enable_logging()` es global al módulo**, porque las funciones C no reciben contexto: la última llamada decide el logger de todas las instancias.
- **Las funciones `ctypes` liberan el GIL**, pero los callbacks a Python lo vuelven a tomar. `fast_build()` libera el GIL durante toda la llamada.
- **Código sin optimizar**: tcc genera código comparable a `gcc -O0`.
- **Sin builtins `__sync_*`**: TinyCC no los implementa; usa `<stdatomic.h>` en su lugar.
- **Solo Linux** en el build actual. `Makefile.tcc` tiene soporte inicial para macOS sin probar.

## Estructura del repositorio

```
.
├── Makefile          # build del módulo, tests y limpieza
├── Makefile.tcc      # build mínimo de libtcc y del runtime libtcc1
├── c2str.c           # genera tinycc/tccdefs_.h
├── tcc_compat.h      # compatibilidad de la ABI de tcc_relocate()
├── tccjit.pyx        # el módulo (Cython)
├── conftest.py       # fixtures de pytest
├── test_tccjit.py    # tests
├── README.md         # documentación en inglés
├── README.es.md      # documentación en español
├── LICENSE           # licencia dual: LGPL-2.1-or-later OR MIT
├── LICENSE-LGPL
├── LICENSE-MIT
└── tinycc/           # TinyCC 0.9.28rc (copia del upstream)
```

## Licencia

pytccgit tiene **licencia dual**: puedes usarlo bajo la **GNU Lesser General Public License, versión 2.1 o (a tu elección) cualquier versión posterior**, o bajo la **licencia MIT**, la que prefieras (`LGPL-2.1-or-later OR MIT`). Ver [`LICENSE`](LICENSE), [`LICENSE-LGPL`](LICENSE-LGPL) y [`LICENSE-MIT`](LICENSE-MIT). Cada fichero fuente lleva una cabecera `SPDX-License-Identifier`.

La licencia dual busca no imponer más restricciones que el propio TinyCC: la LGPL coincide con la licencia de TinyCC, y la opción MIT sigue la dirección de su proceso de relicenciamiento (ver más abajo).

El código de terceros incluido mantiene su propia licencia:

- **TinyCC** (`tinycc/`) se distribuye bajo la GNU LGPL (ver `tinycc/COPYING`). Algunos de sus autores han aceptado además relicenciar sus contribuciones bajo una licencia tipo MIT (ver `tinycc/RELICENSING`), pero eso no cubre todo el código, así que al conjunto le sigue aplicando la LGPL.
- **`tinycc/lib/atomic.S`**, parte del runtime `libtcc1`, está extraído de `libatomic` de GCC y tiene licencia `GPL-3.0-or-later WITH GCC-exception-3.1`. La excepción de runtime de GCC permite enlazarlo con código bajo cualquier licencia.

Elegir la opción MIT para pytccgit no cambia las condiciones de TinyCC: como el módulo enlaza `libtcc.a` de forma estática, quien distribuya binarios debe poner a disposición el código fuente correspondiente de TinyCC, incluidas sus modificaciones, como exige la LGPL. Basta con remitir a este repositorio público en la versión correspondiente.
