# ABI-only async integration

With `moonbitlang/core/async` integrated into the MoonBit standard library, the
C ABI build compiles directly against `moonbitlang/core/async` without patching
`.mooncakes` or rewriting generated C.

- `c_abi/runtime/runtime.mbt` catches all exceptions inside the owner loop so
  `core/async/integration.mbt`'s `exit(1)` path is unreachable.
- `c_abi/runtime/embedded_signal.c` replaces the signal stub object so host
  process signal handlers are untouched.
- `scripts/build/build_cabi.mbtx` verifies that the generated ABI C contains no
  `exit(` outside `core/async/integration.mbt`.

`integration.mbt` in this directory is retained as a historical reference
derived from `moonbitlang/core/async` (Copyright 2025-2026 International
Digital Economy Academy, Apache-2.0).
