// SPDX-License-Identifier: GPL-2.0-or-later
//! A console of its own on each monitor (`monitors = "separate"`).
//!
//! The console on the virtual terminal keeps the keyboard, the VT and the first monitor. For each
//! other monitor it starts a second copy of itself, a screen, with a terminal and login of its own,
//! and lends it that monitor (a DRM lease). It passes the screen the keys while the keyboard is
//! there, and takes the monitor back before the VT is left. This file is what passes between them.

const std = @import("std");
const evdev = @import("evdev.zig");
const kbd = @import("kbd.zig");
const sys = @import("sys.zig");
const vtmod = @import("vt.zig");

const linux = std.os.linux;
const log = std.log.scoped(.screens);

/// Both ends are the same program, so a message is simply its bytes.
pub const Message = union(enum) {
    // To a screen.
    /// Draw: the monitor lent comes with this.
    show,
    /// Stop drawing and let go of the monitor; answered with `hidden`.
    hide,
    focus: struct {
        on: bool,
        /// The side the mouse came in from: -1 left, 1 right, 0 not the mouse.
        entered: i8 = 0,
    },
    key: kbd.Event,
    pointer: struct { event: evdev.Event, shift: bool, ctrl: bool, alt: bool },
    /// Scroll Lock.
    hold,
    /// The user is at another screen: no blanking.
    activity,

    // From a screen.
    hidden,
    /// The mouse was pushed off this side: -1 left, 1 right.
    edge: i8,
};

const Control = extern struct {
    header: linux.cmsghdr,
    fd: i32,
    pad: i32 = 0,
};

/// False if the other end is gone or not reading.
pub fn send(sock: i32, message: Message, with: ?i32) bool {
    if (sock < 0) return false;
    const iov = [1]std.posix.iovec_const{.{ .base = std.mem.asBytes(&message).ptr, .len = @sizeOf(Message) }};
    var control: Control = .{ .header = .{ .len = @sizeOf(linux.cmsghdr) + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS }, .fd = with orelse -1 };
    const header: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (with != null) &control else null,
        .controllen = if (with != null) @sizeOf(Control) else 0,
        .flags = 0,
    };
    while (true) {
        const rc = linux.sendmsg(sock, &header, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc == @sizeOf(Message),
            .INTR => {},
            else => return false,
        }
    }
}

pub const Received = union(enum) {
    message: struct { message: Message, fd: ?i32 },
    nothing,
    /// The other end has gone.
    closed,
};

pub fn receive(sock: i32) Received {
    var message: Message = undefined;
    var iov = [1]std.posix.iovec{.{ .base = std.mem.asBytes(&message).ptr, .len = @sizeOf(Message) }};
    var control: Control = undefined;
    var header: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = @sizeOf(Control), .flags = 0 };
    while (true) {
        const rc = linux.recvmsg(sock, &header, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const fd: ?i32 = if (header.controllen >= @sizeOf(linux.cmsghdr) + @sizeOf(i32) and
                    control.header.level == linux.SOL.SOCKET and control.header.type == linux.SCM.RIGHTS) control.fd else null;
                if (rc != @sizeOf(Message)) {
                    if (fd) |f| _ = sys.close(f);
                    return .closed;
                }
                return .{ .message = .{ .message = message, .fd = fd } };
            },
            .INTR => {},
            .AGAIN => return .nothing,
            else => return .closed,
        }
    }
}

/// Whether something is there to be received within `ms`.
pub fn wait(sock: i32, ms: i32) bool {
    var fds = [1]linux.pollfd{.{ .fd = sock, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&fds, 1, ms);
        if (linux.errno(rc) != .INTR) return linux.errno(rc) == .SUCCESS and rc > 0;
    }
}

/// The descriptor a screen finds its end of the socket on.
const screen_fd = 3;

/// A screen, as the console on the VT knows it.
pub const Follower = struct {
    pid: i32 = -1,
    sock: i32 = -1,
    /// The lease while it has a monitor; 0 while it has none.
    lessee: u32 = 0,
    /// How often it has died: after a few, it is not started again.
    deaths: u8 = 0,
    /// The port of the monitor it is for; 0 while the place is free.
    port: u32 = 0,
    started_ms: i64 = 0,

    pub fn alive(self: *const Follower) bool {
        return self.sock >= 0;
    }

    pub fn start(self: *Follower, vt_num: u32) bool {
        var ends: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &ends)) != .SUCCESS) return false;
        var number: [8]u8 = undefined;
        const vt_text = std.fmt.bufPrintSentinel(&number, "{d}", .{vt_num}, 0) catch unreachable;
        const argv = [_:null]?[*:0]const u8{ "dkconsole", "--vt", vt_text.ptr, "--screen" };
        const parent = linux.getpid();
        // libc's fork: see sys.zig.
        const forked = std.c.fork();
        if (forked == 0) {
            vtmod.forgetTaken();
            vtmod.defaultSignals();
            // Gone when the console on the VT is, however it went.
            _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.TERM), 0, 0, 0);
            if (linux.getppid() != parent) linux.exit_group(1);
            if (ends[1] == screen_fd) {
                _ = linux.fcntl(screen_fd, linux.F.SETFD, 0);
            } else if (linux.errno(linux.dup2(ends[1], screen_fd)) != .SUCCESS) linux.exit_group(1);
            _ = linux.execve("/proc/self/exe", &argv, std.c.environ);
            linux.exit_group(1);
        }
        _ = sys.close(ends[1]);
        if (forked < 0) {
            _ = sys.close(ends[0]);
            return false;
        }
        self.pid = @intCast(forked);
        self.sock = ends[0];
        self.lessee = 0;
        log.info("started a screen, pid {d}", .{self.pid});
        return true;
    }

    /// The socket's end: closing it tells the screen to stop.
    pub fn close(self: *Follower) void {
        if (self.sock >= 0) _ = sys.close(self.sock);
        self.sock = -1;
    }

    /// True once the process has been collected, or there is none.
    pub fn reap(self: *Follower) bool {
        if (self.pid <= 0) return true;
        var status: i32 = 0;
        const rc = linux.waitpid(self.pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == 0) return false;
        self.pid = -1;
        return true;
    }
};

/// The screen's end of the socket, in the process started by `Follower.start`.
pub fn link() i32 {
    _ = linux.fcntl(screen_fd, linux.F.SETFD, linux.FD_CLOEXEC);
    return screen_fd;
}

// ---- monitors plugged in and out ------------------------------------------------

/// Where the kernel announces changed hardware; -1 if it cannot be opened.
pub fn watchHotplug() i32 {
    const netlink_kobject_uevent = 15;
    const rc = linux.socket(linux.AF.NETLINK, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, netlink_kobject_uevent);
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: i32 = @intCast(rc);
    const address: linux.sockaddr.nl = .{ .pid = 0, .groups = 1 };
    if (linux.errno(linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.nl))) != .SUCCESS) {
        _ = sys.close(fd);
        return -1;
    }
    return fd;
}

/// Reads what was announced; true if any of it was a monitor coming or going.
pub fn hotplugged(fd: i32) bool {
    var found = false;
    var buf: [4096]u8 = undefined;
    // Bounded: the loop comes back for the rest.
    for (0..64) |_| {
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        found = found or isDisplayChange(buf[0..rc]);
    }
    return found;
}

fn isDisplayChange(event: []const u8) bool {
    var drm = false;
    var changed = false;
    var parts = std.mem.splitScalar(u8, event, 0);
    while (parts.next()) |part| {
        drm = drm or std.mem.eql(u8, part, "SUBSYSTEM=drm");
        // The second is the same asked for by hand, through the card's `uevent` file.
        changed = changed or std.mem.eql(u8, part, "HOTPLUG=1") or std.mem.eql(u8, part, "SYNTH_ARG_HOTPLUG=1");
    }
    return drm and changed;
}

test "only a display's hotplug is one" {
    try std.testing.expect(isDisplayChange("change@/devices/x/drm/card0\x00ACTION=change\x00SUBSYSTEM=drm\x00HOTPLUG=1\x00"));
    try std.testing.expect(!isDisplayChange("add@/devices/usb\x00SUBSYSTEM=usb\x00HOTPLUG=1\x00"));
    try std.testing.expect(!isDisplayChange("change@/x\x00SUBSYSTEM=drm\x00LEASE=1\x00"));
}

test "messages pass between the two ends, with a descriptor when there is one" {
    var ends: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &ends)));
    defer _ = sys.close(ends[1]);
    try std.testing.expect(receive(ends[1]) == .nothing);
    var key: kbd.Event = .{ .code = 30, .action = .press, .ctrl = true, .text_len = 1 };
    key.text[0] = 'a';
    try std.testing.expect(send(ends[0], .{ .key = key }, null));
    try std.testing.expect(send(ends[0], .show, ends[0]));
    try std.testing.expect(wait(ends[1], 0));
    const first = receive(ends[1]).message;
    try std.testing.expect(first.fd == null and first.message.key.ctrl);
    try std.testing.expectEqualStrings("a", first.message.key.textSlice());
    const second = receive(ends[1]).message;
    try std.testing.expect(second.message == .show and second.fd != null);
    _ = sys.close(second.fd.?);
    _ = sys.close(ends[0]);
    try std.testing.expect(receive(ends[1]) == .closed);
}
