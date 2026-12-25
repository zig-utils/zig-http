//! The only file that talks to the operating system: clocks, sockets and readiness polling
//! (kqueue on macOS/FreeBSD, epoll on Linux, WSAPoll on Windows).

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const is_linux = builtin.os.tag == .linux;
const is_darwin = builtin.os.tag.isDarwin();
const is_freebsd = builtin.os.tag == .freebsd;
const is_bsd = is_darwin or is_freebsd;
const is_windows = builtin.os.tag == .windows;

comptime {
    if (!is_linux and !is_bsd and !is_windows) @compileError("zig-http supports Linux, macOS, FreeBSD, and Windows");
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

pub const Fd = if (is_windows) usize else c.fd_t;

// ---------------------------------------------------------------------------
// Platform-specific error mapping
// ---------------------------------------------------------------------------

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
    if (is_windows) {
        var freq: i64 = 1;
        var cnt: i64 = 0;
        _ = WinNet.QueryPerformanceFrequency(&freq);
        _ = WinNet.QueryPerformanceCounter(&cnt);
        const hi = @as(u128, @intCast(cnt)) * std.time.ns_per_s;
        return @intCast(hi / @as(u128, @intCast(if (freq > 0) freq else 1)));
    } else {
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(monotonic_clock, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
}

/// Nanoseconds since the Unix epoch on the wall clock.
pub fn wallNs() i64 {
    if (is_windows) {
        var ft: WinNet.FILETIME = .{ .low = 0, .high = 0 };
        WinNet.GetSystemTimeAsFileTime(&ft);
        const ticks: u64 = (@as(u64, ft.high) << 32) | ft.low;
        // 100-ns intervals from 1601-01-01 to 1970-01-01
        const epoch_diff: u64 = 116_444_736_000_000_000;
        if (ticks < epoch_diff) return 0;
        return @intCast((ticks - epoch_diff) * 100);
    } else {
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(.REALTIME, &ts);
        return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
    }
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
    if (is_windows) return 0;
    var usage: c.rusage = undefined;
    _ = try checkInt(c.getrusage(c.rusage.SELF, &usage));
    return @as(u64, @intCast(usage.maxrss)) * (if (is_darwin) @as(u64, 1) else @as(u64, 1024));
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

    fn toPosixSockaddr(self: Address) c.sockaddr.in {
        var sa: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
        if (is_bsd) sa.len = @sizeOf(c.sockaddr.in);
        sa.family = c.AF.INET;
        sa.port = std.mem.nativeToBig(u16, self.port);
        sa.addr = @bitCast(self.ip);
        return sa;
    }

    fn toWinSockaddr(self: Address) std.os.windows.ws2_32.sockaddr.in {
        var sa: std.os.windows.ws2_32.sockaddr.in = std.mem.zeroes(std.os.windows.ws2_32.sockaddr.in);
        sa.family = std.os.windows.ws2_32.AF.INET;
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

// ---------------------------------------------------------------------------
// Windows Winsock2 helpers (compiled only on Windows)
// ---------------------------------------------------------------------------

const WinNet = if (is_windows) struct {
    const ws = std.os.windows.ws2_32;
    const SOCKET = usize;
    const INVALID_SOCKET: SOCKET = ~@as(SOCKET, 0);
    const POLLRDNORM: i16 = 0x0100;
    const POLLWRNORM: i16 = 0x0010;
    const POLLERR: i16 = 0x0001;
    const POLLHUP: i16 = 0x0002;
    const POLLNVAL: i16 = 0x0004;

    const WSAPOLLFD = extern struct {
        fd: SOCKET,
        events: i16,
        revents: i16,
    };

    const FILETIME = extern struct { low: u32, high: u32 };

    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
    extern "kernel32" fn GetSystemTimeAsFileTime(*FILETIME) callconv(.winapi) void;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

    extern "ws2_32" fn WSAStartup(u16, *[512]u8) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(c_int, c_int, c_int) callconv(.winapi) SOCKET;
    extern "ws2_32" fn bind(SOCKET, *const anyopaque, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(SOCKET, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn accept(SOCKET, ?*anyopaque, ?*c_int) callconv(.winapi) SOCKET;
    extern "ws2_32" fn connect(SOCKET, *const anyopaque, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(SOCKET, [*]u8, c_int, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn send(SOCKET, [*]const u8, c_int, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(SOCKET) callconv(.winapi) c_int;
    extern "ws2_32" fn shutdown(SOCKET, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(SOCKET, c_int, c_int, [*]const u8, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockname(SOCKET, *anyopaque, *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(SOCKET, c_long, *u32) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAPoll([*]WSAPOLLFD, u32, c_int) callconv(.winapi) c_int;

    var wsa_started: std.atomic.Value(bool) = .init(false);

    fn ensureInit() void {
        if (wsa_started.load(.acquire)) return;
        var data: [512]u8 = undefined;
        _ = WSAStartup(0x0202, &data);
        wsa_started.store(true, .release);
    }

    fn lastErr() Error {
        return switch (WSAGetLastError()) {
            10035 => error.WouldBlock, // WSAEWOULDBLOCK
            10053, 10054 => error.ConnectionReset, // WSAECONNABORTED, WSAECONNRESET
            10061 => error.ConnectionRefused, // WSAECONNREFUSED
            10048 => error.AddressInUse, // WSAEADDRINUSE
            10013 => error.AccessDenied, // WSAEACCES
            10004 => error.Interrupted, // WSAEINTR
            10022 => error.InvalidArgument, // WSAEINVAL
            else => error.Unexpected,
        };
    }

    fn setNonblocking(sock: SOCKET) Error!void {
        var mode: u32 = 1;
        if (ioctlsocket(sock, @bitCast(@as(u32, 0x8004667E)), &mode) != 0) return lastErr();
    }
} else struct {};

fn setOptPosix(fd: c.fd_t, level: i32, name: u32, value: c_int) Error!void {
    _ = try checkInt(c.setsockopt(fd, level, name, &value, @sizeOf(c_int)));
}

fn setFdNonblockingPosix(fd: c.fd_t) Error!void {
    const flags = try checkInt(c.fcntl(fd, c.F.GETFL));
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    _ = try checkInt(c.fcntl(fd, c.F.SETFL, flags | nonblock));
}

pub const Listener = struct {
    fd: Fd,

    pub const spreads = is_linux;

    pub fn listen(address: Address, options: ListenOptions) Error!Listener {
        if (is_windows) {
            const ws = std.os.windows.ws2_32;
            WinNet.ensureInit();
            const sock = WinNet.socket(ws.AF.INET, ws.SOCK.STREAM, ws.IPPROTO.TCP);
            if (sock == WinNet.INVALID_SOCKET) return WinNet.lastErr();
            errdefer _ = WinNet.closesocket(sock);
            var one: c_int = 1;
            _ = WinNet.setsockopt(sock, ws.SOL.SOCKET, ws.SO.REUSEADDR, std.mem.asBytes(&one).ptr, @sizeOf(c_int));
            const sa = address.toWinSockaddr();
            if (WinNet.bind(sock, @ptrCast(&sa), @sizeOf(ws.sockaddr.in)) != 0) return WinNet.lastErr();
            if (WinNet.listen(sock, options.backlog) != 0) return WinNet.lastErr();
            if (options.nonblocking) try WinNet.setNonblocking(sock);
            return .{ .fd = sock };
        } else {
            const fd = try checkInt(c.socket(c.AF.INET, c.SOCK.STREAM, 0));
            errdefer _ = c.close(fd);
            try setOptPosix(fd, c.SOL.SOCKET, c.SO.REUSEADDR, 1);
            if (options.reuse_port) try setOptPosix(fd, c.SOL.SOCKET, c.SO.REUSEPORT, 1);
            const sa = address.toPosixSockaddr();
            _ = try checkInt(c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in)));
            _ = try checkInt(c.listen(fd, options.backlog));
            if (options.nonblocking) try setFdNonblockingPosix(fd);
            return .{ .fd = fd };
        }
    }

    pub fn port(self: Listener) Error!u16 {
        if (is_windows) {
            const ws = std.os.windows.ws2_32;
            var sa: ws.sockaddr.in = undefined;
            var len: c_int = @sizeOf(ws.sockaddr.in);
            if (WinNet.getsockname(self.fd, @ptrCast(&sa), &len) != 0) return WinNet.lastErr();
            return std.mem.bigToNative(u16, sa.port);
        } else {
            var sa: c.sockaddr.in = undefined;
            var len: c.socklen_t = @sizeOf(c.sockaddr.in);
            _ = try checkInt(c.getsockname(self.fd, @ptrCast(&sa), &len));
            return std.mem.bigToNative(u16, sa.port);
        }
    }

    pub fn accept(self: Listener) Error!Stream {
        if (is_windows) {
            const ws = std.os.windows.ws2_32;
            const sock = WinNet.accept(self.fd, null, null);
            if (sock == WinNet.INVALID_SOCKET) return WinNet.lastErr();
            var one: c_int = 1;
            _ = WinNet.setsockopt(sock, ws.IPPROTO.TCP, ws.TCP.NODELAY, std.mem.asBytes(&one).ptr, @sizeOf(c_int));
            return .{ .fd = sock };
        } else {
            while (true) {
                const rc = c.accept(self.fd, null, null);
                if (rc < 0 and c.errno(rc) == .INTR) continue;
                const fd = try checkInt(rc);
                errdefer _ = c.close(fd);
                try setOptPosix(fd, c.IPPROTO.TCP, c.TCP.NODELAY, 1);
                if (is_bsd) try setOptPosix(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, 1);
                return .{ .fd = fd };
            }
        }
    }

    pub fn close(self: Listener) void {
        if (is_windows) {
            _ = WinNet.closesocket(self.fd);
        } else {
            _ = c.close(self.fd);
        }
    }
};

pub const Stream = struct {
    fd: Fd,

    pub fn connect(address: Address) Error!Stream {
        if (is_windows) {
            const ws = std.os.windows.ws2_32;
            WinNet.ensureInit();
            const sock = WinNet.socket(ws.AF.INET, ws.SOCK.STREAM, ws.IPPROTO.TCP);
            if (sock == WinNet.INVALID_SOCKET) return WinNet.lastErr();
            errdefer _ = WinNet.closesocket(sock);
            const sa = address.toWinSockaddr();
            if (WinNet.connect(sock, @ptrCast(&sa), @sizeOf(ws.sockaddr.in)) != 0) return WinNet.lastErr();
            var one: c_int = 1;
            _ = WinNet.setsockopt(sock, ws.IPPROTO.TCP, ws.TCP.NODELAY, std.mem.asBytes(&one).ptr, @sizeOf(c_int));
            return .{ .fd = sock };
        } else {
            const fd = try checkInt(c.socket(c.AF.INET, c.SOCK.STREAM, 0));
            errdefer _ = c.close(fd);
            const sa = address.toPosixSockaddr();
            while (true) {
                const rc = c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in));
                if (rc < 0 and c.errno(rc) == .INTR) continue;
                _ = try checkInt(rc);
                break;
            }
            try setOptPosix(fd, c.IPPROTO.TCP, c.TCP.NODELAY, 1);
            if (is_bsd) try setOptPosix(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, 1);
            return .{ .fd = fd };
        }
    }

    pub fn setNonblocking(self: Stream) Error!void {
        if (is_windows) return WinNet.setNonblocking(self.fd);
        return setFdNonblockingPosix(self.fd);
    }

    pub fn read(self: Stream, buf: []u8) Error!usize {
        if (is_windows) {
            const n: c_int = @intCast(@min(buf.len, std.math.maxInt(c_int)));
            const rc = WinNet.recv(self.fd, buf.ptr, n, 0);
            if (rc < 0) return WinNet.lastErr();
            return @intCast(rc);
        } else {
            while (true) {
                const rc = c.read(self.fd, buf.ptr, buf.len);
                if (rc < 0 and c.errno(rc) == .INTR) continue;
                return checkSize(rc);
            }
        }
    }

    pub fn write(self: Stream, bytes: []const u8) Error!usize {
        if (is_windows) {
            const n: c_int = @intCast(@min(bytes.len, std.math.maxInt(c_int)));
            const rc = WinNet.send(self.fd, bytes.ptr, n, 0);
            if (rc < 0) return WinNet.lastErr();
            return @intCast(rc);
        } else {
            while (true) {
                const rc = c.write(self.fd, bytes.ptr, bytes.len);
                if (rc < 0 and c.errno(rc) == .INTR) continue;
                return checkSize(rc);
            }
        }
    }

    pub fn writeAll(self: Stream, bytes: []const u8) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            done += try self.write(bytes[done..]);
        }
    }

    pub fn writevAll(self: Stream, buffers: []const []const u8) Error!void {
        if (is_windows) {
            for (buffers) |b| {
                if (b.len > 0) try self.writeAll(b);
            }
            return;
        }
        var iov: [16]c.iovec_const = undefined;
        var index: usize = 0;
        var skip: usize = 0;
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

    pub fn writev(self: Stream, buffers: []const []const u8) Error!usize {
        if (is_windows) {
            var total: usize = 0;
            for (buffers) |b| {
                if (b.len == 0) continue;
                const n = self.write(b) catch |e| {
                    if (total > 0 and e == error.WouldBlock) return total;
                    return e;
                };
                total += n;
                if (n < b.len) break;
            }
            return total;
        }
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

    pub fn peerClosed(self: Stream) bool {
        if (is_windows) {
            const ws = std.os.windows.ws2_32;
            var b: [1]u8 = undefined;
            const rc = WinNet.recv(self.fd, &b, 1, ws.MSG.PEEK);
            if (rc == 0) return true;
            if (rc < 0) return WinNet.WSAGetLastError() != 10035;
            return false;
        } else {
            var b: [1]u8 = undefined;
            const rc = c.recv(self.fd, &b, 1, c.MSG.PEEK | c.MSG.DONTWAIT);
            if (rc == 0) return true;
            if (rc < 0) {
                const e = c.errno(rc);
                return e != .AGAIN and e != .INTR;
            }
            return false;
        }
    }

    pub fn shutdownWrite(self: Stream) void {
        if (is_windows) {
            _ = WinNet.shutdown(self.fd, 1);
        } else {
            _ = c.shutdown(self.fd, 1);
        }
    }

    pub fn close(self: Stream) void {
        if (is_windows) {
            _ = WinNet.closesocket(self.fd);
        } else {
            _ = c.close(self.fd);
        }
    }
};

// ---------------------------------------------------------------------------
// Readiness polling (kqueue on macOS/FreeBSD, epoll on Linux, WSAPoll on Windows)
// ---------------------------------------------------------------------------

pub const Interest = enum { read, write };

pub const Event = struct {
    token: u64,
    readable: bool,
    writable: bool,
    hangup: bool,
};

pub const Pipe = struct {
    read_fd: Fd,
    write_fd: Fd,

    pub fn init() Error!Pipe {
        if (is_windows) {
            const listener = try Listener.listen(.loopback_any_port, .{});
            defer listener.close();
            const p = try listener.port();
            const w = try Stream.connect(Address.loopback(p));
            errdefer w.close();
            const r = try listener.accept();
            errdefer r.close();
            try r.setNonblocking();
            try w.setNonblocking();
            return .{ .read_fd = r.fd, .write_fd = w.fd };
        } else {
            var fds: [2]c.fd_t = undefined;
            _ = try checkInt(c.pipe(&fds));
            errdefer {
                _ = c.close(fds[0]);
                _ = c.close(fds[1]);
            }
            try setFdNonblockingPosix(fds[0]);
            try setFdNonblockingPosix(fds[1]);
            return .{ .read_fd = fds[0], .write_fd = fds[1] };
        }
    }

    pub fn deinit(self: Pipe) void {
        if (is_windows) {
            _ = WinNet.closesocket(self.read_fd);
            _ = WinNet.closesocket(self.write_fd);
        } else {
            _ = c.close(self.read_fd);
            _ = c.close(self.write_fd);
        }
    }

    pub fn wake(self: Pipe) void {
        const byte = [1]u8{1};
        if (is_windows) {
            _ = WinNet.send(self.write_fd, &byte, 1, 0);
        } else {
            _ = c.write(self.write_fd, &byte, 1);
        }
    }

    pub fn drain(self: Pipe) void {
        var buf: [64]u8 = undefined;
        if (is_windows) {
            while (WinNet.recv(self.read_fd, &buf, buf.len, 0) > 0) {}
        } else {
            while (c.read(self.read_fd, &buf, buf.len) > 0) {}
        }
    }
};

pub const Poller = if (is_windows) struct {
    const Entry = struct { fd: Fd, token: u64, interest: Interest };

    entries: std.ArrayList(Entry) = .empty,
    gpa: std.mem.Allocator = std.heap.smp_allocator,

    pub fn init() Error!Poller {
        WinNet.ensureInit();
        return .{};
    }

    pub fn deinit(self: *Poller) void {
        self.entries.deinit(self.gpa);
    }

    pub fn arm(self: *Poller, fd: Fd, token: u64, interest: Interest) Error!void {
        for (self.entries.items) |*e| {
            if (e.fd == fd) {
                e.token = token;
                e.interest = interest;
                return;
            }
        }
        self.entries.append(self.gpa, .{ .fd = fd, .token = token, .interest = interest }) catch return error.OutOfMemory;
    }

    pub fn wait(self: *Poller, out: []Event, timeout_ms: ?u32) Error![]Event {
        if (out.len == 0 or self.entries.items.len == 0) {
            if (timeout_ms) |ms| sleepMs(ms);
            return out[0..0];
        }
        var pfds = self.gpa.alloc(WinNet.WSAPOLLFD, self.entries.items.len) catch return error.OutOfMemory;
        defer self.gpa.free(pfds);
        for (self.entries.items, 0..) |e, i| {
            pfds[i] = .{
                .fd = e.fd,
                .events = if (e.interest == .read) WinNet.POLLRDNORM else WinNet.POLLWRNORM,
                .revents = 0,
            };
        }
        const t: c_int = if (timeout_ms) |ms| @intCast(ms) else -1;
        const rc = WinNet.WSAPoll(pfds.ptr, @intCast(pfds.len), t);
        if (rc < 0) return WinNet.lastErr();
        if (rc == 0) return out[0..0];

        var count: usize = 0;
        var write_idx: usize = 0;
        for (self.entries.items, 0..) |e, i| {
            const rev = pfds[i].revents;
            if (rev != 0 and count < out.len) {
                out[count] = .{
                    .token = e.token,
                    .readable = (rev & WinNet.POLLRDNORM) != 0,
                    .writable = (rev & WinNet.POLLWRNORM) != 0,
                    .hangup = (rev & (WinNet.POLLHUP | WinNet.POLLERR | WinNet.POLLNVAL)) != 0,
                };
                count += 1;
            } else {
                self.entries.items[write_idx] = e;
                write_idx += 1;
            }
        }
        self.entries.items.len = write_idx;
        return out[0..count];
    }
} else struct {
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

pub var termination_requested: std.atomic.Value(bool) = .init(false);

fn onTerminate(_: c.SIG) callconv(.c) void {
    termination_requested.store(true, .release);
}

pub fn installTerminationHandler() void {
    if (is_windows) return;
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
    if (is_windows) {
        WinNet.Sleep(@intCast(@min(ms, std.math.maxInt(u32))));
    } else {
        var ts: c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
        while (c.nanosleep(&ts, &ts) != 0) {}
    }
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

    var poller = try Poller.init();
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
