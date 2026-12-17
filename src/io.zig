//! The only file that talks to the operating system: clocks, sockets and readiness polling
//! (kqueue on macOS, epoll on Linux), through `std.c`. The standard library's own versions of
//! these move between Zig releases, so a toolchain change is dealt with here.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const is_linux = builtin.os.tag == .linux;
const is_darwin = builtin.os.tag.isDarwin();

comptime {
    if (!is_linux and !is_darwin) @compileError("zig-http supports Linux and macOS");
}

pub const Error = error{
    AccessDenied,
    FileNotFound,
    PathAlreadyExists,
    AddressInUse,
    ConnectionRefused,
    ConnectionReset,
    BrokenPipe,
    WouldBlock,
    Interrupted,
    OutOfMemory,
    InvalidArgument,
    Misaligned,
    OutOfBounds,
    Unexpected,
};

fn fail(rc: anytype) Error {
    return failErrno(c.errno(rc));
}

noinline fn failErrno(code: c.E) Error {
    return switch (code) {
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .ADDRINUSE => error.AddressInUse,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionReset,
        .PIPE => error.BrokenPipe,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .NOMEM => error.OutOfMemory,
        .INVAL => error.InvalidArgument,
        else => error.Unexpected,
    };
}

fn checkInt(rc: c_int) Error!c_int {
    if (rc < 0) return fail(rc);
    return rc;
}

fn checkSize(rc: isize) Error!usize {
    if (rc < 0) return fail(rc);
    return @intCast(rc);
}

// ---------------------------------------------------------------------------
// Clocks and deadlines
// ---------------------------------------------------------------------------

const monotonic_clock: c.clockid_t = if (is_darwin) .UPTIME_RAW else .MONOTONIC;

/// Nanoseconds on a clock that never goes backwards and does not count suspend
/// on macOS. Only differences are meaningful.
pub fn monotonicNs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(monotonic_clock, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Nanoseconds since the Unix epoch on the wall clock.
pub fn wallNs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

/// Seconds since the Unix epoch on the wall clock.
pub fn wallSeconds() i64 {
    return @divFloor(wallNs(), std.time.ns_per_s);
}

pub fn lastModifiedSeconds(path: []const u8) u32 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const metadata = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return std.math.cast(u32, @divFloor(metadata.mtime.nanoseconds, std.time.ns_per_s)) orelse 0;
}

/// Measures elapsed time on the monotonic clock.
pub const Timer = struct {
    start_ns: u64,

    pub fn start() Timer {
        return .{ .start_ns = monotonicNs() };
    }

    pub fn read(self: Timer) u64 {
        return monotonicNs() - self.start_ns;
    }

    /// Returns the elapsed time and restarts the timer.
    pub fn lap(self: *Timer) u64 {
        const now = monotonicNs();
        defer self.start_ns = now;
        return now - self.start_ns;
    }
};

/// A point on the monotonic clock after which work must stop. `none` never
/// expires. Checked inside every long loop (search, build, serialization).
pub const Deadline = struct {
    at_ns: u64,

    pub const none: Deadline = .{ .at_ns = std.math.maxInt(u64) };

    pub fn fromNow(duration_ns: u64) Deadline {
        return .{ .at_ns = monotonicNs() +| duration_ns };
    }

    pub fn fromNowMs(ms: u64) Deadline {
        return fromNow(ms *| std.time.ns_per_ms);
    }

    pub fn expired(self: Deadline) bool {
        return self.at_ns != std.math.maxInt(u64) and monotonicNs() >= self.at_ns;
    }

    pub fn remainingNs(self: Deadline) u64 {
        if (self.at_ns == std.math.maxInt(u64)) return std.math.maxInt(u64);
        const now = monotonicNs();
        return if (now >= self.at_ns) 0 else self.at_ns - now;
    }

    /// The earlier of two deadlines.
    pub fn min(a: Deadline, b: Deadline) Deadline {
        return if (a.at_ns <= b.at_ns) a else b;
    }
};

pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(std.Io.Threaded.global_single_threaded.io());
    }
};

pub const Condition = struct {
    inner: std.Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(std.Io.Threaded.global_single_threaded.io(), &mutex.inner);
    }

    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(std.Io.Threaded.global_single_threaded.io());
    }
};

pub fn waitAtomic(word: *const std.atomic.Value(u32), expected: u32, deadline: Deadline) void {
    const time = deadline.remainingNs();
    if (time == 0) return;
    const timeout: std.Io.Timeout = if (deadline.at_ns == Deadline.none.at_ns)
        .none
    else
        .{ .duration = .{ .clock = .awake, .raw = .{ .nanoseconds = time } } };
    std.Io.Threaded.global_single_threaded.io().futexWaitTimeout(u32, &word.raw, expected, timeout) catch {};
}

pub fn wakeAtomic(word: *const std.atomic.Value(u32)) void {
    std.Io.Threaded.global_single_threaded.io().futexWake(u32, &word.raw, std.math.maxInt(u32));
}

pub fn peakRssBytes() Error!u64 {
    var usage: c.rusage = undefined;
    _ = try checkInt(c.getrusage(c.rusage.SELF, &usage));
    return @as(u64, @intCast(usage.maxrss)) * (if (is_linux) @as(u64, 1024) else 1);
}

fn writeAllFd(fd: c.fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.write(fd, bytes.ptr + done, bytes.len - done);
        if (rc < 0 and c.errno(rc) == .INTR) continue;
        done += try checkSize(rc);
    }
}

pub const Address = struct {
    /// IPv4 address in network byte order as four octets.
    ip: [4]u8,
    port: u16,

    pub const loopback_any_port: Address = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 };

    pub fn loopback(port: u16) Address {
        return .{ .ip = .{ 127, 0, 0, 1 }, .port = port };
    }

    pub fn any(port: u16) Address {
        return .{ .ip = .{ 0, 0, 0, 0 }, .port = port };
    }

    fn toSockaddr(self: Address) c.sockaddr.in {
        var sa: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
        if (is_darwin) sa.len = @sizeOf(c.sockaddr.in);
        sa.family = c.AF.INET;
        sa.port = std.mem.nativeToBig(u16, self.port);
        sa.addr = @bitCast(self.ip);
        return sa;
    }
};

pub const ListenOptions = struct {
    backlog: u31 = 1024,
    /// One listener per thread on the same port (the kernel load-balances).
    reuse_port: bool = false,
    nonblocking: bool = false,
};

fn setOpt(fd: c.fd_t, level: i32, name: u32, value: c_int) Error!void {
    _ = try checkInt(c.setsockopt(fd, level, name, &value, @sizeOf(c_int)));
}

fn setFdNonblocking(fd: c.fd_t) Error!void {
    const flags = try checkInt(c.fcntl(fd, c.F.GETFL));
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    _ = try checkInt(c.fcntl(fd, c.F.SETFL, flags | nonblock));
}

pub const Listener = struct {
    fd: c.fd_t,

    pub fn listen(address: Address, options: ListenOptions) Error!Listener {
        const fd = try checkInt(c.socket(c.AF.INET, c.SOCK.STREAM, 0));
        errdefer _ = c.close(fd);
        try setOpt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, 1);
        if (options.reuse_port) try setOpt(fd, c.SOL.SOCKET, c.SO.REUSEPORT, 1);
        const sa = address.toSockaddr();
        _ = try checkInt(c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in)));
        _ = try checkInt(c.listen(fd, options.backlog));
        if (options.nonblocking) try setFdNonblocking(fd);
        return .{ .fd = fd };
    }

    /// The bound port (useful after listening on port 0).
    /// Whether the kernel spreads new connections over the sockets bound to one port with
    /// SO_REUSEPORT. Linux does. macOS gives every connection to one of them, so there one
    /// thread accepts and deals the connections out.
    pub const spreads = is_linux;

    pub fn port(self: Listener) Error!u16 {
        var sa: c.sockaddr.in = undefined;
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        _ = try checkInt(c.getsockname(self.fd, @ptrCast(&sa), &len));
        return std.mem.bigToNative(u16, sa.port);
    }

    /// Accepts one connection. Returns WouldBlock on a nonblocking listener
    /// with nothing pending.
    pub fn accept(self: Listener) Error!Stream {
        while (true) {
            const rc = c.accept(self.fd, null, null);
            if (rc < 0 and c.errno(rc) == .INTR) continue;
            const fd = try checkInt(rc);
            errdefer _ = c.close(fd);
            try setOpt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, 1);
            if (is_darwin) try setOpt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, 1);
            return .{ .fd = fd };
        }
    }

    pub fn close(self: Listener) void {
        _ = c.close(self.fd);
    }
};

pub const Stream = struct {
    fd: c.fd_t,

    /// Opens a blocking TCP connection (tests and the bench client).
    pub fn connect(address: Address) Error!Stream {
        const fd = try checkInt(c.socket(c.AF.INET, c.SOCK.STREAM, 0));
        errdefer _ = c.close(fd);
        const sa = address.toSockaddr();
        while (true) {
            const rc = c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in));
            if (rc < 0 and c.errno(rc) == .INTR) continue;
            _ = try checkInt(rc);
            break;
        }
        try setOpt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, 1);
        if (is_darwin) try setOpt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, 1);
        return .{ .fd = fd };
    }

    pub fn setNonblocking(self: Stream) Error!void {
        return setFdNonblocking(self.fd);
    }

    /// Reads up to `buf.len` bytes; 0 means the peer closed.
    pub fn read(self: Stream, buf: []u8) Error!usize {
        while (true) {
            const rc = c.read(self.fd, buf.ptr, buf.len);
            if (rc < 0 and c.errno(rc) == .INTR) continue;
            return checkSize(rc);
        }
    }

    pub fn write(self: Stream, bytes: []const u8) Error!usize {
        while (true) {
            const rc = c.write(self.fd, bytes.ptr, bytes.len);
            if (rc < 0 and c.errno(rc) == .INTR) continue;
            return checkSize(rc);
        }
    }

    pub fn writeAll(self: Stream, bytes: []const u8) Error!void {
        return writeAllFd(self.fd, bytes);
    }

    /// Writes all buffers with as few syscalls as possible (responses are
    /// assembled as a list of arena slices and never copied together).
    pub fn writevAll(self: Stream, buffers: []const []const u8) Error!void {
        var iov: [16]c.iovec_const = undefined;
        var index: usize = 0;
        var skip: usize = 0; // bytes of buffers[index] already written
        while (index < buffers.len) {
            var n: usize = 0;
            var i = index;
            while (i < buffers.len and n < iov.len) : (i += 1) {
                const part = if (i == index) buffers[i][skip..] else buffers[i];
                if (part.len == 0) continue;
                iov[n] = .{ .base = part.ptr, .len = part.len };
                n += 1;
            }
            if (n == 0) return;
            const rc = c.writev(self.fd, &iov, @intCast(n));
            if (rc < 0 and c.errno(rc) == .INTR) continue;
            var written = try checkSize(rc);
            while (index < buffers.len) {
                const left = buffers[index].len - skip;
                if (written < left) {
                    skip += written;
                    break;
                }
                written -= left;
                index += 1;
                skip = 0;
            }
        }
    }

    /// One writev call: returns the bytes written (possibly fewer than the
    /// total) or WouldBlock on a nonblocking socket that cannot take more.
    pub fn writev(self: Stream, buffers: []const []const u8) Error!usize {
        var iov: [16]c.iovec_const = undefined;
        var n: usize = 0;
        for (buffers) |b| {
            if (b.len == 0) continue;
            if (n == iov.len) break;
            iov[n] = .{ .base = b.ptr, .len = b.len };
            n += 1;
        }
        if (n == 0) return 0;
        while (true) {
            const rc = c.writev(self.fd, &iov, @intCast(n));
            if (rc < 0 and c.errno(rc) == .INTR) continue;
            return checkSize(rc);
        }
    }

    /// Whether the peer has closed its side, checked without blocking or
    /// consuming data (a zero-byte peek). Used to cancel work for a client
    /// that went away.
    pub fn peerClosed(self: Stream) bool {
        var b: [1]u8 = undefined;
        const rc = c.recv(self.fd, &b, 1, c.MSG.PEEK | c.MSG.DONTWAIT);
        if (rc == 0) return true;
        if (rc < 0) {
            const e = c.errno(rc);
            return e != .AGAIN and e != .INTR;
        }
        return false;
    }

    pub fn shutdownWrite(self: Stream) void {
        _ = c.shutdown(self.fd, 1);
    }

    pub fn close(self: Stream) void {
        _ = c.close(self.fd);
    }
};

// ---------------------------------------------------------------------------
// Readiness polling (kqueue on macOS, epoll on Linux)
// ---------------------------------------------------------------------------

pub const Interest = enum { read, write };

pub const Event = struct {
    token: u64,
    readable: bool,
    writable: bool,
    hangup: bool,
};

/// A way to wake a thread that waits in a poller: the reading end is armed there.
pub const Pipe = struct {
    read_fd: c.fd_t,
    write_fd: c.fd_t,

    pub fn init() Error!Pipe {
        var fds: [2]c.fd_t = undefined;
        _ = try checkInt(c.pipe(&fds));
        errdefer {
            _ = c.close(fds[0]);
            _ = c.close(fds[1]);
        }
        try setFdNonblocking(fds[0]);
        try setFdNonblocking(fds[1]);
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn deinit(self: Pipe) void {
        _ = c.close(self.read_fd);
        _ = c.close(self.write_fd);
    }

    /// A pipe that is full has woken its reader already.
    pub fn wake(self: Pipe) void {
        const byte = [1]u8{1};
        _ = c.write(self.write_fd, &byte, 1);
    }

    pub fn drain(self: Pipe) void {
        var buf: [64]u8 = undefined;
        while (c.read(self.read_fd, &buf, buf.len) > 0) {}
    }
};

pub const Poller = struct {
    fd: c.fd_t,

    pub fn init() Error!Poller {
        const fd = if (is_linux)
            try checkInt(c.epoll_create1(std.os.linux.EPOLL.CLOEXEC))
        else
            try checkInt(c.kqueue());
        return .{ .fd = fd };
    }

    pub fn deinit(self: Poller) void {
        _ = c.close(self.fd);
    }

    /// Registers `fd` for one-shot readiness. Re-arm after handling an event.
    pub fn arm(self: Poller, fd: c.fd_t, token: u64, interest: Interest) Error!void {
        if (is_linux) {
            const linux = std.os.linux;
            var ev: c.epoll_event = .{
                .events = @as(u32, if (interest == .read) linux.EPOLL.IN else linux.EPOLL.OUT) | linux.EPOLL.ONESHOT | linux.EPOLL.RDHUP,
                .data = .{ .u64 = token },
            };
            if (c.epoll_ctl(self.fd, linux.EPOLL.CTL_MOD, fd, &ev) < 0) {
                _ = try checkInt(c.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, fd, &ev));
            }
        } else {
            const change: c.Kevent = .{
                .ident = @intCast(fd),
                .filter = if (interest == .read) c.EVFILT.READ else c.EVFILT.WRITE,
                .flags = c.EV.ADD | c.EV.ENABLE | c.EV.ONESHOT,
                .fflags = 0,
                .data = 0,
                .udata = @intCast(token),
            };
            const changes = [1]c.Kevent{change};
            var none: [0]c.Kevent = undefined;
            _ = try checkInt(c.kevent(self.fd, &changes, 1, &none, 0, null));
        }
    }

    /// Waits for events. `timeout_ms` null blocks. Returns the events filled.
    pub fn wait(self: Poller, out: []Event, timeout_ms: ?u32) Error![]Event {
        if (out.len == 0) return out[0..0];
        if (is_linux) {
            const linux = std.os.linux;
            var raw: [64]c.epoll_event = undefined;
            const max = @min(raw.len, out.len);
            const t: c_int = if (timeout_ms) |ms| @intCast(ms) else -1;
            const rc = c.epoll_wait(self.fd, &raw, @intCast(max), t);
            if (rc < 0 and c.errno(rc) == .INTR) return out[0..0];
            const n: usize = @intCast(try checkInt(rc));
            for (raw[0..n], 0..) |ev, i| out[i] = .{
                .token = ev.data.u64,
                .readable = ev.events & linux.EPOLL.IN != 0,
                .writable = ev.events & linux.EPOLL.OUT != 0,
                .hangup = ev.events & (linux.EPOLL.HUP | linux.EPOLL.RDHUP | linux.EPOLL.ERR) != 0,
            };
            return out[0..n];
        } else {
            var raw: [64]c.Kevent = undefined;
            const max = @min(raw.len, out.len);
            var ts: c.timespec = undefined;
            const tsp: ?*const c.timespec = if (timeout_ms) |ms| blk: {
                ts = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
                break :blk &ts;
            } else null;
            const no_changes: [0]c.Kevent = undefined;
            const rc = c.kevent(self.fd, &no_changes, 0, &raw, @intCast(max), tsp);
            if (rc < 0 and c.errno(rc) == .INTR) return out[0..0];
            const n: usize = @intCast(try checkInt(rc));
            for (raw[0..n], 0..) |ev, i| out[i] = .{
                .token = @intCast(ev.udata),
                .readable = ev.filter == c.EVFILT.READ,
                .writable = ev.filter == c.EVFILT.WRITE,
                .hangup = ev.flags & c.EV.EOF != 0,
            };
            return out[0..n];
        }
    }
};

// ---------------------------------------------------------------------------
// Process signals and sleeping
// ---------------------------------------------------------------------------

/// Set once SIGINT or SIGTERM arrives after `installTerminationHandler`.
pub var termination_requested: std.atomic.Value(bool) = .init(false);

fn onTerminate(_: c.SIG) callconv(.c) void {
    termination_requested.store(true, .release);
}

/// Routes SIGINT and SIGTERM to `termination_requested` (for graceful
/// shutdown) and ignores SIGPIPE (writes to closed sockets return errors).
pub fn installTerminationHandler() void {
    var act: c.Sigaction = std.mem.zeroes(c.Sigaction);
    act.handler = .{ .handler = onTerminate };
    _ = c.sigemptyset(&act.mask);
    _ = c.sigaction(.INT, &act, null);
    _ = c.sigaction(.TERM, &act, null);
    var ignore: c.Sigaction = std.mem.zeroes(c.Sigaction);
    ignore.handler = .{ .handler = c.SIG.IGN };
    _ = c.sigemptyset(&ignore.mask);
    _ = c.sigaction(.PIPE, &ignore, null);
}

pub fn sleepMs(ms: u64) void {
    var ts: c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    while (c.nanosleep(&ts, &ts) != 0) {}
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "clocks move forward and deadlines expire" {
    const a = monotonicNs();
    const timer = Timer.start();
    while (timer.read() == 0) {}
    try testing.expect(monotonicNs() > a);
    try testing.expect(wallSeconds() > 1_700_000_000);

    try testing.expect(!Deadline.none.expired());
    try testing.expectEqual(std.math.maxInt(u64), Deadline.none.remainingNs());
    const past: Deadline = .{ .at_ns = monotonicNs() - 1 };
    try testing.expect(past.expired());
    try testing.expectEqual(@as(u64, 0), past.remainingNs());
    const later = Deadline.fromNowMs(60_000);
    try testing.expect(!later.expired());
    try testing.expectEqual(past, Deadline.min(past, later));
}

test "loopback accept, read, write and writev" {
    const listener = try Listener.listen(.loopback_any_port, .{});
    defer listener.close();
    const port = try listener.port();
    try testing.expect(port != 0);

    const client = try Stream.connect(Address.loopback(port));
    defer client.close();
    const server = try listener.accept();
    defer server.close();

    try client.writeAll("GET /status HTTP/1.1\r\n\r\n");
    var buf: [128]u8 = undefined;
    var got: usize = 0;
    while (got < 24) got += try server.read(buf[got..]);
    try testing.expectEqualStrings("GET /status HTTP/1.1\r\n\r\n", buf[0..got]);

    try server.writevAll(&.{ "HTTP/1.1 200 OK\r\n", "", "Content-Length: 2\r\n\r\n", "{}" });
    got = 0;
    const want = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
    while (got < want.len) got += try client.read(buf[got..]);
    try testing.expectEqualStrings(want, buf[0..got]);

    server.shutdownWrite();
    try testing.expectEqual(@as(usize, 0), try client.read(&buf));
}

test "writev handles more buffers than one iovec batch and partial progress" {
    const listener = try Listener.listen(.loopback_any_port, .{});
    defer listener.close();
    const client = try Stream.connect(Address.loopback(try listener.port()));
    defer client.close();
    const server = try listener.accept();
    defer server.close();

    var parts: [40][]const u8 = undefined;
    for (&parts, 0..) |*p, i| p.* = if (i % 2 == 0) "ab" else "cde";
    try server.writevAll(&parts);
    server.shutdownWrite();
    var buf: [256]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = try client.read(buf[got..]);
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqual(@as(usize, 100), got);
    try testing.expectEqualStrings("abcdeabcde", buf[0..10]);
}

test "poller reports a readable connection" {
    const listener = try Listener.listen(.loopback_any_port, .{ .reuse_port = true, .nonblocking = true });
    defer listener.close();
    try testing.expectError(error.WouldBlock, listener.accept());

    const poller = try Poller.init();
    defer poller.deinit();
    try poller.arm(listener.fd, 7, .read);

    const client = try Stream.connect(Address.loopback(try listener.port()));
    defer client.close();

    var events: [8]Event = undefined;
    const ready = try poller.wait(&events, 2000);
    try testing.expectEqual(@as(usize, 1), ready.len);
    try testing.expectEqual(@as(u64, 7), ready[0].token);
    try testing.expect(ready[0].readable);

    const server = try listener.accept();
    defer server.close();
    try server.setNonblocking();
    var empty: [4]u8 = undefined;
    try testing.expectError(error.WouldBlock, server.read(&empty));

    try poller.arm(server.fd, 9, .read);
    try client.writeAll("x");
    const more = try poller.wait(&events, 2000);
    try testing.expectEqual(@as(u64, 9), more[0].token);
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try server.read(&one));
}
