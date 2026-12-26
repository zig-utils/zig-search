---
name: c-abi-and-ffi
description: Maintain zig-search's versioned C99 ABI (src/capi.zig, include/zig_search.h) and zero-copy Bun FFI binding (ts/index.ts). Use when exporting new search APIs, changing struct layouts, running zig build lib, bun test ts, or preparing Pantry/npm releases.
---

# zig-search C ABI and Bun FFI

## 1. Build and test the native + Bun surfaces

```bash
zig build lib -Doptimize=fast          # zig-out/lib static + shared + include/zig_search.h
zig build test                         # includes C smoke tests under tests/c
bun test ts                            # Bun FFI tests against zig-out
bun run check:pin                      # verify build.zig.zon, deps.yaml, CI, README, package.json
```

## 2. ABI discipline

- Follow the versioned `_v1` symbol and size-prefixed option struct pattern in
  [`src/capi.zig`](../../../src/capi.zig) and [`include/zig_search.h`](../../../include/zig_search.h).
- Keep [`ts/index.ts`](../../../ts/index.ts) and [`ts/index.test.ts`](../../../ts/index.test.ts)
  updated in the same commit as any C ABI change.
- Declare all Zig dependencies in `build.zig.zon` as Pantry registry tarballs
  with hashes, never relative paths. Never commit compiled binaries.
