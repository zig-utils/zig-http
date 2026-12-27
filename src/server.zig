//! HTTP/1.1 server: one event loop per worker thread, run-to-completion
//! handlers, no hand-offs.
//!
//! Every worker owns a SO_REUSEPORT
//! listener, a readiness poller and a request arena; the kernel spreads
//! connections across workers. Requests are parsed in place from the
//! connection's read buffer, keep-alive and pipelining are supported, and
//! responses are written with writev straight from arena buffers. Partial
//! responses retain their arena until their last byte is sent. A read
//! deadline bounds the time allowed to finish a request.

const std = @import("std");
const io = @import("io.zig");
const arena_mod = @import("arena.zig");
const Allocator = std.mem.Allocator;

pub const Method = enum { GET, POST, PUT, DELETE, HEAD, OPTIONS, PATCH, other };

pub const Header = struct { name: []const u8, value: []const u8 };
pub const QueryParam = struct { key: []const u8, value: []const u8 };

pub const Request = struct {
    method: Method,
    /// The raw request target ("/route?json=...").
    target: []const u8,
    /// Path without the query string.
    path: []const u8,
    /// Query parameters, percent-decoded ('+' is a space), in order.
    query: []const QueryParam,
    headers: []const Header,
    body: []const u8,
    /// If set, consume the body through Later.bodyReader instead.
    streaming: bool = false,
    keep_alive: bool,

    /// Case-insensitive header lookup.
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json;charset=utf-8",
    /// The `Access-Control-Allow-Origin` of the answer. Null leaves the header out, for a
    /// handler that decides for itself which origins may read it.
    allow_origin: ?[]const u8 = "*",
    /// Extra header lines, each "Name: value" without CRLF.
    extra_headers: std.ArrayList([]const u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    gpa: Allocator,

    pub fn writeBody(self: *Response, bytes: []const u8) Allocator.Error!void {
        try self.body.appendSlice(self.gpa, bytes);
    }

    pub fn addHeader(self: *Response, line: []const u8) Allocator.Error!void {
        try self.extra_headers.append(self.gpa, line);
    }
};

/// What a handler can see of the worker running it.
pub const Ctx = struct {
    worker_id: usize,
    arena: *arena_mod.Arena,
    /// Scratch retained by the worker even while response memory is queued.
    scratch: ?*arena_mod.Arena = null,
    stream: ?io.Stream = null,
    deadline: io.Deadline,
    /// Where the request came from, when a worker runs the handler.
    origin: ?Origin = null,
    deferred: ?*Later = null,
    upload: ?Upload = null,

    const Origin = struct { worker: *Worker, conn: *Conn, slot: usize };

    /// For a request whose answer would keep the worker from its other connections: the
    /// handler returns at once, and whichever thread has the answer writes it to `res` of
    /// what this gives and calls `finish`. Until then `req.body` stays where it is; the rest
    /// of the request is gone when the handler returns, so what is needed of it is copied
    /// first, into `allocator()`. The response the handler was given is not sent.
    ///
    /// Null when the answer has to be given now: the handler was called with no worker, or
    /// there is no memory.
    pub fn later(self: *Ctx) ?*Later {
        if (self.deferred) |already| return already;
        const origin = self.origin orelse return null;
        const worker = origin.worker;
        const gpa = worker.server.gpa;
        const made = gpa.create(Later) catch return null;
        made.* = .{
            .arena = worker.spare_arenas.pop() orelse .init(gpa, .{ .cap_bytes = worker.server.config.arena_cap_bytes }),
            .res = undefined,
            .done = worker.done,
            .upload = self.upload,
            .deadline = self.deadline,
            .stopping = &worker.server.stopping,
            .conn = origin.conn,
            .slot = origin.slot,
        };
        made.res = .{ .gpa = made.arena.allocator() };
        self.deferred = made;
        return made;
    }

    /// True when the client disconnected or the deadline passed. Long loops
    /// call this every few thousand iterations.
    pub fn cancelled(self: *const Ctx) bool {
        return self.deadline.expired() or if (self.stream) |stream| stream.peerClosed() else false;
    }
};

/// An answer that is given after the handler has returned, by any thread. See `Ctx.later`.
pub const Later = struct {
    upload: ?Upload = null,
    deadline: io.Deadline = .none,
    stopping: ?*const std.atomic.Value(bool) = null,

    arena: arena_mod.Arena,
    res: Response,
    done: *Done,
    conn: *Conn,
    slot: usize,
    total: usize = 0,
    keep_alive: bool = false,
    head_only: bool = false,
    streamed: bool = false,
    next: ?*Later = null,

    pub fn cancelled(self: *const Later) bool {
        return self.deadline.expired() or (self.stopping != null and self.stopping.?.load(.acquire)) or self.conn.stream.peerClosed();
    }

    /// Call once from the deferred handler. The returned reader borrows the
    /// buffered request prefix and owns the remaining socket reads until finish.
    pub fn bodyReader(self: *Later) !*std.Io.Reader {
        const body = self.upload orelse return error.NotStreaming;
        if (body.opened) return error.AlreadyReading;
        const a = self.allocator();
        const state = try a.create(BodyReader);
        state.* = .{
            .later = self,
            .prefix = body.prefix,
            .budget = body.max_bytes,
            .raw = .{ .buffer = try a.alloc(u8, 16384), .seek = 0, .end = 0, .vtable = &.{ .stream = BodyReader.receive } },
            .http = undefined,
            .framed = undefined,
            .interface = .{ .buffer = try a.alloc(u8, 32768), .seek = 0, .end = 0, .vtable = &.{ .stream = BodyReader.read } },
        };
        state.http = .{ .in = &state.raw, .interface = undefined, .state = .received_head, .max_head_len = 16384, .side = .request };
        state.framed = state.http.bodyReader(try a.alloc(u8, 8192), if (body.chunked) .chunked else .none, body.length);
        self.upload.?.opened = true;
        return &state.interface;
    }

    /// Memory that lasts until the answer is sent.
    pub fn allocator(self: *Later) Allocator {
        return self.arena.allocator();
    }

    fn writeStreamAll(self: *Later, bytes: []const u8) io.Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            if (self.deadline.expired() or (self.stopping != null and self.stopping.?.load(.acquire))) return error.BrokenPipe;
            const n = self.conn.stream.write(bytes[off..]) catch |e| switch (e) {
                error.WouldBlock => {
                    io.sleepMs(1);
                    continue;
                },
                else => return e,
            };
            if (n == 0) return error.BrokenPipe;
            off += n;
        }
    }

    /// Starts an HTTP/1.1 chunked Server-Sent Events (`text/event-stream`) response directly
    /// from a background thread while the worker holds this connection awaiting.
    pub fn beginSse(self: *Later, status: u16, allow_origin: ?[]const u8) io.Error!void {
        var hdr_buf: [512]u8 = undefined;
        const head = if (allow_origin) |origin|
            std.fmt.bufPrint(
                &hdr_buf,
                "HTTP/1.1 {d} {s}\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: close\r\nTransfer-Encoding: chunked\r\nAccess-Control-Allow-Origin: {s}\r\n\r\n",
                .{ status, reason(status), origin },
            ) catch return error.InvalidArgument
        else
            std.fmt.bufPrint(
                &hdr_buf,
                "HTTP/1.1 {d} {s}\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n",
                .{ status, reason(status) },
            ) catch return error.InvalidArgument;
        try self.writeStreamAll(head);
        self.streamed = true;
    }

    /// Writes one HTTP/1.1 chunked payload frame after `beginSse`.
    pub fn writeChunk(self: *Later, payload: []const u8) io.Error!void {
        if (payload.len == 0) return;
        var len_buf: [32]u8 = undefined;
        const prefix = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{payload.len}) catch return error.InvalidArgument;
        try self.writeStreamAll(prefix);
        try self.writeStreamAll(payload);
        try self.writeStreamAll("\r\n");
    }

    /// Formats and immediately flushes one Server-Sent Event (`event:` optional, `data:` lines).
    pub fn writeSseEvent(self: *Later, event_name: ?[]const u8, data: []const u8) io.Error!void {
        var buf: std.ArrayList(u8) = .empty;
        const a = self.allocator();
        if (event_name) |ev| {
            buf.appendSlice(a, "event: ") catch return error.OutOfMemory;
            buf.appendSlice(a, ev) catch return error.OutOfMemory;
            buf.append(a, '\n') catch return error.OutOfMemory;
        }
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            buf.appendSlice(a, "data: ") catch return error.OutOfMemory;
            buf.appendSlice(a, line) catch return error.OutOfMemory;
            buf.append(a, '\n') catch return error.OutOfMemory;
        }
        buf.append(a, '\n') catch return error.OutOfMemory;
        try self.writeChunk(buf.items);
    }

    /// Terminates a chunked SSE stream and hands the connection back to the worker to close.
    pub fn finishStream(self: *Later) void {
        if (self.streamed) {
            self.writeStreamAll("0\r\n\r\n") catch {};
        }
        self.finish();
    }

    /// Sends `res`. Nothing of this may be touched afterwards. Every `Later` has to be
    /// finished: a server that is stopping waits for each.
    pub fn finish(self: *Later) void {
        const done = self.done;
        done.mutex.lock();
        defer done.mutex.unlock();
        self.next = done.head;
        done.head = self;
        // Under the lock, so that the pipe is not closed between the two.
        done.pipe.wake();
    }
};

const Upload = struct {
    prefix: []const u8,
    length: usize,
    max_bytes: usize,
    chunked: bool,
    opened: bool = false,
    too_large: bool = false,
};

const BodyReader = struct {
    later: *Later,
    prefix: []const u8,
    budget: usize,
    raw: std.Io.Reader,
    http: std.http.Reader,
    framed: *std.Io.Reader,
    interface: std.Io.Reader,

    fn receive(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *BodyReader = @fieldParentPtr("raw", r);
        if (self.prefix.len != 0) {
            const n = try w.write(self.prefix[0..limit.minInt(self.prefix.len)]);
            self.prefix = self.prefix[n..];
            return n;
        }
        var bytes: [16384]u8 = undefined;
        while (true) {
            if (self.later.deadline.expired() or self.later.stopping.?.load(.acquire)) return error.ReadFailed;
            const n = self.later.conn.stream.read(limit.slice(&bytes)) catch |err| switch (err) {
                error.WouldBlock => {
                    io.sleepMs(1);
                    continue;
                },
                else => return error.ReadFailed,
            };
            // A complete transfer ends in the framing layer. Socket EOF
            // while that layer still needs bytes is a truncated upload.
            if (n == 0) return error.ReadFailed;
            try w.writeAll(bytes[0..n]);
            return n;
        }
    }

    fn read(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *BodyReader = @fieldParentPtr("interface", r);
        if (self.budget == 0) {
            _ = try self.framed.takeByte();
            self.later.upload.?.too_large = true;
            return error.ReadFailed;
        }
        const n = try self.framed.stream(w, .limited(limit.minInt(self.budget)));
        self.budget -= n;
        return n;
    }
};

/// The answers other threads have finished for one worker.
const Done = struct {
    mutex: io.Mutex = .{},
    head: ?*Later = null,
    pipe: io.Pipe,
};

pub const Handler = struct {
    context: *anyopaque,
    handle: *const fn (context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void,
};

pub const Config = struct {
    address: io.Address = io.Address.loopback(8002),
    /// Worker threads; 0 means one per CPU.
    threads: usize = 0,
    max_header_bytes: usize = 16 * 1024,
    max_body_bytes: usize = 64 * 1024 * 1024,
    idle_timeout_ms: u32 = 60_000,
    /// Time to finish reading a request after its first byte. Zero disables it.
    read_timeout_ms: u32 = 30_000,
    /// Per-request processing budget handed to handlers as a deadline.
    request_timeout_ms: ?u64 = 120_000,
    /// Time to drain writes at shutdown. Null uses the idle timeout.
    drain_timeout_ms: ?u64 = null,
    arena_cap_bytes: usize = 512 * 1024 * 1024,
    max_connections_per_worker: usize = 8192,
    /// Aggregate capacity of all connection input buffers, including requests
    /// held by deferred handlers. Zero disables shared accounting.
    max_buffered_bytes: usize = 0,
    /// Opt in selected requests for streaming, including chunked transfer.
    /// Streamed uploads use a dedicated connection that closes after response.
    stream_body: ?*const fn (Method, []const u8, []const u8) bool = null,
};

// ---------------------------------------------------------------------------
// Request head parsing
// ---------------------------------------------------------------------------

pub const ParseError = error{ BadRequest, HeaderTooLarge, BodyTooLarge, LengthRequired, Unsupported };

pub const Head = struct {
    method: Method,
    target: []const u8,
    headers_start: usize,
    head_len: usize,
    content_length: usize,
    keep_alive: bool,
    expect_continue: bool,
    content_type: []const u8 = "",
    chunked: bool = false,
    streaming: bool = false,
};

/// Parses a request head from the start of `buf`. Returns null when the
/// head is not complete yet.
pub fn parseHead(buf: []const u8, max_header: usize, max_body: usize) ParseError!?Head {
    return parseRequest(buf, max_header, max_body, null);
}

fn parseRequest(buf: []const u8, max_header: usize, max_body: usize, selector: ?*const fn (Method, []const u8, []const u8) bool) ParseError!?Head {
    var length_set = false;
    const end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        if (buf.len > max_header) return error.HeaderTooLarge;
        return null;
    };
    if (end + 4 > max_header) return error.HeaderTooLarge;
    const line_end = std.mem.indexOf(u8, buf[0..end], "\r\n") orelse end;
    const line = buf[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return error.BadRequest;
    const sp2 = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.BadRequest;
    if (sp2 <= sp1) return error.BadRequest;
    const version = line[sp2 + 1 ..];
    const http10 = std.mem.eql(u8, version, "HTTP/1.0");
    if (!http10 and !std.mem.eql(u8, version, "HTTP/1.1")) return error.BadRequest;
    const method = std.meta.stringToEnum(Method, line[0..sp1]) orelse .other;
    const target = line[sp1 + 1 .. sp2];
    if (target.len == 0) return error.BadRequest;

    var head: Head = .{ .method = method, .target = target, .headers_start = @min(line_end + 2, end), .head_len = end + 4, .content_length = 0, .keep_alive = !http10, .expect_continue = false };
    var it = std.mem.splitSequence(u8, buf[head.headers_start..end], "\r\n");
    while (it.next()) |h| {
        if (h.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse return error.BadRequest;
        const name = std.mem.trim(u8, h[0..colon], " \t");
        const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (length_set or head.chunked or value.len == 0) return error.BadRequest;
            for (value) |c| if (!std.ascii.isDigit(c)) return error.BadRequest;
            length_set = true;
            head.content_length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
            if (head.content_length > max_body) return error.BodyTooLarge;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.eqlIgnoreCase(value, "chunked")) {
                if (length_set or head.chunked or http10) return error.BadRequest;
                head.chunked = true;
            } else if (!std.ascii.eqlIgnoreCase(value, "identity")) return error.Unsupported;
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            head.content_type = value;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (std.ascii.eqlIgnoreCase(value, "close")) head.keep_alive = false;
            if (std.ascii.eqlIgnoreCase(value, "keep-alive")) head.keep_alive = true;
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            if (std.ascii.eqlIgnoreCase(value, "100-continue")) head.expect_continue = true;
        }
    }
    if (selector) |select| head.streaming = select(head.method, head.target, head.content_type);
    if (head.chunked and !head.streaming) return error.Unsupported;
    if (head.streaming) head.keep_alive = false;
    return head;
}

fn collectHeaders(arena: Allocator, buf: []const u8, head: Head) Allocator.Error![]Header {
    var list: std.ArrayList(Header) = .empty;
    var it = std.mem.splitSequence(u8, buf[head.headers_start .. head.head_len - 4], "\r\n");
    while (it.next()) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        try list.append(arena, .{ .name = std.mem.trim(u8, h[0..colon], " \t"), .value = std.mem.trim(u8, h[colon + 1 ..], " \t") });
    }
    return list.items;
}

/// Percent-decodes `s` ('+' is a space) into memory from `arena`.
pub fn urlDecode(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, s, "%+") == null) return s;
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '+') {
            out[n] = ' ';
        } else if (s[i] == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                out[n] = '%';
                n += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                out[n] = '%';
                n += 1;
                continue;
            };
            out[n] = hi * 16 + lo;
            i += 2;
        } else {
            out[n] = s[i];
        }
        n += 1;
    }
    return out[0..n];
}

pub fn parseQuery(arena: Allocator, qs: []const u8) Allocator.Error![]QueryParam {
    var list: std.ArrayList(QueryParam) = .empty;
    var it = std.mem.splitScalar(u8, qs, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const k = if (eq) |e| pair[0..e] else pair;
        const v = if (eq) |e| pair[e + 1 ..] else "";
        try list.append(arena, .{ .key = try urlDecode(arena, k), .value = try urlDecode(arena, v) });
    }
    return list.items;
}

// ---------------------------------------------------------------------------
// Response serialization
// ---------------------------------------------------------------------------

pub fn reason(status: u16) []const u8 {
    return switch (status) {
        100 => "Continue",
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        411 => "Length Required",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        504 => "Gateway Time-out",
        else => "Unknown",
    };
}

fn writeHead(arena: Allocator, res: *const Response, keep_alive: bool) Allocator.Error![]const u8 {
    var head: std.ArrayList(u8) = .empty;
    try head.print(arena, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\n", .{ res.status, reason(res.status), res.content_type });
    if (res.allow_origin) |origin| try head.print(arena, "Access-Control-Allow-Origin: {s}\r\n", .{origin});
    try head.print(arena, "Content-Length: {d}\r\nConnection: {s}\r\n", .{ res.body.items.len, if (keep_alive) "keep-alive" else "close" });
    for (res.extra_headers.items) |h| {
        try head.appendSlice(arena, h);
        try head.appendSlice(arena, "\r\n");
    }
    try head.appendSlice(arena, "\r\n");
    return head.items;
}

// ---------------------------------------------------------------------------
// Server
// ---------------------------------------------------------------------------

const Pending = struct {
    // At most one interim response followed by one final header and body.
    parts: [3][]const u8 = undefined,
    count: usize = 0,
    arena: ?arena_mod.Arena = null,

    fn append(self: *Pending, buffers: []const []const u8) void {
        for (buffers) |bytes| {
            if (bytes.len == 0) continue;
            self.parts[self.count] = bytes;
            self.count += 1;
        }
    }

    fn consume(self: *Pending, bytes: usize) void {
        var remaining = bytes;
        var complete: usize = 0;
        while (complete < self.count and remaining >= self.parts[complete].len) : (complete += 1) {
            remaining -= self.parts[complete].len;
        }
        if (complete < self.count) self.parts[complete] = self.parts[complete][remaining..];
        self.count -= complete;
        std.mem.copyForwards([]const u8, self.parts[0..self.count], self.parts[complete..][0..self.count]);
    }
};

const Conn = struct {
    stream: io.Stream,
    /// Where the worker keeps it.
    slot: usize = 0,
    in: std.ArrayList(u8) = .empty,
    pending: Pending = .{},
    last_active_ns: u64,
    read_deadline: io.Deadline = .none,
    close_after_flush: bool = false,
    sent_continue: bool = false,
    buffered_target: usize = 0,
    /// Its request is being answered by another thread: nothing is read or dropped meanwhile.
    awaiting: bool = false,
};

const listener_token: u64 = std.math.maxInt(u64);
const inbox_token: u64 = std.math.maxInt(u64) - 1;
const done_token: u64 = std.math.maxInt(u64) - 2;

/// Connections another thread accepted for a worker, and the pipe that tells it so.
const Inbox = struct {
    mutex: io.Mutex = .{},
    streams: std.ArrayList(io.Stream) = .empty,
    pipe: io.Pipe,
};

pub const Server = struct {
    gpa: Allocator,
    config: Config,
    handler: Handler,
    buffered: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    threads: std.ArrayList(std.Thread) = .empty,
    /// Where the kernel does not spread connections over the workers' listeners: the thread
    /// that accepts them all, and where it leaves them for each worker.
    acceptor: ?std.Thread = null,
    inboxes: []Inbox = &.{},
    dones: []Done = &.{},
    /// The bound port (useful when listening on port 0).
    port: u16 = 0,

    pub fn init(gpa: Allocator, config: Config, handler: Handler) Server {
        return .{ .gpa = gpa, .config = config, .handler = handler };
    }

    /// Starts the workers. Each binds its own SO_REUSEPORT listener where the kernel spreads
    /// connections over them. Where it does not, one more thread accepts every connection and
    /// gives each worker its turn.
    pub fn start(self: *Server) !void {
        if (self.threads.items.len != 0) return error.AlreadyRunning;
        const n = if (self.config.threads == 0) std.Thread.getCpuCount() catch 1 else self.config.threads;
        try self.threads.ensureTotalCapacity(self.gpa, n);
        self.stopping.store(false, .release);
        errdefer self.stop();
        // Bind the first listener here so port 0 resolves to one port for all workers.
        var first: ?io.Listener = try io.Listener.listen(self.config.address, .{ .reuse_port = true, .nonblocking = true });
        defer if (first) |listener| listener.close();
        self.port = try first.?.port();
        var addr = self.config.address;
        addr.port = self.port;
        self.dones = try self.gpa.alloc(Done, n);
        {
            var made: usize = 0;
            errdefer {
                for (self.dones[0..made]) |done| done.pipe.deinit();
                self.gpa.free(self.dones);
                self.dones = &.{};
            }
            for (self.dones) |*done| {
                done.* = .{ .pipe = try io.Pipe.init() };
                made += 1;
            }
        }
        if (!io.Listener.spreads) {
            self.inboxes = try self.gpa.alloc(Inbox, n);
            var made: usize = 0;
            errdefer {
                for (self.inboxes[0..made]) |inbox| inbox.pipe.deinit();
                self.gpa.free(self.inboxes);
                self.inboxes = &.{};
            }
            for (self.inboxes) |*inbox| {
                inbox.* = .{ .pipe = try io.Pipe.init() };
                made += 1;
            }
            for (0..n) |i| {
                var worker = try Worker.init(self, i, null, &self.inboxes[i], &self.dones[i]);
                errdefer worker.deinit();
                self.threads.appendAssumeCapacity(try std.Thread.spawn(.{}, workerMain, .{worker}));
            }
            var poller = try io.Poller.init();
            errdefer poller.deinit();
            self.acceptor = try std.Thread.spawn(.{}, acceptLoop, .{ self, first.?, poller });
            first = null;
            return;
        }
        for (0..n) |i| {
            const listener = if (first) |initial| owned: {
                first = null;
                break :owned initial;
            } else try io.Listener.listen(addr, .{ .reuse_port = true, .nonblocking = true });
            var worker = Worker.init(self, i, listener, null, &self.dones[i]) catch |err| {
                listener.close();
                return err;
            };
            errdefer worker.deinit();
            self.threads.appendAssumeCapacity(try std.Thread.spawn(.{}, workerMain, .{worker}));
        }
    }

    /// Stops accepting, finishes in-flight requests, closes connections.
    pub fn stop(self: *Server) void {
        self.stopping.store(true, .release);
        if (self.acceptor) |thread| thread.join();
        self.acceptor = null;
        for (self.threads.items) |t| t.join();
        self.threads.deinit(self.gpa);
        self.threads = .empty;
        for (self.inboxes) |*inbox| {
            for (inbox.streams.items) |stream| stream.close();
            inbox.streams.deinit(self.gpa);
            inbox.pipe.deinit();
        }
        self.gpa.free(self.inboxes);
        self.inboxes = &.{};
        for (self.dones) |*done| {
            // Whoever finished last may still hold it.
            done.mutex.lock();
            done.mutex.unlock();
            done.pipe.deinit();
        }
        self.gpa.free(self.dones);
        self.dones = &.{};
    }

    /// Accepts every connection and leaves each for the next worker in turn.
    fn acceptLoop(self: *Server, listener: io.Listener, initial_poller: io.Poller) void {
        var poller = initial_poller;
        defer listener.close();
        defer poller.deinit();
        var next: usize = 0;
        var events: [1]io.Event = undefined;
        while (!self.stopping.load(.acquire)) {
            poller.arm(listener.fd, listener_token, .read) catch {};
            _ = poller.wait(&events, 50) catch continue;
            while (!self.stopping.load(.acquire)) {
                const stream = listener.accept() catch break;
                const inbox = &self.inboxes[next % self.inboxes.len];
                next += 1;
                inbox.mutex.lock();
                const kept = if (inbox.streams.append(self.gpa, stream)) true else |_| false;
                inbox.mutex.unlock();
                if (kept) inbox.pipe.wake() else stream.close();
            }
        }
    }
};

fn workerMain(initial: Worker) void {
    var worker = initial;
    defer worker.deinit();
    worker.run();
}

const Worker = struct {
    server: *Server,
    id: usize,
    listener: ?io.Listener,
    inbox: ?*Inbox,
    done: *Done,
    /// Requests whose answers other threads have yet to finish.
    outstanding: usize = 0,
    poller: io.Poller,
    arena: arena_mod.Arena,
    scratch: arena_mod.Arena,
    spare_arenas: std.ArrayList(arena_mod.Arena) = .empty,
    conns: std.ArrayList(?*Conn) = .empty,
    free_slots: std.ArrayList(usize) = .empty,
    live: usize = 0,

    fn init(server: *Server, id: usize, listener: ?io.Listener, inbox: ?*Inbox, done: *Done) !Worker {
        var poller = try io.Poller.init();
        errdefer poller.deinit();
        if (listener) |own| try poller.arm(own.fd, listener_token, .read);
        if (inbox) |from| try poller.arm(from.pipe.read_fd, inbox_token, .read);
        try poller.arm(done.pipe.read_fd, done_token, .read);
        const memory: arena_mod.ArenaOptions = .{ .cap_bytes = server.config.arena_cap_bytes };
        return .{
            .server = server,
            .id = id,
            .listener = listener,
            .inbox = inbox,
            .done = done,
            .poller = poller,
            .arena = .init(server.gpa, memory),
            .scratch = .init(server.gpa, memory),
        };
    }

    fn deinit(self: *Worker) void {
        for (self.conns.items) |slot| if (slot) |c| self.closeConn(c);
        self.conns.deinit(self.server.gpa);
        self.free_slots.deinit(self.server.gpa);
        if (self.listener) |l| l.close();
        self.poller.deinit();
        self.arena.deinit();
        self.scratch.deinit();
        for (self.spare_arenas.items) |*arena| arena.deinit();
        self.spare_arenas.deinit(self.server.gpa);
    }

    fn run(self: *Worker) void {
        var events: [64]io.Event = undefined;
        const sweep_ms = 100;
        const sweep_ns = sweep_ms * std.time.ns_per_ms;
        var next_sweep = io.monotonicNs() +| sweep_ns;
        var shutdown: ?io.Deadline = null;
        while (true) {
            if (self.server.stopping.load(.acquire)) {
                if (shutdown == null) {
                    if (self.listener) |listener| listener.close();
                    self.listener = null;
                    self.closeAfterPending();
                    const config = self.server.config;
                    shutdown = io.Deadline.fromNowMs(config.drain_timeout_ms orelse config.idle_timeout_ms);
                }
                // An answer another thread still owes is waited for, whatever the time.
                if (self.outstanding == 0 and (self.live == 0 or shutdown.?.expired())) return;
            }
            const ready = self.poller.wait(&events, sweep_ms) catch continue;
            for (ready) |ev| {
                if (ev.token == listener_token) {
                    self.acceptAll();
                    continue;
                }
                if (ev.token == inbox_token) {
                    self.takeInbox();
                    continue;
                }
                if (ev.token == done_token) {
                    self.takeDone();
                    continue;
                }
                const slot: usize = @intCast(ev.token);
                const conn = (if (slot < self.conns.items.len) self.conns.items[slot] else null) orelse continue;
                self.service(slot, conn, ev);
            }
            const now = io.monotonicNs();
            if (now >= next_sweep) {
                next_sweep = now +| sweep_ns;
                self.sweepConnections(now);
            }
        }
    }

    fn acceptAll(self: *Worker) void {
        const l = self.listener orelse return;
        for (0..64) |_| {
            if (self.server.stopping.load(.acquire)) break;
            const stream = l.accept() catch break;
            self.adopt(stream);
        }
        self.poller.arm(l.fd, listener_token, .read) catch {};
    }

    /// Takes the connections that were accepted for this worker by another thread.
    fn takeInbox(self: *Worker) void {
        const inbox = self.inbox orelse return;
        inbox.pipe.drain();
        inbox.mutex.lock();
        var taken = inbox.streams;
        inbox.streams = .empty;
        inbox.mutex.unlock();
        defer taken.deinit(self.server.gpa);
        for (taken.items) |stream| self.adopt(stream);
        self.poller.arm(inbox.pipe.read_fd, inbox_token, .read) catch {};
    }

    /// Sends the answers other threads have finished.
    fn takeDone(self: *Worker) void {
        const done = self.done;
        done.pipe.drain();
        done.mutex.lock();
        var next = done.head;
        done.head = null;
        done.mutex.unlock();
        while (next) |later| {
            next = later.next;
            self.complete(later);
        }
        self.poller.arm(done.pipe.read_fd, done_token, .read) catch {};
    }

    fn complete(self: *Worker, later: *Later) void {
        const conn = later.conn;
        const slot = later.slot;
        const cfg = self.server.config;
        self.outstanding -= 1;
        conn.awaiting = false;
        conn.last_active_ns = io.monotonicNs();
        if (later.streamed) {
            var arena = later.arena;
            arena.deinit();
            self.server.gpa.destroy(later);
            return self.drop(slot, conn);
        }
        const a = later.arena.allocator();
        if (later.arena.cap_exceeded) {
            later.res = .{ .gpa = a, .status = 413 };
            later.arena.cap_exceeded = false;
        }
        const keep = later.keep_alive and !self.server.stopping.load(.acquire);
        const head_bytes: ?[]const u8 = writeHead(a, &later.res, keep) catch null;
        const body: []const u8 = if (later.head_only) "" else later.res.body.items;
        // The request leaves the buffer only now: its body was read from there until here.
        const left = conn.in.items.len - later.total;
        std.mem.copyForwards(u8, conn.in.items[0..left], conn.in.items[later.total..]);
        conn.in.items.len = left;
        conn.read_deadline = if (left == 0 or cfg.read_timeout_ms == 0) .none else .fromNowMs(cfg.read_timeout_ms);
        if (!keep) {
            conn.close_after_flush = true;
            conn.in.clearRetainingCapacity();
        }
        // The answer's memory goes with the connection until the socket has taken it.
        std.debug.assert(conn.pending.arena == null);
        conn.pending.arena = later.arena;
        self.server.gpa.destroy(later);
        const head_now = head_bytes orelse return self.drop(slot, conn);
        conn.pending.append(&.{ head_now, body });
        if (!self.flush(conn)) {
            conn.pending.count = 0;
            return self.drop(slot, conn);
        }
        self.settle(slot, conn);
    }

    /// Answers what else is in the buffer, then waits for whatever the connection needs next.
    fn settle(self: *Worker, slot: usize, conn: *Conn) void {
        self.processRequests(conn) catch {
            conn.close_after_flush = true;
        };
        if (conn.awaiting) return;
        if (conn.pending.count != 0) {
            self.poller.arm(conn.stream.fd, slot, .write) catch self.drop(slot, conn);
            return;
        }
        if (conn.close_after_flush) return self.drop(slot, conn);
        self.poller.arm(conn.stream.fd, slot, .read) catch self.drop(slot, conn);
    }

    /// Makes a new connection one of this worker's.
    fn adopt(self: *Worker, stream: io.Stream) void {
        if (self.live >= self.server.config.max_connections_per_worker) return stream.close();
        stream.setNonblocking() catch return stream.close();
        const conn = self.server.gpa.create(Conn) catch return stream.close();
        conn.* = .{ .stream = stream, .last_active_ns = io.monotonicNs() };
        const slot = self.free_slots.pop() orelse blk: {
            self.conns.append(self.server.gpa, null) catch {
                self.server.gpa.destroy(conn);
                return stream.close();
            };
            break :blk self.conns.items.len - 1;
        };
        self.conns.items[slot] = conn;
        conn.slot = slot;
        self.live += 1;
        self.poller.arm(stream.fd, slot, .read) catch self.drop(slot, conn);
    }

    fn drop(self: *Worker, slot: usize, conn: *Conn) void {
        self.closeConn(conn);
        self.conns.items[slot] = null;
        self.free_slots.append(self.server.gpa, slot) catch {};
        self.live -= 1;
    }

    fn closeConn(self: *Worker, conn: *Conn) void {
        conn.stream.close();
        if (self.server.config.max_buffered_bytes != 0) _ = self.server.buffered.fetchSub(conn.in.capacity, .monotonic);
        conn.in.deinit(self.server.gpa);
        self.recyclePending(conn);
        self.server.gpa.destroy(conn);
    }

    fn closeAfterPending(self: *Worker) void {
        for (self.conns.items, 0..) |slot_conn, slot| if (slot_conn) |c| {
            c.close_after_flush = true;
            if (c.pending.count == 0 and !c.awaiting) self.drop(slot, c);
        };
    }

    fn sweepConnections(self: *Worker, now: u64) void {
        const limit = @as(u64, self.server.config.idle_timeout_ms) * std.time.ns_per_ms;
        for (self.conns.items, 0..) |slot_conn, slot| if (slot_conn) |c| {
            if (c.awaiting) continue;
            if (!c.close_after_flush and c.pending.arena == null and now >= c.read_deadline.at_ns) {
                self.expireRead(slot, c);
            } else if (now -| c.last_active_ns > limit) {
                self.drop(slot, c);
            }
        };
    }

    noinline fn expireRead(self: *Worker, slot: usize, conn: *Conn) void {
        conn.read_deadline = .none;
        conn.in.clearRetainingCapacity();
        conn.close_after_flush = true;
        self.respondStatic(conn, 408) catch return self.drop(slot, conn);
        if (conn.pending.count == 0) return self.drop(slot, conn);
        self.poller.arm(conn.stream.fd, slot, .write) catch self.drop(slot, conn);
    }

    fn service(self: *Worker, slot: usize, conn: *Conn, ev: io.Event) void {
        if (conn.awaiting) return;
        conn.last_active_ns = io.monotonicNs();
        if (conn.pending.count != 0) {
            if (!self.flush(conn)) return self.drop(slot, conn);
            if (conn.pending.count != 0) {
                self.poller.arm(conn.stream.fd, slot, .write) catch self.drop(slot, conn);
                return;
            }
            if (conn.close_after_flush) return self.drop(slot, conn);
        }
        if (conn.last_active_ns >= conn.read_deadline.at_ns) return self.expireRead(slot, conn);
        if (ev.readable or ev.hangup or !ev.writable) {
            if (!self.readAvailable(conn)) {
                // Peer closed: still answer what is already buffered, then close.
                conn.close_after_flush = true;
            }
        }
        self.settle(slot, conn);
    }

    fn growInput(self: *Worker, conn: *Conn, cap: usize) !void {
        const gpa = self.server.gpa;
        const budget = self.server.config.max_buffered_bytes;
        if (conn.in.items.len < conn.in.capacity) return;
        const previous = conn.in.capacity;
        const target = @min(cap, @max(16384, previous +| previous / 2));
        if (budget == 0) return conn.in.ensureTotalCapacityPrecise(gpa, target);
        var current = self.server.buffered.load(.monotonic);
        const increment = target - previous;
        while (true) {
            if (increment > budget -| current) return error.UploadCapacity;
            current = self.server.buffered.cmpxchgWeak(current, current + increment, .monotonic, .monotonic) orelse break;
        }
        errdefer _ = self.server.buffered.fetchSub(increment, .monotonic);
        try conn.in.ensureTotalCapacityPrecise(gpa, target);
    }

    /// Reads everything available. Returns false once the peer has closed.
    fn readAvailable(self: *Worker, conn: *Conn) bool {
        const cfg = self.server.config;
        const cap = if (cfg.stream_body != null) @max(conn.buffered_target, cfg.max_header_bytes +| 1) else cfg.max_header_bytes +| cfg.max_body_bytes +| 1;
        while (true) {
            const available = cap -| conn.in.items.len;
            if (available == 0) return true;
            self.growInput(conn, cap) catch {
                conn.in.clearRetainingCapacity();
                conn.close_after_flush = true;
                self.respondStatic(conn, 503) catch {};
                return false;
            };
            const unused = conn.in.allocatedSlice()[conn.in.items.len..];
            const room = unused[0..@min(available, unused.len)];
            const n = conn.stream.read(room) catch |e| switch (e) {
                error.WouldBlock => return true,
                else => return false,
            };
            if (n == 0) return false;
            if (conn.in.items.len == 0 and cfg.read_timeout_ms != 0)
                conn.read_deadline = .fromNowMs(cfg.read_timeout_ms);
            conn.in.items.len += n;
            // A short read drained the socket: skip the read that would only
            // return EAGAIN. Anything arriving later wakes the re-armed poller.
            if (n < room.len) return true;
        }
    }

    /// Answers every complete request in the read buffer (pipelining).
    fn processRequests(self: *Worker, conn: *Conn) !void {
        const cfg = self.server.config;
        while (conn.in.items.len > 0 and conn.pending.count == 0 and !conn.awaiting) {
            const head = parseRequest(conn.in.items, cfg.max_header_bytes, cfg.max_body_bytes, cfg.stream_body) catch |e| {
                const status: u16 = switch (e) {
                    error.HeaderTooLarge => 431,
                    error.BodyTooLarge => 413,
                    error.LengthRequired => 411,
                    error.Unsupported => 501,
                    error.BadRequest => 400,
                };
                try self.respondStatic(conn, status);
                conn.close_after_flush = true;
                conn.in.clearRetainingCapacity();
                return;
            } orelse return;
            const total = if (head.streaming) conn.in.items.len else head.head_len + head.content_length;
            conn.buffered_target = total;
            if (conn.in.items.len < total or head.streaming) {
                if (head.expect_continue and !conn.sent_continue) {
                    conn.sent_continue = true;
                    try self.queue(conn, &.{"HTTP/1.1 100 Continue\r\n\r\n"}, false);
                }
                if (!head.streaming or conn.pending.count != 0) return;
            }
            conn.buffered_target = 0;
            conn.sent_continue = false;
            try self.handleOne(conn, head);
            if (conn.awaiting) return;
            std.mem.copyForwards(u8, conn.in.items[0 .. conn.in.items.len - total], conn.in.items[total..]);
            conn.in.items.len -= total;
            conn.read_deadline = if (conn.in.items.len == 0 or cfg.read_timeout_ms == 0)
                .none
            else
                .fromNowMs(cfg.read_timeout_ms);
            if (!head.keep_alive or self.server.stopping.load(.acquire)) {
                conn.close_after_flush = true;
                conn.in.clearRetainingCapacity();
                return;
            }
        }
    }

    fn handleOne(self: *Worker, conn: *Conn, head: Head) !void {
        defer self.arena.reset();
        defer self.scratch.reset();
        const a = self.arena.allocator();
        const buf = conn.in.items;
        const q = std.mem.indexOfScalar(u8, head.target, '?');
        const req: Request = .{
            .method = head.method,
            .target = head.target,
            .path = if (q) |i| head.target[0..i] else head.target,
            .query = try parseQuery(a, if (q) |i| head.target[i + 1 ..] else ""),
            .headers = try collectHeaders(a, buf, head),
            .streaming = head.streaming,
            .body = if (head.streaming) "" else buf[head.head_len .. head.head_len + head.content_length],
            .keep_alive = head.keep_alive,
        };
        var res: Response = .{ .gpa = a };
        var ctx: Ctx = .{
            .worker_id = self.id,
            .arena = &self.arena,
            .scratch = &self.scratch,
            .stream = conn.stream,
            .deadline = if (self.server.config.request_timeout_ms) |ms| io.Deadline.fromNowMs(ms) else .none,
            .upload = if (head.streaming) .{ .prefix = buf[head.head_len..], .length = head.content_length, .chunked = head.chunked, .max_bytes = self.server.config.max_body_bytes } else null,
            .origin = .{ .worker = self, .conn = conn, .slot = conn.slot },
        };
        self.server.handler.handle(self.server.handler.context, &ctx, &req, &res);
        if (ctx.deferred) |later| {
            later.total = if (head.streaming) buf.len else head.head_len + head.content_length;
            later.keep_alive = head.keep_alive;
            later.head_only = req.method == .HEAD;
            conn.awaiting = true;
            self.outstanding += 1;
            return;
        }
        if (self.arena.cap_exceeded) {
            res = .{ .gpa = a, .status = 413 };
            self.arena.cap_exceeded = false;
        }
        const keep = head.keep_alive and !self.server.stopping.load(.acquire);
        const head_bytes = try writeHead(a, &res, keep);
        try self.queue(conn, &.{ head_bytes, if (req.method == .HEAD) "" else res.body.items }, true);
        if (!keep) conn.close_after_flush = true;
    }

    fn respondStatic(self: *Worker, conn: *Conn, status: u16) !void {
        defer self.arena.reset();
        const a = self.arena.allocator();
        var res: Response = .{ .gpa = a, .status = status, .content_type = "text/plain" };
        try res.writeBody(reason(status));
        try self.queue(conn, &.{ try writeHead(a, &res, false), res.body.items }, true);
    }

    /// Keep the response slices themselves until the socket takes them.
    fn queue(self: *Worker, conn: *Conn, buffers: []const []const u8, from_arena: bool) !void {
        std.debug.assert(conn.pending.arena == null);
        conn.pending.append(buffers);
        if (!self.flush(conn)) {
            conn.pending.count = 0;
            return error.BrokenPipe;
        }
        if (from_arena and conn.pending.count != 0) {
            conn.pending.arena = self.arena;
            self.arena = self.spare_arenas.pop() orelse
                arena_mod.Arena.init(self.server.gpa, .{ .cap_bytes = self.server.config.arena_cap_bytes });
        }
    }

    /// Writes pending bytes. Returns false on a broken connection.
    fn flush(self: *Worker, conn: *Conn) bool {
        while (conn.pending.count != 0) {
            const n = conn.stream.writev(conn.pending.parts[0..conn.pending.count]) catch |e| switch (e) {
                error.WouldBlock => return true,
                else => return false,
            };
            if (n == 0) return true;
            conn.pending.consume(n);
        }
        self.recyclePending(conn);
        return true;
    }

    fn recyclePending(self: *Worker, conn: *Conn) void {
        if (conn.pending.arena) |owned| {
            conn.pending.arena = null;
            var arena = owned;
            arena.reset();
            if (self.arena.used == 0 and self.arena.reserved < arena.reserved)
                std.mem.swap(arena_mod.Arena, &self.arena, &arena);
            if (arena.reserved == 0) {
                arena.deinit();
                return;
            }
            self.spare_arenas.append(self.server.gpa, arena) catch arena.deinit();
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Echo = struct {
    fn handle(_: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
        _ = ctx;
        if (std.mem.eql(u8, req.path, "/big")) {
            res.body.appendNTimes(res.gpa, 'x', 4 * 1024 * 1024) catch {};
            return;
        }
        res.body.print(res.gpa, "{s} {s} q={d}", .{ @tagName(req.method), req.path, req.query.len }) catch {};
        for (req.query) |p| res.body.print(res.gpa, " {s}={s}", .{ p.key, p.value }) catch {};
        if (req.body.len > 0) res.body.print(res.gpa, " body={s}", .{req.body}) catch {};
    }
};

fn startEcho(server: *Server) !void {
    server.* = Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2, .max_header_bytes = 1024, .max_body_bytes = 1 << 20 }, .{ .context = server, .handle = Echo.handle });
    try server.start();
}

fn readResponse(stream: io.Stream, buf: []u8) ![]const u8 {
    var poller = try io.Poller.init();
    defer poller.deinit();
    const deadline = io.Deadline.fromNowMs(5000);
    var got: usize = 0;
    while (true) {
        if (deadline.expired()) return error.ResponseTimedOut;
        if (got == buf.len) return error.ResponseTooLarge;
        try poller.arm(stream.fd, 1, .read);
        var events: [1]io.Event = undefined;
        const wait_ms: u32 = @intCast(@max(1, deadline.remainingNs() / std.time.ns_per_ms));
        if ((try poller.wait(&events, wait_ms)).len == 0) continue;
        const n = try stream.read(buf[got..]);
        if (n == 0) return buf[0..got];
        got += n;
        if (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n")) |he| {
            if (std.mem.startsWith(u8, buf[0..he], "HTTP/1.1 100 ")) return buf[0 .. he + 4];
            const cl_at = std.mem.indexOf(u8, buf[0..he], "Content-Length: ").?;
            const cl_end = std.mem.indexOfScalarPos(u8, buf, cl_at, '\r').?;
            const cl = try std.fmt.parseInt(usize, buf[cl_at + 16 .. cl_end], 10);
            if (got >= he + 4 + cl) return buf[0 .. he + 4 + cl];
        }
    }
}

test "head parsing" {
    const h = (try parseHead("POST /route?a=1 HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", 1024, 1024)).?;
    try testing.expectEqual(Method.POST, h.method);
    try testing.expectEqualStrings("/route?a=1", h.target);
    try testing.expectEqual(@as(usize, 5), h.content_length);
    try testing.expect(!h.keep_alive);
    try testing.expectEqual(@as(?Head, null), try parseHead("GET / HTTP/1.1\r\nHost: x\r\n", 1024, 1024));
    try testing.expectError(error.HeaderTooLarge, parseHead("GET / HTTP/1.1\r\n" ++ "X: " ++ rep('y', 2000), 1024, 1024));
    try testing.expectError(error.BodyTooLarge, parseHead("POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n", 1024, 1024));
    try testing.expectError(error.BadRequest, parseHead("GARBAGE\r\n\r\n", 1024, 1024));
    try testing.expectError(error.Unsupported, parseHead("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 1024, 1024));
    const h10 = (try parseHead("GET / HTTP/1.0\r\n\r\n", 1024, 1024)).?;
    try testing.expect(!h10.keep_alive);
}

test "query decoding" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const q = try parseQuery(arena_state.allocator(), "json=%7B%22a%22%3A1%7D&units=mi&flag&x=a+b&bad=%zz");
    try testing.expectEqual(@as(usize, 5), q.len);
    try testing.expectEqualStrings("{\"a\":1}", q[0].value);
    try testing.expectEqualStrings("a b", q[3].value);
    try testing.expectEqualStrings("%zz", q[4].value);
}

test "the origins that may read an answer are the handler's to say" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var res = Response{ .gpa = arena };
    try std.testing.expect(std.mem.indexOf(u8, try writeHead(arena, &res, true), "\r\nAccess-Control-Allow-Origin: *\r\n") != null);
    res.allow_origin = "https://app.example.com";
    try std.testing.expect(std.mem.indexOf(u8, try writeHead(arena, &res, true), "\r\nAccess-Control-Allow-Origin: https://app.example.com\r\n") != null);
    res.allow_origin = null;
    const head = try writeHead(arena, &res, true);
    try std.testing.expect(std.mem.indexOf(u8, head, "Access-Control") == null);
    try std.testing.expect(std.mem.endsWith(u8, head, "\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"));
}

test "server: keep-alive, pipelining, partial writes, limits" {
    var server: Server = undefined;
    try startEcho(&server);
    defer server.stop();
    const addr = io.Address.loopback(server.port);
    var buf: [1 << 16]u8 = undefined;

    // Keep-alive: two requests on one connection.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /status?verbose=true HTTP/1.1\r\nHost: x\r\n\r\n");
        const r1 = try readResponse(s, &buf);
        try testing.expect(std.mem.startsWith(u8, r1, "HTTP/1.1 200 OK"));
        try testing.expect(std.mem.endsWith(u8, r1, "GET /status q=1 verbose=true"));
        try s.writeAll("POST /height HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
        const r2 = try readResponse(s, &buf);
        try testing.expect(std.mem.endsWith(u8, r2, "POST /height q=0 body={}"));
    }
    // Pipelining and a request split across writes.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\nPOST /c HTTP/1.1\r\nContent-Le");
        try s.writeAll("ngth: 3\r\n\r\nab");
        try s.writeAll("c");
        var all: [1024]u8 = undefined;
        var got: usize = 0;
        while (std.mem.count(u8, all[0..got], "HTTP/1.1 200") < 3 or !std.mem.endsWith(u8, all[0..got], "body=abc")) got += try s.read(all[got..]);
        try testing.expect(std.mem.indexOf(u8, all[0..got], "GET /a").? < std.mem.indexOf(u8, all[0..got], "GET /b").?);
    }
    // A response much larger than the socket buffer.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /big HTTP/1.1\r\n\r\n");
        const big = try testing.allocator.alloc(u8, 5 << 20);
        defer testing.allocator.free(big);
        const r = try readResponse(s, big);
        try testing.expect(r.len > 4 * 1024 * 1024);
    }
    // Oversized header and body.
    inline for (.{ .{ "GET / HTTP/1.1\r\nX: " ++ rep('y', 1500) ++ "\r\n\r\n", "431" }, .{ "POST / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n", "413" }, .{ "BROKEN\r\n\r\n", "400" } }) |case| {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll(case[0]);
        const r = try readResponse(s, &buf);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 " ++ case[1]));
        try testing.expect(std.mem.indexOf(u8, r, "Connection: close") != null);
    }
    // Connection: close is honoured.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /x HTTP/1.1\r\nConnection: close\r\n\r\n");
        _ = try readResponse(s, &buf);
        var tail: [16]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try s.read(&tail));
    }
}

test "server sends 100 Continue before reading the body" {
    var server: Server = undefined;
    try startEcho(&server);
    defer server.stop();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    try stream.writeAll("POST /echo HTTP/1.1\r\nContent-Length: 4\r\nExpect: 100-continue\r\n\r\n");
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", try readResponse(stream, &buf));
    try stream.writeAll("body");
    const response = try readResponse(stream, &buf);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200"));
    try testing.expect(std.mem.endsWith(u8, response, "body=body"));
}

test "server gives incomplete bodies a read deadline even before idle timeout" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .read_timeout_ms = 80,
        .idle_timeout_ms = 20_000,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    defer server.stop();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    try stream.writeAll("POST /echo HTTP/1.1\r\nContent-Length: 5\r\n\r\na");
    var buf: [512]u8 = undefined;
    const response = try readResponse(stream, &buf);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 408"));
    try testing.expect(std.mem.indexOf(u8, response, "Connection: close") != null);
}

test "backpressure preserves arena bytes while the same worker serves another connection" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .idle_timeout_ms = 5_000,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    var draining = false;
    defer if (!draining) server.stop();
    const address = io.Address.loopback(server.port);
    const large = try io.Stream.connect(address);
    defer large.close();
    try large.writeAll("GET /big HTTP/1.1\r\n\r\n");

    // Let the large response begin without consuming its bytes.
    const poller = try io.Poller.init();
    defer poller.deinit();
    try poller.arm(large.fd, 1, .read);
    var events: [1]io.Event = undefined;
    try testing.expect((try poller.wait(&events, 5000)).len == 1);
    const small = try io.Stream.connect(address);
    defer small.close();
    try small.writeAll("GET /echo?worker=one HTTP/1.1\r\n\r\n");
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try readResponse(small, &buf), "GET /echo q=1 worker=one"));
    const body_storage = try testing.allocator.alloc(u8, 5 << 20);
    defer testing.allocator.free(body_storage);
    const stop_thread = try std.Thread.spawn(.{}, Server.stop, .{&server});
    draining = true;
    defer stop_thread.join();
    const response = try readResponse(large, body_storage);
    const header_end = std.mem.indexOf(u8, response, "\r\n\r\n").? + 4;
    try testing.expectEqual(4 << 20, response.len - header_end);
    try testing.expect(std.mem.allEqual(u8, response[header_end..], 'x'));
}

const Slow = struct {
    started: std.atomic.Value(u32) = .init(0),

    const Job = struct { later: *Later, body: []const u8, path: []const u8 };

    fn handle(context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
        const self: *Slow = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, req.path, "/slow")) return res.writeBody("fast") catch {};
        const later = ctx.later().?;
        _ = self.started.fetchAdd(1, .monotonic);
        // The body is read where it lies; the path is copied, since it is gone on return.
        const path = later.allocator().dupe(u8, req.path) catch unreachable;
        const thread = std.Thread.spawn(.{}, work, .{Job{ .later = later, .body = req.body, .path = path }}) catch unreachable;
        thread.detach();
        // What is written here is not what is sent.
        res.writeBody("never") catch {};
    }

    fn work(job: Job) void {
        io.sleepMs(150);
        const res = &job.later.res;
        res.status = 201;
        res.addHeader("X-From: another thread") catch {};
        res.writeBody(job.path) catch {};
        res.writeBody(":") catch {};
        res.writeBody(job.body) catch {};
        job.later.finish();
    }
};

test "an answer given later by another thread does not hold up the worker" {
    var slow: Slow = .{};
    // One worker: were it to wait for the slow answer, nothing else would be answered.
    var server = Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, .{ .context = &slow, .handle = Slow.handle });
    try server.start();
    defer server.stop();
    const first = try io.Stream.connect(.loopback(server.port));
    defer first.close();
    const second = try io.Stream.connect(.loopback(server.port));
    defer second.close();
    // Two requests at once on the first connection: the second waits its turn behind the slow one.
    try first.writeAll("POST /slow HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhelloGET /after HTTP/1.1\r\nHost: x\r\n\r\n");
    while (slow.started.load(.monotonic) == 0) io.sleepMs(1);
    const began = io.monotonicNs();
    var buf: [512]u8 = undefined;
    try second.writeAll("GET /fast HTTP/1.1\r\nHost: x\r\n\r\n");
    const quick = try readResponse(second, &buf);
    try testing.expect(std.mem.endsWith(u8, quick, "fast"));
    try testing.expect(io.monotonicNs() - began < 100 * std.time.ns_per_ms);

    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const deadline = io.Deadline.fromNowMs(5000);
    while (std.mem.count(u8, got.items, "HTTP/1.1 ") < 2 or !std.mem.endsWith(u8, got.items, "fast")) {
        try testing.expect(!deadline.expired());
        const n = first.read(&buf) catch |err| switch (err) {
            error.WouldBlock => {
                io.sleepMs(1);
                continue;
            },
            else => return err,
        };
        try testing.expect(n != 0);
        try got.appendSlice(testing.allocator, buf[0..n]);
    }
    try testing.expect(io.monotonicNs() - began >= 100 * std.time.ns_per_ms);
    try testing.expect(std.mem.startsWith(u8, got.items, "HTTP/1.1 201 "));
    try testing.expect(std.mem.indexOf(u8, got.items, "X-From: another thread\r\n") != null);
    const slow_at = std.mem.indexOf(u8, got.items, "/slow:hello").?;
    const after_at = std.mem.indexOf(u8, got.items, "HTTP/1.1 200 ").?;
    try testing.expect(slow_at < after_at);
    try testing.expect(std.mem.indexOf(u8, got.items, "never") == null);
}

test "a server that stops waits for the answers other threads owe" {
    var slow: Slow = .{};
    var server = Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, .{ .context = &slow, .handle = Slow.handle });
    try server.start();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    try stream.writeAll("POST /slow HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhi");
    while (slow.started.load(.monotonic) == 0) io.sleepMs(1);
    server.stop();
    var buf: [512]u8 = undefined;
    const answer = try readResponse(stream, &buf);
    try testing.expect(std.mem.endsWith(u8, answer, "/slow:hi"));
    try testing.expect(std.mem.indexOf(u8, answer, "Connection: close") != null);
}

test "connections are spread over the workers" {
    const Seen = struct {
        by_worker: [4]std.atomic.Value(u32) = @splat(.init(0)),

        fn handle(context: *anyopaque, ctx: *Ctx, _: *const Request, res: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.by_worker[ctx.worker_id].fetchAdd(1, .monotonic);
            res.writeBody("ok") catch {};
        }
    };
    var seen: Seen = .{};
    var server = Server.init(testing.allocator, .{ .threads = 4, .address = .loopback_any_port }, .{ .context = &seen, .handle = Seen.handle });
    try server.start();
    defer server.stop();
    var streams: [48]io.Stream = undefined;
    // All at once, as a client with many connections opens them.
    for (&streams) |*stream| stream.* = try io.Stream.connect(.loopback(server.port));
    defer for (streams) |stream| stream.close();
    var buf: [256]u8 = undefined;
    for (0..4) |_| {
        for (streams) |stream| try stream.writeAll("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
        for (streams) |stream| _ = try readResponse(stream, &buf);
    }
    // Linux spreads by a hash of the connection, so only this much is sure everywhere; where
    // one thread deals them out, each worker has a quarter.
    for (&seen.by_worker) |*count| {
        const share = count.load(.monotonic);
        if (io.Listener.spreads) try testing.expect(share < 48 * 4) else try testing.expectEqual(@as(u32, 48), share);
    }
}

test "worker serves warmed keep-alive requests with zero backing allocations" {
    const Check = struct {
        counter: *arena_mod.CountingAllocator,
        requests: usize = 0,
        warm_calls: usize = 0,
        stable: bool = true,
        first_seen: bool = false,

        fn handle(context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.requests == 0) {
                self.first_seen = req.body.len != 0;
            }
            if (self.requests == 1) self.warm_calls = self.counter.calls();
            if (self.requests > 1) self.stable = self.stable and self.warm_calls == self.counter.calls();
            self.requests += 1;
            Echo.handle(context, ctx, req, res);
        }
    };
    var count = arena_mod.CountingAllocator.init(testing.allocator);
    var check: Check = .{ .counter = &count };
    var server = Server.init(count.allocator(), .{ .threads = 1, .address = .loopback_any_port }, .{ .context = &check, .handle = Check.handle });
    try server.start();
    {
        defer server.stop();
        const stream = try io.Stream.connect(.loopback(server.port));
        defer stream.close();
        var buf: [512]u8 = undefined;
        for (0..20) |_| {
            try stream.writeAll("POST /echo?keep=1 HTTP/1.1\r\nContent-Length: 2\r\n\r\npt");
            try testing.expect(std.mem.endsWith(u8, try readResponse(stream, &buf), "POST /echo q=1 keep=1 body=pt"));
        }
    }
    // Check the worker's snapshots only after joining its thread.
    try testing.expectEqual(20, check.requests);
    try testing.expect(check.stable);
    try testing.expect(check.first_seen);
}

fn rep(comptime ch: u8, comptime n: usize) *const [n]u8 {
    const a: [n]u8 = @splat(ch);
    return &a;
}

test "Later streams chunked Server-Sent Events incrementally" {
    const SseHandler = struct {
        fn run(later: *Later) void {
            defer later.finishStream();
            later.beginSse(200, "*") catch return;
            later.writeSseEvent("delta", "{\"text\":\"hello \"}") catch return;
            later.writeSseEvent("done", "{\"text\":\"hello world\"}") catch return;
        }

        fn handle(_: *anyopaque, ctx: *Ctx, _: *const Request, _: *Response) void {
            const later = ctx.later() orelse return;
            const t = std.Thread.spawn(.{}, run, .{later}) catch {
                later.finish();
                return;
            };
            t.detach();
        }
    };

    var dummy: u8 = 0;
    var server = Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, .{ .context = &dummy, .handle = SseHandler.handle });
    try server.start();
    defer server.stop();

    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    try stream.writeAll("GET /sse HTTP/1.1\r\nHost: x\r\n\r\n");

    var buf: [2048]u8 = undefined;
    var got: usize = 0;
    while (got < buf.len) {
        const n = try stream.read(buf[got..]);
        if (n == 0) break;
        got += n;
    }
    const resp = buf[0..got];
    try testing.expect(std.mem.indexOf(u8, resp, "Content-Type: text/event-stream") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "event: delta\ndata: {\"text\":\"hello \"}\n\n") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "event: done\ndata: {\"text\":\"hello world\"}\n\n") != null);
    try testing.expect(std.mem.endsWith(u8, resp, "0\r\n\r\n"));
}

test "aggregate input reservations reject excess and release on close" {
    const handler = struct {
        fn handle(_: *anyopaque, _: *Ctx, _: *const Request, _: *Response) void {}
    };
    var dummy: u8 = 0;
    var server = Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port, .max_buffered_bytes = 16384 }, .{ .context = &dummy, .handle = handler.handle });
    try server.start();
    {
        defer server.stop();
        const client = try io.Stream.connect(.loopback(server.port));
        defer client.close();
        const data: [17000]u8 = @splat(32);
        try client.writeAll("POST / HTTP/1.1\r\nContent-Length: 18000\r\n\r\n" ++ data);
        var buf: [256]u8 = undefined;
        const n = try client.read(&buf);
        try testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 503"));
    }
    try testing.expectEqual(0, server.buffered.load(.monotonic));
}

test "deferred body reader decodes framed uploads and enforces decoded length" {
    const H = struct {
        fn select(_: Method, _: []const u8, _: []const u8) bool {
            return true;
        }
        fn handle(_: *anyopaque, ctx: *Ctx, _: *const Request, _: *Response) void {
            const later = ctx.later() orelse return;
            defer later.finish();
            const reader = later.bodyReader() catch unreachable;
            var buf: [32]u8 = undefined;
            const n = reader.readSliceShort(&buf) catch {
                later.res.status = if (later.upload.?.too_large) 413 else 400;
                return;
            };
            later.res.writeBody(buf[0..n]) catch unreachable;
        }
    };
    var dummy: u8 = 0;
    var server = Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port, .max_body_bytes = 5, .stream_body = H.select }, .{ .context = &dummy, .handle = H.handle });
    try server.start();
    defer server.stop();
    for ([_][]const u8{ "Content-Length: 5\r\n\r\nhello", "Transfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n", "Transfer-Encoding: chunked\r\n\r\n6\r\nhello!\r\n0\r\n\r\n" }, 0..) |payload, i| {
        const client = try io.Stream.connect(.loopback(server.port));
        defer client.close();
        try client.writeAll("POST / HTTP/1.1\r\n");
        try client.writeAll(payload);
        var buf: [512]u8 = undefined;
        var used: usize = 0;
        while (used < buf.len) {
            const n = try client.read(buf[used..]);
            if (n == 0) break;
            used += n;
        }
        if (i == 2) try testing.expect(std.mem.startsWith(u8, buf[0..used], "HTTP/1.1 413")) else try testing.expect(std.mem.endsWith(u8, buf[0..used], "hello"));
    }
}
