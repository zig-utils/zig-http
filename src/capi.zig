//! The C ABI: the version only. Handlers are Zig functions, so the server itself is used from
//! Zig. Every exported symbol carries a `_v1` suffix.
const std = @import("std");
const http = @import("http");

export fn http_version_v1() u32 {
    const v = http.version;
    return @intCast(v.major * 10_000 + v.minor * 100 + v.patch);
}

test "version is encoded as major*10000 + minor*100 + patch" {
    const v = http.version;
    try std.testing.expectEqual(@as(u32, @intCast(v.major * 10_000 + v.minor * 100 + v.patch)), http_version_v1());
}
