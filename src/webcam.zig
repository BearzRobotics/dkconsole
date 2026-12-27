// SPDX-License-Identifier: GPL-2.0-or-later
//! The console as a webcam: its picture written to a v4l2loopback device, which OBS, a browser or
//! ffmpeg then reads like any camera. Nothing here waits for a reader; a frame nobody takes is
//! simply replaced by the next. `modprobe v4l2loopback` makes the device.

const std = @import("std");
const sys = @import("sys.zig");

const linux = std.os.linux;

const Capability = extern struct { driver: [16]u8, card: [32]u8, bus_info: [32]u8, version: u32, capabilities: u32, device_caps: u32, reserved: [3]u32 };
const PixFormat = extern struct { width: u32, height: u32, pixelformat: u32, field: u32, bytesperline: u32, sizeimage: u32, colorspace: u32, priv: u32, flags: u32, ycbcr_enc: u32, quantization: u32, xfer_func: u32 };
/// `struct v4l2_format`: the union is 200 bytes and holds pointers in other members, so is aligned.
const Format = extern struct {
    type: u32,
    fmt: extern union { pix: PixFormat, raw: [200]u8, aligned: u64 },
};

fn ioc(dir: u32, nr: u32, size: u32) u32 {
    return dir << 30 | size << 16 | @as(u32, 'V') << 8 | nr;
}
const VIDIOC_QUERYCAP = ioc(2, 0, @sizeOf(Capability));
const VIDIOC_S_FMT = ioc(3, 5, @sizeOf(Format));
const output = 2; // V4L2_BUF_TYPE_VIDEO_OUTPUT
const field_none = 1;
const colorspace_srgb = 8;
const yuyv = std.mem.readInt(u32, "YUYV", .little);

pub const Error = error{
    /// The v4l2loopback module is not loaded: not installed, or not modprobed.
    NoModule,
    /// The module is loaded but has made no device.
    NoDevice,
    /// The device named is not there.
    Missing,
    /// The device named is not a v4l2loopback one; a real camera is never written to.
    NotLoopback,
    /// The device may not be opened by this process.
    Denied,
    /// A reader holds the device at another size.
    Busy,
    Failed,
};

/// Opens `path` if it is a loopback device.
fn openLoopback(path: [*:0]const u8) Error!i32 {
    const fd = sys.open(path, sys.O_RDWR | sys.O_NONBLOCK | sys.O_CLOEXEC);
    if (fd < 0) return switch (sys.errno()) {
        sys.EACCES, 1 => error.Denied, // EPERM
        2, 19 => error.Missing, // ENOENT, ENODEV
        16 => error.Busy,
        else => error.Failed,
    };
    var cap: Capability = undefined;
    if (sys.ioctl(fd, VIDIOC_QUERYCAP, &cap) != 0 or !std.mem.eql(u8, std.mem.sliceTo(&cap.driver, 0), "v4l2 loopback")) {
        _ = sys.close(fd);
        return error.NotLoopback;
    }
    // One console writes a device: the lock goes with the open file, so it ends with the console.
    if (linux.errno(linux.flock(fd, lock_ex | lock_nb)) != .SUCCESS) {
        _ = sys.close(fd);
        return error.Busy;
    }
    return fd;
}

const lock_ex = 2;
const lock_nb = 4;

const Opened = struct { fd: i32, number: u32 = 0 };

/// The device named, or with no name the free loopback with the lowest number from `from` on: one
/// that another console (another tty's) has open is passed over.
fn openDevice(name: []const u8, from: u32) Error!Opened {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (name.len > 0) {
        const z = sys.pathZ(&buf, name) orelse return error.Failed;
        return .{ .fd = try openLoopback(z.ptr) };
    }
    var denied = false;
    var busy = false;
    var n: u32 = from;
    while (n < 64) : (n += 1) {
        const path = std.fmt.bufPrintSentinel(&buf, "/dev/video{d}", .{n}, 0) catch return error.Failed;
        if (openLoopback(path.ptr)) |fd| return .{ .fd = fd, .number = n } else |e| switch (e) {
            error.Denied => denied = true,
            error.Busy => busy = true,
            else => {},
        }
    }
    // Nothing usable: say why, from the likeliest cause back.
    if (busy) return error.Busy;
    if (!sys.exists("/sys/module/v4l2loopback")) return error.NoModule;
    return if (denied) error.Denied else error.NoDevice;
}

/// What modprobe is given. No argument may hold a space: modprobe passes them on as one line and the
/// kernel splits that at spaces.
const module_args = [4][*:0]const u8{ "v4l2loopback", "devices=4", "exclusive_caps=1,1,1,1", "card_label=dkconsole-1,dkconsole-2,dkconsole-3,dkconsole-4" };

/// Starts `modprobe v4l2loopback devices=4 exclusive_caps=1,1,1,1 card_label=dkconsole-1,...` (one camera per tty), with nothing but those
/// arguments, and does not wait for it: the console goes on answering the keyboard and the VT switch while it
/// runs. The process id, or null when it could not be started. `modprobeDone` says how it ended.
pub fn startModprobe() ?i32 {
    const paths = [_][*:0]const u8{ "/usr/sbin/modprobe", "/sbin/modprobe", "/usr/bin/modprobe", "/bin/modprobe" };
    const path = for (paths) |p| {
        if (sys.exists(std.mem.span(p))) break p;
    } else return null;
    const argv = [_:null]?[*:0]const u8{ path, module_args[0], module_args[1], module_args[2], module_args[3] };
    const envp = [_:null]?[*:0]const u8{"PATH=/usr/sbin:/usr/bin:/sbin:/bin"};
    // libc's fork, as elsewhere: see sys.readInChild.
    const forked = std.c.fork();
    if (forked < 0) return null;
    if (forked == 0) {
        @import("vt.zig").forgetTaken();
        const null_fd = sys.open("/dev/null", sys.O_RDWR);
        if (null_fd >= 0) for ([_]i32{ 0, 1, 2 }) |fd| {
            _ = linux.dup2(null_fd, fd);
        };
        _ = linux.execve(path, &argv, &envp);
        linux.exit_group(127);
    }
    return @intCast(forked);
}

/// How the modprobe `pid` ended: null while it runs; true: it said it succeeded. With `give_up` a
/// modprobe that is still running is killed and counts as failed.
pub fn modprobeDone(pid: i32, give_up: bool) ?bool {
    var status: i32 = 0;
    if (linux.waitpid(pid, &status, linux.W.NOHANG) == pid)
        return linux.W.IFEXITED(@bitCast(status)) and linux.W.EXITSTATUS(@bitCast(status)) == 0;
    if (!give_up) return null;
    _ = linux.kill(pid, .KILL);
    _ = linux.waitpid(pid, &status, 0);
    return false;
}

fn setFormat(fd: i32, w: u32, height: u32) Error!void {
    var format: Format = .{ .type = output, .fmt = .{ .raw = @splat(0) } };
    format.fmt.pix = .{ .width = w, .height = height, .pixelformat = yuyv, .field = field_none, .bytesperline = w * 2, .sizeimage = w * 2 * height, .colorspace = colorspace_srgb, .priv = 0, .flags = 0, .ycbcr_enc = 0, .quantization = 0, .xfer_func = 0 };
    if (sys.ioctl(fd, VIDIOC_S_FMT, &format) != 0) return if (sys.errno() == 16) error.Busy else error.Failed; // EBUSY
    const got = format.fmt.pix;
    if (got.width != w or got.height != height or got.pixelformat != yuyv) return error.Busy;
}

pub const Camera = struct {
    fd: i32 = -1,
    width: u32 = 0,
    height: u32 = 0,
    /// The picture as the console paints it, 4 bytes a pixel.
    picture: []align(4096) u8 = &.{},
    /// The same as it is sent.
    frame: []u8 = &.{},

    pub fn active(self: *const Camera) bool {
        return self.fd >= 0;
    }

    /// `width` is rounded down to a pair of pixels, which share their colour in this format.
    pub fn start(self: *Camera, allocator: std.mem.Allocator, device: []const u8, width: u32, height: u32) Error!void {
        std.debug.assert(!self.active());
        const w = width & ~@as(u32, 1);
        // The format sizes are 32 bits: nothing near them is a screen.
        if (w == 0 or height == 0 or w > 16384 or height > 16384) return error.Failed;
        // With no device named, one that a reader holds at another size is passed over for the next.
        var from: u32 = 0;
        var passed_over = false;
        const fd = while (true) {
            // Having passed one over, "no device" is really "all in use".
            const opened = openDevice(device, from) catch |e| return if (passed_over and e == error.NoDevice) error.Busy else e;
            if (setFormat(opened.fd, w, height)) break opened.fd else |e| {
                _ = sys.close(opened.fd);
                if (device.len > 0 or e != error.Busy) return e;
                passed_over = true;
                from = opened.number + 1;
            }
        };
        errdefer _ = sys.close(fd);

        const picture = allocator.alignedAlloc(u8, .fromByteUnits(4096), @as(usize, w) * height * 4) catch return error.Failed;
        errdefer allocator.free(picture);
        const frame = allocator.alloc(u8, @as(usize, w) * height * 2) catch return error.Failed;
        self.* = .{ .fd = fd, .width = w, .height = height, .picture = picture, .frame = frame };
    }

    /// Sends what is in `picture`. False: the device has gone.
    pub fn send(self: *Camera) bool {
        convert(self.frame, self.picture);
        return self.write();
    }

    /// The last frame again, for a screen that has nothing new to show.
    pub fn write(self: *Camera) bool {
        const n = sys.write(self.fd, self.frame.ptr, self.frame.len);
        return n >= 0 or sys.errno() == sys.EAGAIN or sys.errno() == sys.EINTR;
    }

    pub fn stop(self: *Camera, allocator: std.mem.Allocator) void {
        if (!self.active()) return;
        // The device keeps its last frame for later readers: not the screen, then.
        @memset(self.picture, 0);
        _ = self.send();
        _ = sys.close(self.fd);
        allocator.free(self.picture);
        allocator.free(self.frame);
        self.* = .{};
    }
};

/// B G R X to Y U Y V, in the narrow range of BT.601 that readers assume. `to` is half as long.
pub fn convert(to: []u8, from: []const u8) void {
    var i: usize = 0;
    var o: usize = 0;
    while (i + 8 <= from.len and o + 4 <= to.len) : ({
        i += 8;
        o += 4;
    }) {
        const b0: i32 = from[i];
        const g0: i32 = from[i + 1];
        const r0: i32 = from[i + 2];
        const b1: i32 = from[i + 4];
        const g1: i32 = from[i + 5];
        const r1: i32 = from[i + 6];
        const r = (r0 + r1) >> 1;
        const g = (g0 + g1) >> 1;
        const b = (b0 + b1) >> 1;
        to[o] = @intCast(((66 * r0 + 129 * g0 + 25 * b0 + 128) >> 8) + 16);
        to[o + 1] = @intCast(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
        to[o + 2] = @intCast(((66 * r1 + 129 * g1 + 25 * b1 + 128) >> 8) + 16);
        to[o + 3] = @intCast(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
    }
}

test "black, white and the primaries come out in range" {
    var out: [4]u8 = undefined;
    const cases = [_]struct { bgr: [3]u8, y: u8, u: u8, v: u8 }{
        .{ .bgr = .{ 0, 0, 0 }, .y = 16, .u = 128, .v = 128 },
        .{ .bgr = .{ 255, 255, 255 }, .y = 235, .u = 128, .v = 128 },
        .{ .bgr = .{ 0, 0, 255 }, .y = 82, .u = 90, .v = 240 },
        .{ .bgr = .{ 255, 0, 0 }, .y = 41, .u = 240, .v = 110 },
    };
    for (cases) |c| {
        const pixel = [4]u8{ c.bgr[0], c.bgr[1], c.bgr[2], 0 };
        convert(&out, &(pixel ++ pixel));
        try std.testing.expectEqualSlices(u8, &.{ c.y, c.u, c.y, c.v }, &out);
    }
}

test "modprobe's arguments hold no space, which the kernel would split them at" {
    for (module_args) |a| try std.testing.expect(std.mem.indexOfScalar(u8, std.mem.span(a), ' ') == null);
}

test "the structures are the kernel's size, and a file that is no camera is left alone" {
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(Capability));
    try std.testing.expectEqual(@as(usize, 208), @sizeOf(Format));
    var camera: Camera = .{};
    try std.testing.expectError(error.NotLoopback, camera.start(std.testing.allocator, "/dev/null", 64, 48));
}
