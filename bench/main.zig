//! `zig build bench [-- <results.json>]`: benchmarks with zig-bench, writing a JSON result file
//! (default `zig-out/bench.json`) that CI can compare against a stored baseline.
const std = @import("std");
const bench = @import("bench");
const http = @import("http");

const small = "GET /search?q=main+street&limit=10 HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n";
const large = "POST /collections/streets/documents HTTP/1.1\r\nHost: search.example.org\r\nUser-Agent: bench/1.0\r\n" ++
    "Accept: application/json\r\nAccept-Encoding: gzip, deflate\r\nAuthorization: Bearer 0123456789abcdef0123456789abcdef\r\n" ++
    "Content-Type: application/json\r\nContent-Length: 0\r\nConnection: keep-alive\r\nX-Request-Id: 7f3c2a\r\n\r\n";
var sink: usize = 0;

fn headSmall() void {
    const head = (http.server.parseHead(small, 16 * 1024, 1 << 20) catch unreachable).?;
    sink +%= head.head_len;
}

fn headLarge() void {
    const head = (http.server.parseHead(large, 16 * 1024, 1 << 20) catch unreachable).?;
    sink +%= head.head_len;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_path = if (args.len > 1) args[1] else "zig-out/bench.json";

    if (std.fs.path.dirname(out_path)) |dir| try std.Io.Dir.cwd().createDirPath(init.io, dir);

    var suite = bench.BenchmarkSuite.init(init.gpa, init.io);
    defer suite.deinit();
    try suite.add("request head, 3 headers", headSmall);
    try suite.add("request head, 9 headers", headLarge);
    suite.setBaseline(out_path);
    try suite.run();
    std.mem.doNotOptimizeAway(sink);
}
