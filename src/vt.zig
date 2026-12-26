// SPDX-License-Identifier: GPL-2.0-or-later
//! The kernel's VT layer (SPEC.md 5.11, *VT handling*). It is the protocol every
//! display program uses, so the console coexists with labwc under seatd, or any
//! other compositor, on another VT.

const std = @import("std");
const sys = @import("sys.zig");

const log = std.log.scoped(.vt);

const KDSETMODE: c_ulong = 0x4B3A;
const KDSKBMODE: c_ulong = 0x4B45;
const KDGKBMODE: c_ulong = 0x4B44;
const KD_TEXT = 0;
const KD_GRAPHICS = 1;
const K_UNICODE = 3;
const K_OFF = 4;

const VT_GETMODE: c_ulong = 0x5601;
const VT_SETMODE: c_ulong = 0x5602;
const VT_GETSTATE: c_ulong = 0x5603;
const VT_RELDISP: c_ulong = 0x5605;
const VT_ACTIVATE: c_ulong = 0x5606;
const VT_AUTO = 0;
const VT_PROCESS = 1;
const VT_ACKACQ = 2;

const VtMode = extern struct { mode: u8, waitv: u8, relsig: i16, acqsig: i16, frsig: i16 };
const VtState = extern struct { v_active: u16, v_signal: u16, v_state: u16 };

pub const SIGHUP = 1;
pub const SIGINT = 2;
pub const SIGTERM = 15;
pub const SIGCHLD = 17;
pub const SIGUSR1 = 10; // the kernel asks us to release the VT
pub const SIGUSR2 = 12; // the VT is ours again

/// The VT this process has taken, for `restoreAfterPanic`.
var taken_fd: c_int = -1;

/// For a forked child: the VT is the parent's, and a panic here must not touch it.
pub fn forgetTaken() void {
    taken_fd = -1;
}

/// For tests.
pub fn pretendTaken(fd: c_int) void {
    taken_fd = fd;
}

pub fn hasTaken() bool {
    return taken_fd >= 0;
}

/// A panic runs no cleanup, and a VT left taken has a dead keyboard until
/// something restarts the console. Only ioctls: safe in any state.
pub fn restoreAfterPanic() void {
    if (taken_fd < 0) return;
    const vt: Vt = .{ .fd = taken_fd, .num = 0 };
    vt.restoreText();
}

pub const Vt = struct {
    fd: c_int,
    num: u32,

    pub fn open(num: u32) ?Vt {
        var b: [24]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&b, "/dev/tty{d}", .{num}, 0) catch return null;
        const fd = sys.open(path.ptr, sys.O_RDWR | sys.O_CLOEXEC | 0o400); // O_NOCTTY
        if (fd < 0) return null;
        return .{ .fd = fd, .num = num };
    }

    pub fn close(self: *Vt) void {
        _ = sys.close(self.fd);
        self.fd = -1;
    }

    /// Put the VT back the way a text getty expects it. Every start does this
    /// first, because a crash cannot (SPEC.md 5.11, *Restoring the VT*).
    pub fn restoreText(self: *const Vt) void {
        _ = sys.ioctl(self.fd, KDSETMODE, @as(c_ulong, KD_TEXT));
        _ = sys.ioctl(self.fd, KDSKBMODE, @as(c_ulong, K_UNICODE));
        const auto: VtMode = .{ .mode = VT_AUTO, .waitv = 0, .relsig = 0, .acqsig = 0, .frsig = 0 };
        _ = sys.ioctl(self.fd, VT_SETMODE, &auto);
    }

    /// Take the VT: switching away asks us first, the kernel stops drawing text
    /// on it, and keystrokes reach only us.
    pub fn take(self: *const Vt) bool {
        taken_fd = self.fd;
        const mode: VtMode = .{ .mode = VT_PROCESS, .waitv = 0, .relsig = SIGUSR1, .acqsig = SIGUSR2, .frsig = 0 };
        if (sys.ioctl(self.fd, VT_SETMODE, &mode) != 0) {
            log.err("tty{d}: VT_SETMODE failed (errno {d}); switching away will not be announced", .{ self.num, sys.errno() });
            return false;
        }
        if (sys.ioctl(self.fd, KDSETMODE, @as(c_ulong, KD_GRAPHICS)) != 0)
            log.warn("tty{d}: KDSETMODE KD_GRAPHICS failed (errno {d}); the kernel may draw over the screen", .{ self.num, sys.errno() });
        if (sys.ioctl(self.fd, KDSKBMODE, @as(c_ulong, K_OFF)) != 0)
            log.warn("tty{d}: KDSKBMODE K_OFF failed (errno {d}); keys may also reach the kernel console", .{ self.num, sys.errno() });
        log.debug("tty{d}: taken (VT_PROCESS, KD_GRAPHICS, K_OFF)", .{self.num});
        return true;
    }

    /// Puts the keyboard in Unicode mode and returns the mode it was in. In any other mode the
    /// kernel answers `KDGKBENT` with "no key" for every character outside Latin-1.
    pub fn unicodeKeys(self: *const Vt) c_int {
        var mode: c_int = K_OFF;
        _ = sys.ioctl(self.fd, KDGKBMODE, &mode);
        _ = sys.ioctl(self.fd, KDSKBMODE, @as(c_ulong, K_UNICODE));
        return mode;
    }

    /// Goes back to `mode`, dropping what the kernel queued on the VT meanwhile: it is not for us.
    pub fn restoreKeys(self: *const Vt, mode: c_int) void {
        if (sys.ioctl(self.fd, KDSKBMODE, @as(c_ulong, @intCast(mode))) != 0)
            log.warn("tty{d}: cannot restore the keyboard mode (errno {d})", .{ self.num, sys.errno() });
        _ = tcflush(self.fd, 0); // TCIFLUSH
    }

    /// Whether this VT is the one on screen.
    pub fn isActive(self: *const Vt) bool {
        var st: VtState = undefined;
        if (sys.ioctl(self.fd, VT_GETSTATE, &st) != 0) return true;
        return st.v_active == self.num;
    }

    /// Acknowledge a release request. Always sent, even mid-redraw: without it
    /// the kernel refuses the switch and the user cannot leave.
    pub fn ackRelease(self: *const Vt) void {
        if (sys.ioctl(self.fd, VT_RELDISP, @as(c_ulong, 1)) != 0) log.warn("tty{d}: VT_RELDISP (release) failed, errno {d}", .{ self.num, sys.errno() });
    }

    pub fn ackAcquire(self: *const Vt) void {
        if (sys.ioctl(self.fd, VT_RELDISP, @as(c_ulong, VT_ACKACQ)) != 0) log.warn("tty{d}: VT_RELDISP (acquire) failed, errno {d}", .{ self.num, sys.errno() });
    }

    /// The VT before or after this one that something has open, as Alt+Left and Right go.
    pub fn neighbour(self: *const Vt, forward: bool) ?u32 {
        var st: VtState = undefined;
        if (sys.ioctl(self.fd, VT_GETSTATE, &st) != 0) return null;
        return openNeighbour(st.v_state, self.num, forward);
    }

    /// The VT on screen.
    pub fn activeNum(self: *const Vt) ?u32 {
        var st: VtState = undefined;
        if (sys.ioctl(self.fd, VT_GETSTATE, &st) != 0) return null;
        return st.v_active;
    }

    /// A VT nothing has open, for a program that is to have the screen to itself.
    pub fn spare(self: *const Vt) ?u32 {
        var st: VtState = undefined;
        if (sys.ioctl(self.fd, VT_GETSTATE, &st) != 0) return null;
        return firstSpare(st.v_state);
    }

    pub fn activate(self: *const Vt, n: u32) void {
        // The active VT is logged too: a switch that "does nothing" is then visible as a request the
        // kernel accepted (it may still be waiting for another VT's process to let go) or refused.
        var st: VtState = undefined;
        const active: u32 = if (sys.ioctl(self.fd, VT_GETSTATE, &st) == 0) st.v_active else 0;
        if (sys.ioctl(self.fd, VT_ACTIVATE, @as(c_ulong, n)) != 0) {
            log.warn("tty{d}: switch to tty{d} refused by the kernel (VT_ACTIVATE errno {d}; active tty{d})", .{ self.num, n, sys.errno(), active });
        } else {
            log.info("tty{d}: switch to tty{d} requested (active tty{d})", .{ self.num, n, active });
        }
    }
};

/// Bit N of `open` is ttyN (VT_GETSTATE reports 1 to 15); the search wraps and skips closed ones.
fn openNeighbour(open: u16, current: u32, forward: bool) ?u32 {
    var n = current;
    for (0..15) |_| {
        n = if (forward) (if (n >= 15) 1 else n + 1) else (if (n <= 1 or n > 15) 15 else n - 1);
        if (n == current) break;
        if (open & (@as(u16, 1) << @intCast(n)) != 0) return n;
    }
    return null;
}

/// From 7 up: logind starts a getty on a lower one as soon as it is switched to.
fn firstSpare(open: u16) ?u32 {
    var n: u5 = 7;
    while (n <= 15) : (n += 1) if (open & (@as(u16, 1) << @intCast(n)) == 0) return n;
    return null;
}

test "a spare VT is the first closed one from 7" {
    try std.testing.expectEqual(@as(?u32, 7), firstSpare(0b0111111));
    try std.testing.expectEqual(@as(?u32, 9), firstSpare((1 << 7) | (1 << 8)));
    try std.testing.expectEqual(@as(?u32, null), firstSpare(0xffff));
}

test "Alt+Left and Right go to the next open VT, wrapping" {
    const open: u16 = (1 << 1) | (1 << 2) | (1 << 7);
    try std.testing.expectEqual(@as(?u32, 7), openNeighbour(open, 2, true));
    try std.testing.expectEqual(@as(?u32, 1), openNeighbour(open, 7, true));
    try std.testing.expectEqual(@as(?u32, 7), openNeighbour(open, 1, false));
    try std.testing.expectEqual(@as(?u32, null), openNeighbour(1 << 3, 3, true));
}

// ---- signals through a pipe -----------------------------------------------------

extern fn signal(sig: c_int, handler: *const fn (c_int) callconv(.c) void) ?*anyopaque;

/// For a child about to run another program: no signal blocked, ignored or caught.
pub fn defaultSignals() void {
    const linux = std.os.linux;
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    inline for (.{ linux.SIG.HUP, linux.SIG.INT, linux.SIG.QUIT, linux.SIG.PIPE, linux.SIG.ALRM, linux.SIG.TERM, linux.SIG.CHLD, linux.SIG.USR1, linux.SIG.USR2, linux.SIG.TSTP, linux.SIG.TTIN, linux.SIG.TTOU, linux.SIG.XFSZ }) |s| _ = linux.sigaction(s, &default, null);
    const none = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
}
extern fn tcflush(fd: c_int, queue: c_int) c_int;
extern fn pipe2(fds: *[2]c_int, flags: c_int) c_int;

var pipe_write: c_int = -1;

fn handler(sig: c_int) callconv(.c) void {
    const saved = sys.errno();
    const b: [1]u8 = .{@intCast(sig)};
    _ = sys.write(pipe_write, &b, 1);
    sys.__errno_location().* = saved;
}

/// Install handlers that turn the signals the console cares about into bytes
/// on a pipe, so the main loop sees them in its `poll`. Returns the read end.
pub fn installSignals() ?c_int {
    var fds: [2]c_int = undefined;
    if (pipe2(&fds, sys.O_CLOEXEC | sys.O_NONBLOCK) != 0) return null;
    pipe_write = fds[1];
    for ([_]c_int{ SIGUSR1, SIGUSR2, SIGTERM, SIGINT, SIGHUP, SIGCHLD }) |s| _ = signal(s, handler);
    return fds[0];
}

/// Pending signal numbers, oldest first.
pub fn drainSignals(fd: c_int, buf: []u8) []const u8 {
    const n = sys.read(fd, buf.ptr, buf.len);
    return if (n > 0) buf[0..@intCast(n)] else buf[0..0];
}
