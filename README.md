# zig-http

An HTTP/1.1 server library in Zig, built for services that answer in microseconds.

- **One event loop per worker thread**, each with its own readiness poller (kqueue on macOS, epoll on Linux). On Linux every worker has its own `SO_REUSEPORT` listener and the kernel spreads connections across them. macOS gives every connection to one such listener, so there one thread accepts and gives each worker its turn.
- **Handlers run to completion** on the worker that read the request. A handler gets the request, a response to fill, a per-request arena and a deadline.
- **Slow answers can be given later.** A handler that would keep its worker from the other connections calls `ctx.later()`, returns, and lets any thread fill in the response and `finish()` it. The request body stays in place until then, and requests behind it on the same connection wait their turn.
- **Requests are parsed in place** from the connection's read buffer. Keep-alive and pipelining are supported, with `Expect: 100-continue`.
- **Responses are written with `writev`** straight from arena memory. A response the socket cannot take at once keeps its arena until the last byte is sent, while the worker goes on with other connections.
- **No allocation once warm:** a worker that has seen its largest request does not call the backing allocator again. A byte cap per request turns a runaway request into a 413.
- **Limits and deadlines:** header and body size limits, a deadline for finishing a request once its first byte has arrived, an idle timeout, and a drain at shutdown.

Linux and macOS. TLS is left to a proxy in front. This code began as the server of [zig-routing](https://github.com/zig-utils/zig-routing) and is shared with [zig-search](https://github.com/zig-utils/zig-search).

## Use

```zig
const std = @import("std");
const http = @import("http");

fn handle(_: *anyopaque, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
    _ = ctx;
    res.content_type = "text/plain";
    res.writeBody(req.path) catch return;
}

pub fn main(init: std.process.Init) !void {
    var state: u8 = 0;
    var server = http.Server.init(init.gpa, .{ .address = http.Address.loopback(8080) }, .{ .context = &state, .handle = handle });
    try server.start();
    defer server.stop();
    http.io.installTerminationHandler();
    while (!http.io.termination_requested.load(.acquire)) http.io.sleepMs(100);
}
```

`zig build run -- 8080` runs a server like this one.

## Requirements

- Zig `0.17.0-dev.1857+3c46da14d`. `pantry install` provides it from `deps.yaml`.
- Bun 1.3.14 or newer, only for the version check in `ts/`.

## Commands

```sh
zig build test                  # every Zig module plus the C smoke test
zig build test -Doptimize=safe  # the same with ReleaseSafe
zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1
zig build bench -- zig-out/bench.json
zig build lib                   # the C ABI (the version only) as a static and a shared library
```

## Layout

| File | What it holds |
|---|---|
| `src/server.zig` | request parsing, the worker loop, responses |
| `src/io.zig` | the only file that talks to the operating system: clocks, sockets, polling |
| `src/arena.zig` | per-request memory with a byte cap |
| `tools/fuzz.zig` | deterministic fuzzing of the request head and query parsing |

## License

MIT
