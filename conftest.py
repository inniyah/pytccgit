# SPDX-FileCopyrightText: 2025-2026 Miriam Ruiz <miriam@debian.org>
# SPDX-License-Identifier: LGPL-2.1-or-later OR MIT
# Part of pytccgit: https://github.com/inniyah/pytccgit
"""Shared fixtures for the tccjit tests (runnable from any working directory)."""
import platform
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))

from tccjit import TccJIT  # noqa: E402

TCC_INCLUDE = ROOT / "tinycc" / "include"
RUNTIME = ROOT / "rtlib" / "libtcc1.a"

_MULTIARCH = {
    "x86_64": "x86_64-linux-gnu",
    "aarch64": "aarch64-linux-gnu",
    "arm64": "aarch64-linux-gnu",
    "riscv64": "riscv64-linux-gnu",
}


def sysinclude_dirs():
    """System include paths (Debian/Ubuntu-style multiarch)."""
    arch = platform.machine()
    triplet = _MULTIARCH.get(arch)
    if triplet is None and arch.startswith("arm"):
        triplet = "arm-linux-gnueabihf"
    dirs = [Path("/usr/include")]
    if triplet:
        dirs.append(Path("/usr/include") / triplet)
    return [d for d in dirs if d.is_dir()]


def make_jit(*extra_options):
    jit = TccJIT(
        sysinclude_dirs=sysinclude_dirs(),
        options=["-nostdlib", *extra_options],
        runtime=RUNTIME,
    )
    jit.add_include_path(TCC_INCLUDE)
    return jit


@pytest.fixture
def jit():
    with make_jit() as j:
        yield j
