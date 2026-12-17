//! An HTTP/1.1 server: one event loop per worker thread, each with its own listener, and
//! handlers that run to completion on the worker that read the request. See `server.zig`.
const std = @import("std");

pub const version = std.SemanticVersion{ .major = 0, .minor = 1, .patch = 0 };

pub const io = @import("io.zig");
pub const arena = @import("arena.zig");
pub const server = @import("server.zig");

pub const Server = server.Server;
pub const Config = server.Config;
pub const Handler = server.Handler;
pub const Ctx = server.Ctx;
pub const Request = server.Request;
pub const Response = server.Response;
pub const Method = server.Method;
pub const Header = server.Header;
pub const QueryParam = server.QueryParam;
pub const Address = io.Address;
pub const Deadline = io.Deadline;
pub const Arena = arena.Arena;

test {
    _ = io;
    _ = arena;
    _ = server;
}
