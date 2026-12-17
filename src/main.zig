//! A server that answers every request with its method and path: `zig build run -- 8080`.
const std = @import("std");
const http = @import("http");

fn handle(_: *anyopaque, _: *http.Ctx, req: *const http.Request, res: *http.Response) void {
    res.content_type = "text/plain";
    res.writeBody(@tagName(req.method)) catch return;
    res.writeBody(" ") catch return;
    res.writeBody(req.path) catch return;
    res.writeBody("\n") catch return;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else 8080;

    var nothing: u8 = 0;
    var server = http.Server.init(init.gpa, .{ .address = http.Address.loopback(port) }, .{ .context = &nothing, .handle = handle });
    try server.start();
    defer server.stop();
    http.io.installTerminationHandler();
    std.debug.print("zig-http {f} on 127.0.0.1:{d}\n", .{ http.version, server.port });
    while (!http.io.termination_requested.load(.acquire)) http.io.sleepMs(100);
}
