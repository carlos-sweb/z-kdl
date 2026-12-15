# z-kdl

Pure-Zig 0.17 **KDL v2.0.0** ([kdl.dev](https://kdl.dev/)) parser, AST, canonical serializer, and zero-libc C-ABI v1 library (`libzkdl`).

## Features
- 100% pure Zig 0.17, zero external C dependencies, zero-libc static musl compatible.
- Full KDL v2.0.0 specification: Unicode whitespace/newlines, identifier/quoted/multiline/raw strings, type annotations, decimal/hex/octal/binary/float/`#inf`/`#-inf`/`#nan`, `#true`/`#false`/`#null`, nested `/* */` comments, `/-` slashdash, line continuations, and canonical KDL serializer.
- Validated against the official `kdl-org/kdl` v2.0.0 conformance test suite (`zig build test-spec`).
- Stable C-ABI v1 (`include/zkdl.h`) with 14 precompiled targets (9 static + 5 dynamic).

## Quick Start

```bash
zig build test
zig build test-spec
```
