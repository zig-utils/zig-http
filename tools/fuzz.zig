//! Deterministic fuzzing of what reads bytes from outside: the request head, the query string
//! and percent-decoding. `zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1`.
const std = @import("std");
const http = @import("http");

const pieces = [_][]const u8{
    "GET ",             "POST ",           "PUT ", "DELETE ", "HEAD ",                "/",                 "/a/b?x=1&y=%20+",        " HTTP/1.1",                  " HTTP/1.0",            "\r\n",    "\n",
    "Content-Length: ", "content-length:", "0",    "7",       "18446744073709551616", "Connection: close", "Connection: keep-alive", "Transfer-Encoding: chunked", "Expect: 100-continue", "Host: a", ": ",
    "%",                "%zz",             "%4",   "&",       "=",                    "?",                 " ",                      "\x00",                       "\xff",
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const iterations = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 10_000;
    const seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 0x5eed_5eed;

    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    var buf: [512]u8 = undefined;
    var heads: usize = 0;
    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var len: usize = 0;
        if (random.boolean()) {
            // A head that is whole, or nearly: a few bytes of it are then spoiled.
            const methods = [_][]const u8{ "GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH", "BREW" };
            const lines = [_][]const u8{ "Host: a\r\n", "Content-Length: 3\r\n", "Content-Length: 99\r\n", "Connection: close\r\n", "Expect: 100-continue\r\n", "Transfer-Encoding: chunked\r\n", "X: y\r\n" };
            const written = std.fmt.bufPrint(&buf, "{s} /p{d}?a=%2{d}&b HTTP/1.{d}\r\n", .{ methods[random.uintLessThan(usize, methods.len)], random.uintLessThan(u8, 100), random.uintLessThan(u8, 10), random.uintLessThan(u8, 2) }) catch unreachable;
            len = written.len;
            for (0..random.uintLessThan(usize, 4)) |_| {
                const line = lines[random.uintLessThan(usize, lines.len)];
                @memcpy(buf[len..][0..line.len], line);
                len += line.len;
            }
            @memcpy(buf[len..][0..5], "\r\nabc");
            len += 5;
            if (random.uintLessThan(u8, 3) == 0) len -= random.uintLessThan(usize, 6);
            for (0..random.uintLessThan(usize, 3)) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
        }
        while (len < buf.len - 32 and random.uintLessThan(u8, 12) != 0) {
            if (random.boolean()) {
                const piece = pieces[random.uintLessThan(usize, pieces.len)];
                @memcpy(buf[len..][0..piece.len], piece);
                len += piece.len;
            } else {
                buf[len] = random.int(u8);
                len += 1;
            }
        }
        const input = buf[0..len];
        const max_header = 1 + random.uintLessThan(usize, 256);
        const max_body = random.uintLessThan(usize, 64);
        if (http.server.parseHead(input, max_header, max_body)) |maybe| {
            if (maybe) |head| {
                heads += 1;
                // What a head says of itself stays inside what was read and what is allowed.
                if (head.head_len > input.len or head.head_len > max_header + 4) return error.HeadPastInput;
                if (head.content_length > max_body) return error.BodyPastLimit;
                if (head.headers_start > head.head_len) return error.HeadersPastHead;
                const target_at = @intFromPtr(head.target.ptr) - @intFromPtr(input.ptr);
                if (target_at + head.target.len > head.head_len) return error.TargetPastHead;
            }
        } else |_| {}
        const decoded = try http.server.urlDecode(arena, input);
        if (decoded.len > input.len) return error.DecodedLonger;
        for (try http.server.parseQuery(arena, input)) |param| {
            if (param.key.len + param.value.len > input.len) return error.QueryLonger;
        }
    }
    std.debug.print("fuzz ok: {d} cases, {d} whole heads, seed {d}\n", .{ iterations, heads, seed });
}
