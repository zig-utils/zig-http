---
name: http-development
description: Develop zig-http — high-performance HTTP/1.1 server library in Zig 0.17.1 with per-worker event loops (kqueue on macOS/FreeBSD, epoll + SO_REUSEPORT on Linux, Winsock2/WSAPoll on Windows), chunked SSE streaming, arena allocation, C99 ABI, and Bun FFI. Use when editing src/io.zig, src/server.zig, src/arena.zig, src/capi.zig, include/zig_http.h, or ts/index.ts.
---

# zig-http development

`zig-http` is a microsecond-latency HTTP/1.1 server library in Zig `0.17.1`
(pinned across `build.zig.zon`, `deps.yaml`, CI, and `README.md`).

## 1. Architecture map

- Readiness polling & platform I/O: [`src/io.zig`](../../../src/io.zig) (`kqueue` on macOS/FreeBSD, `epoll` + `SO_REUSEPORT` on Linux, `Winsock2`/`WSAPoll` on Windows)
- Worker server, HTTP/1.1 parser & SSE streaming: [`src/server.zig`](../../../src/server.zig) (`Server`, `Config`, `Handler`, chunked SSE streaming)
- Request arena allocator: [`src/arena.zig`](../../../src/arena.zig)
- Public module, CLI, C ABI & Bun FFI: [`src/lib.zig`](../../../src/lib.zig), [`src/main.zig`](../../../src/main.zig), [`src/capi.zig`](../../../src/capi.zig), [`include/zig_http.h`](../../../include/zig_http.h), [`ts/index.ts`](../../../ts/index.ts)

## 2. Invariants

- **One event loop per worker thread:** Keep connection state and per-request
  `arena` buffers thread-local with zero cross-worker lock contention on the
  hot path.
- **Cross-platform I/O parity:** Any change to `src/io.zig` or socket/poller
  lifecycles must preserve macOS `kqueue`, FreeBSD `kqueue`, Linux `epoll`, and
  Windows `Winsock2`/`WSAPoll` compilation and behavior.
- **Hostile HTTP safety:** Fuzz parser/chunked/header boundaries via
  [`tools/fuzz.zig`](../../../tools/fuzz.zig) and verify under `-Doptimize=safe`.
- **Keep C ABI & Bun FFI synchronized:** Update `include/zig_http.h`,
  `src/capi.zig`, and `ts/index.ts` together.

## 3. Commands

```bash
zig build test --summary all
zig build test -Doptimize=safe
zig build lib -Doptimize=fast
bun test ts
zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1
zig build bench -- zig-out/bench.json
bun scripts/check-pin.ts
```

## 4. Commit conventions

- Push small conventional commits directly to `origin/main` as the human author,
  with no `Co-Authored-By` trailers.
