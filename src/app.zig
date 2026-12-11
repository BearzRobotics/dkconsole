// SPDX-License-Identifier: GPL-2.0-or-later
//! One graphical program full screen, from the console: `app obs` in `[commands]`. It runs on a
//! virtual terminal of its own through `su`, so that PAM gives it a session there as it would a
//! login, and a compositor made for one program draws it: dkde-run, or else cage. The console
//! keeps nothing of the screen or the keyboard meanwhile; it is only a VT switch away.

const std = @import("std");
const commands = @import("commands.zig");
const sys = @import("sys.zig");
const vtmod = @import("vt.zig");

const linux = std.os.linux;
const VT_WAITACTIVE = 0x5607;
const TIOCSCTTY = 0x540e;

/// What the user's shell is given. `line` is theirs, as they would type it.
pub fn script(out: []u8, line: []const u8) ?[:0]const u8 {
    var w: std.Io.Writer = .fixed(out);
    write(&w, line) catch return null;
    const n = w.end;
    if (n >= out.len) return null;
    out[n] = 0;
    return out[0..n :0];
}

fn write(w: *std.Io.Writer, line: []const u8) !void {
    try w.print("if command -v dkde-run >/dev/null 2>&1; then exec dkde-run {s}\n", .{line});
    try w.writeAll("elif command -v cage >/dev/null 2>&1; then exec cage -- sh -c '");
    for (line) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    try w.writeAll("'\nfi\necho 'install dkde-run or cage to run an app full screen' >&2\nexit 127\n");
}

/// Starts `line` as the user `name` on tty `vt`; it waits there until that VT is on screen. Its
/// error output comes back through `slot`, as a background command's does. Needs root.
pub fn start(slot: *commands.Running, line: []const u8, name: []const u8, vt: u32) error{Failed}!void {
    var script_buf: [2048]u8 = undefined;
    const text = script(&script_buf, line) orelse return error.Failed;
    var name_buf: [256]u8 = undefined;
    const user = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{name}, 0) catch return error.Failed;
    var tty_buf: [32]u8 = undefined;
    const tty = std.fmt.bufPrintSentinel(&tty_buf, "/dev/tty{d}", .{vt}, 0) catch return error.Failed;
    var vtnr_buf: [24]u8 = undefined;
    const vtnr = std.fmt.bufPrintSentinel(&vtnr_buf, "XDG_VTNR={d}", .{vt}, 0) catch return error.Failed;

    const su: [*:0]const u8 = if (sys.exists("/bin/su")) "/bin/su" else "/usr/bin/su";
    // `-` gives the login's own environment; pam_systemd reads the XDG ones before that.
    const argv = [_:null]?[*:0]const u8{ "su", "-s", "/bin/sh", "-", user.ptr, "-c", text.ptr };
    const envp = [_:null]?[*:0]const u8{ "TERM=linux", "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "XDG_SEAT=seat0", vtnr.ptr, "XDG_SESSION_TYPE=wayland" };

    var ends: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })) != .SUCCESS) return error.Failed;
    errdefer _ = sys.close(ends[0]);
    defer _ = sys.close(ends[1]);
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (linux.errno(linux.fcntl(ends[0], linux.F.SETFL, nonblock)) != .SUCCESS) return error.Failed;

    // libc's fork: see sys.zig.
    const forked = std.c.fork();
    if (forked < 0) return error.Failed;
    if (forked == 0) {
        vtmod.forgetTaken();
        vtmod.defaultSignals();
        _ = linux.setsid();
        const fd = linux.open(tty.ptr, .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(fd) != .SUCCESS) linux.exit_group(125);
        _ = linux.ioctl(@intCast(fd), TIOCSCTTY, 0);
        if (linux.errno(linux.dup2(@intCast(fd), 0)) != .SUCCESS) linux.exit_group(125);
        if (linux.errno(linux.dup2(@intCast(fd), 1)) != .SUCCESS) linux.exit_group(125);
        if (linux.errno(linux.dup2(ends[1], 2)) != .SUCCESS) linux.exit_group(125);
        _ = linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0);
        // A session started on a VT that is not on screen is not given the screen or the keys.
        while (linux.errno(linux.ioctl(0, VT_WAITACTIVE, vt)) == .INTR) {}
        _ = linux.execve(su, &argv, &envp);
        linux.exit_group(125);
    }
    // `su` passes SIGTERM on to the program; SIGHUP would end only `su`.
    slot.* = .{ .pid = @intCast(forked), .group = @intCast(forked), .fd = ends[0], .stop = .TERM };
    slot.line_len = @min(line.len, slot.line.len);
    @memcpy(slot.line[0..slot.line_len], line[0..slot.line_len]);
}

test "the script tries dkde-run, then cage, and quotes for cage" {
    var buf: [512]u8 = undefined;
    const text = script(&buf, "mpv 'a b.mkv'").?;
    try std.testing.expect(std.mem.indexOf(u8, text, "exec dkde-run mpv 'a b.mkv'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cage -- sh -c 'mpv '\\''a b.mkv'\\'''\n") != null);
    var small: [16]u8 = undefined;
    try std.testing.expect(script(&small, "obs") == null);
}
