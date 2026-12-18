// SPDX-License-Identifier: GPL-2.0-or-later
//! KMS through the DRM ioctls, without libdrm (SPEC.md 5.11, *Display*).
//! The structures are the kernel's `drm.h` and `drm_mode.h`. Rendering is on
//! the CPU into two dumb buffers that are swapped with page flips, so this
//! works with any kernel DRM driver, `simpledrm` included.

const std = @import("std");
const sys = @import("sys.zig");

const log = std.log.scoped(.drm);

// ---- ioctl numbers ----------------------------------------------------------

const IOC_NONE = 0;
const IOC_WRITE = 1;
const IOC_READ = 2;

fn ioc(dir: u32, nr: u32, size: u32) c_ulong {
    return (@as(c_ulong, dir) << 30) | (@as(c_ulong, size) << 16) | (@as(c_ulong, 'd') << 8) | nr;
}
fn iowr(nr: u32, comptime T: type) c_ulong {
    return ioc(IOC_READ | IOC_WRITE, nr, @sizeOf(T));
}

pub const ModeInfo = extern struct {
    clock: u32,
    hdisplay: u16,
    hsync_start: u16,
    hsync_end: u16,
    htotal: u16,
    hskew: u16,
    vdisplay: u16,
    vsync_start: u16,
    vsync_end: u16,
    vtotal: u16,
    vscan: u16,
    vrefresh: u32,
    flags: u32,
    type: u32,
    name: [32]u8,
};

const CardRes = extern struct {
    fb_id_ptr: u64 = 0,
    crtc_id_ptr: u64 = 0,
    connector_id_ptr: u64 = 0,
    encoder_id_ptr: u64 = 0,
    count_fbs: u32 = 0,
    count_crtcs: u32 = 0,
    count_connectors: u32 = 0,
    count_encoders: u32 = 0,
    min_width: u32 = 0,
    max_width: u32 = 0,
    min_height: u32 = 0,
    max_height: u32 = 0,
};

const GetConnector = extern struct {
    encoders_ptr: u64 = 0,
    modes_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_modes: u32 = 0,
    count_props: u32 = 0,
    count_encoders: u32 = 0,
    encoder_id: u32 = 0,
    connector_id: u32 = 0,
    connector_type: u32 = 0,
    connector_type_id: u32 = 0,
    connection: u32 = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    subpixel: u32 = 0,
    pad: u32 = 0,
};

const GetEncoder = extern struct {
    encoder_id: u32,
    encoder_type: u32 = 0,
    crtc_id: u32 = 0,
    possible_crtcs: u32 = 0,
    possible_clones: u32 = 0,
};

const Crtc = extern struct {
    set_connectors_ptr: u64 = 0,
    count_connectors: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    gamma_size: u32 = 0,
    mode_valid: u32 = 0,
    mode: ModeInfo = std.mem.zeroes(ModeInfo),
};

const CreateDumb = extern struct { height: u32, width: u32, bpp: u32, flags: u32 = 0, handle: u32 = 0, pitch: u32 = 0, size: u64 = 0 };
const MapDumb = extern struct { handle: u32, pad: u32 = 0, offset: u64 = 0 };
const DestroyDumb = extern struct { handle: u32 };
const FbCmd2 = extern struct {
    fb_id: u32 = 0,
    width: u32,
    height: u32,
    pixel_format: u32,
    flags: u32 = 0,
    handles: [4]u32 = @splat(0),
    pitches: [4]u32 = @splat(0),
    offsets: [4]u32 = @splat(0),
    modifier: [4]u64 = @splat(0),
};
const PageFlip = extern struct { crtc_id: u32, fb_id: u32, flags: u32, reserved: u32 = 0, user_data: u64 = 0 };
const ObjProperties = extern struct { props_ptr: u64 = 0, values_ptr: u64 = 0, count: u32 = 0, obj_id: u32, obj_type: u32 };
const Property = extern struct { values_ptr: u64 = 0, blobs_ptr: u64 = 0, prop_id: u32, flags: u32 = 0, name: [32]u8 = @splat(0), count_values: u32 = 0, count_blobs: u32 = 0 };
const SetConnectorProperty = extern struct { value: u64, prop_id: u32, connector_id: u32 };
const Version = extern struct {
    major: c_int = 0,
    minor: c_int = 0,
    patch: c_int = 0,
    name_len: usize = 0,
    name: usize = 0,
    date_len: usize = 0,
    date: usize = 0,
    desc_len: usize = 0,
    desc: usize = 0,
};
const GetCap = extern struct { capability: u64, value: u64 = 0 };
const CreateLease = extern struct { object_ids: u64, object_count: u32, flags: u32, lessee_id: u32 = 0, fd: u32 = 0 };
const RevokeLease = extern struct { lessee_id: u32 };
const Event = extern struct { type: u32, length: u32 };

/// How many of the events in `bytes` say that the flip numbered `wanted` is done. Flips queued before
/// a VT switch or a mode change report late, and must not pass for the one queued since.
fn flipsDone(bytes: []const u8, wanted: u64) u32 {
    var done: u32 = 0;
    var off: usize = 0;
    while (off + 8 <= bytes.len) {
        const kind = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const length = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        if (length < 8 or off + length > bytes.len) break;
        // A flip event carries the user_data given with the flip right after its header.
        if (kind == DRM_EVENT_FLIP_COMPLETE and length >= 16 and std.mem.readInt(u64, bytes[off + 8 ..][0..8], .little) == wanted) done += 1;
        off += length;
    }
    return done;
}

const IOCTL_VERSION = iowr(0x00, Version);
const IOCTL_GET_CAP = iowr(0x0c, GetCap);
const IOCTL_SET_MASTER = ioc(IOC_NONE, 0x1e, 0);
const IOCTL_DROP_MASTER = ioc(IOC_NONE, 0x1f, 0);
const IOCTL_GETRESOURCES = iowr(0xA0, CardRes);
const IOCTL_GETCRTC = iowr(0xA1, Crtc);
const IOCTL_SETCRTC = iowr(0xA2, Crtc);
const IOCTL_GETENCODER = iowr(0xA6, GetEncoder);
const IOCTL_GETCONNECTOR = iowr(0xA7, GetConnector);
const IOCTL_RMFB = iowr(0xAF, c_uint);
const IOCTL_PAGE_FLIP = iowr(0xB0, PageFlip);
const IOCTL_CREATE_DUMB = iowr(0xB2, CreateDumb);
const IOCTL_MAP_DUMB = iowr(0xB3, MapDumb);
const IOCTL_DESTROY_DUMB = iowr(0xB4, DestroyDumb);
const IOCTL_ADDFB2 = iowr(0xB8, FbCmd2);
const IOCTL_SETPROPERTY = iowr(0xAB, SetConnectorProperty);
const IOCTL_GETPROPERTY = iowr(0xAA, Property);
const IOCTL_OBJ_GETPROPERTIES = iowr(0xB9, ObjProperties);
const IOCTL_CREATE_LEASE = iowr(0xC6, CreateLease);
const IOCTL_REVOKE_LEASE = iowr(0xC9, RevokeLease);

const DRM_CAP_DUMB_BUFFER = 1;
const DRM_MODE_CONNECTED = 1;
const DRM_MODE_OBJECT_CONNECTOR = 0xc0c0c0c0;
const DRM_MODE_SCALE_FULLSCREEN = 1;
const DRM_MODE_TYPE_PREFERRED = 1 << 3;
const DRM_MODE_FLAG_INTERLACE = 1 << 4;
const DRM_MODE_FLAG_DBLSCAN = 1 << 5;
const DRM_MODE_PAGE_FLIP_EVENT = 1;
const DRM_EVENT_FLIP_COMPLETE = 2;
const FOURCC_XRGB8888: u32 = 0x34325258; // 'X' 'R' '2' '4'

extern fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
extern fn munmap(addr: *anyopaque, len: usize) c_int;
const PROT_READ = 1;
const PROT_WRITE = 2;
const MAP_SHARED = 1;

/// ioctl that retries when interrupted.
fn call(fd: c_int, request: c_ulong, arg: anytype) bool {
    while (true) {
        const r = if (@typeInfo(@TypeOf(arg)) == .null) sys.ioctl(fd, request) else sys.ioctl(fd, request, arg);
        if (r == 0) return true;
        if (sys.errno() == sys.EINTR) continue;
        return false;
    }
}

// ---- the device ---------------------------------------------------------------

pub const Output = struct {
    connector_id: u32,
    crtc_id: u32,
    mode: ModeInfo,
    mm_width: u32,
    mm_height: u32,
    connector_type: u32 = 0,
    connector_type_id: u32 = 0,
    /// A built-in panel given a smaller mode than its own, to be stretched over all of it.
    stretched: bool = false,

    pub fn width(self: Output) u32 {
        return self.mode.hdisplay;
    }
    pub fn height(self: Output) u32 {
        return self.mode.vdisplay;
    }
};

pub const Buffer = @import("canvas.zig").Canvas;

/// More screens than this on one card are left alone.
pub const max_screens = 4;

pub const Screen = struct {
    out: Output,
    /// Where in the frame buffer this screen starts reading.
    x: u32 = 0,
    y: u32 = 0,
    /// False once its mode could not be set.
    live: bool = true,
};

/// The screens showing the console, mirrored: one picture in one frame buffer, which each screen
/// reads from where the picture comes out centred. The picture fits the smallest of them.
pub const Screens = struct {
    list: [max_screens]Screen = undefined,
    len: usize = 0,
    /// The picture's size, and where it is in the frame buffer.
    w: u32 = 0,
    h: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    fb_w: u32 = 0,
    fb_h: u32 = 0,
    /// How tall the picture is on the first screen, for choosing a font.
    mm_height: u32 = 0,

    pub fn width(self: *const Screens) u32 {
        return self.w;
    }
    pub fn height(self: *const Screens) u32 {
        return self.h;
    }

    pub fn slice(self: *Screens) []Screen {
        return self.list[0..self.len];
    }

    /// `outputs` is not empty, and no longer than `max_screens`.
    pub fn arrange(outputs: []const Output) Screens {
        var s: Screens = .{ .len = outputs.len, .w = outputs[0].width(), .h = outputs[0].height() };
        for (outputs) |o| {
            s.w = @min(s.w, o.width());
            s.h = @min(s.h, o.height());
            s.fb_w = @max(s.fb_w, o.width());
            s.fb_h = @max(s.fb_h, o.height());
        }
        s.x = (s.fb_w - s.w) / 2;
        s.y = (s.fb_h - s.h) / 2;
        for (outputs, 0..) |o, i| s.list[i] = .{ .out = o, .x = (s.fb_w - o.width()) / 2, .y = (s.fb_h - o.height()) / 2 };
        const first = outputs[0];
        s.mm_height = if (first.height() == 0) 0 else @intCast(@as(u64, first.mm_height) * s.h / first.height());
        return s;
    }

    /// The part of a frame buffer the picture is drawn in.
    pub fn picture(self: *const Screens, b: Buffer) Buffer {
        var p = b;
        p.width = self.w;
        p.height = self.h;
        p.pixels = @alignCast(b.pixels[@as(usize, self.y) * b.pitch + @as(usize, self.x) * 4 ..]);
        return p;
    }
};

pub const Device = struct {
    fd: c_int,
    master: bool = false,
    /// errno of the last failed mode set, for the log.
    last_errno: c_int = 0,
    /// The mode `probe` looks for first (the `mode` setting).
    want: ModeRequest = .{},
    /// Each screen is to have its own picture, so each keeps its own resolution.
    separate: bool = false,
    /// Set once a panel would not stretch: it keeps its own mode, with the picture centred.
    no_stretch: bool = false,
    /// The connector name asked for (`display` setting); empty means the first connected one.
    display: [24]u8 = undefined,
    display_len: u8 = 0,

    pub const Error = error{ NoDevice, NoDumbBuffers, NoOutput, ModeSetFailed, OutOfMemory, BufferFailed };

    /// Opens the /dev/dri/cardN that has the connected display named
    /// `display`, or else the first that has any connected display.
    pub fn openFirst(allocator: std.mem.Allocator, display: []const u8) Error!Device {
        var first: ?Device = null;
        var n: u32 = 0;
        while (n < 8) : (n += 1) {
            var pb: [32]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&pb, "/dev/dri/card{d}", .{n}, 0) catch continue;
            const fd = sys.open(path.ptr, sys.O_RDWR | sys.O_CLOEXEC);
            if (fd < 0) {
                if (sys.errno() != 2) log.warn("{s}: cannot open (errno {d})", .{ path, sys.errno() });
                continue;
            }
            var dev: Device = .{ .fd = fd };
            var cap: GetCap = .{ .capability = DRM_CAP_DUMB_BUFFER };
            if (!call(fd, IOCTL_GET_CAP, &cap) or cap.value == 0) {
                log.info("{s}: no dumb buffers, skipped", .{path});
                _ = sys.close(fd);
                continue;
            }
            dev.setMaster();
            dev.setDisplay(display);
            if (dev.probeNamed(allocator, dev.wantedDisplay())) |_| {
                log.info("{s}: in use", .{path});
                if (first) |old| _ = sys.close(old.fd);
                return dev;
            } else |_| {}
            // The named display is elsewhere, or nowhere.
            if (first == null) {
                if (dev.probeNamed(allocator, "")) |_| {
                    first = dev;
                    continue;
                } else |e| log.info("{s}: no usable output ({s})", .{ path, @errorName(e) });
            }
            // A render-only or empty GPU, or a card not needed.
            _ = sys.close(fd);
        }
        return first orelse error.NoDevice;
    }

    pub fn close(self: *Device) void {
        self.dropMaster();
        _ = sys.close(self.fd);
        self.fd = -1;
    }

    pub fn setMaster(self: *Device) void {
        self.master = call(self.fd, IOCTL_SET_MASTER, null);
        // Without it a mode set fails (EACCES or EBUSY) while another program, such as a compositor
        // that was not told to let go of the card, still holds it.
        if (!self.master) log.warn("cannot become the master of the display device (errno {d}); another program holds it", .{sys.errno()});
    }

    pub fn dropMaster(self: *Device) void {
        if (call(self.fd, IOCTL_DROP_MASTER, null)) self.master = false;
    }

    /// The connector to use, by its kernel name (`HDMI-A-1`); empty: the first connected one.
    pub fn setDisplay(self: *Device, name: []const u8) void {
        const n = @min(name.len, self.display.len);
        @memcpy(self.display[0..n], name[0..n]);
        self.display_len = @intCast(n);
    }

    fn wantedDisplay(self: *const Device) []const u8 {
        return self.display[0..self.display_len];
    }

    const Connector = struct {
        info: GetConnector,
        /// As allocated; only the first `mode_count` and `encoder_count`
        /// were filled in.
        modes: []ModeInfo,
        encoders: []u32,
        mode_count: usize,
        encoder_count: usize,

        fn deinit(self: Connector, allocator: std.mem.Allocator) void {
            allocator.free(self.modes);
            allocator.free(self.encoders);
        }
    };

    /// How often to start over when the lists grow between being counted and
    /// being read, as when a monitor is plugged in. The kernel fills a list
    /// only if there is room for all of it.
    const read_attempts = 4;

    /// GETCONNECTOR twice, the first time for the counts. The caller frees.
    fn readConnector(self: *Device, allocator: std.mem.Allocator, cid: u32) ?Connector {
        for (0..read_attempts) |_| {
            var c: GetConnector = .{ .connector_id = cid };
            if (!call(self.fd, IOCTL_GETCONNECTOR, &c)) return null;
            const modes = allocator.alloc(ModeInfo, c.count_modes) catch return null;
            const encs = allocator.alloc(u32, c.count_encoders) catch {
                allocator.free(modes);
                return null;
            };
            var c2: GetConnector = .{
                .connector_id = cid,
                .modes_ptr = @intFromPtr(modes.ptr),
                .encoders_ptr = @intFromPtr(encs.ptr),
                .count_modes = c.count_modes,
                .count_encoders = c.count_encoders,
            };
            const read = call(self.fd, IOCTL_GETCONNECTOR, &c2);
            if (read and c2.count_modes <= modes.len and c2.count_encoders <= encs.len)
                return .{ .info = c2, .modes = modes, .encoders = encs, .mode_count = c2.count_modes, .encoder_count = c2.count_encoders };
            allocator.free(modes);
            allocator.free(encs);
            if (!read) return null;
        }
        return null;
    }

    const Resources = struct {
        /// As allocated; only the first `connector_count` and `crtc_count`
        /// were filled in.
        connectors: []u32,
        crtcs: []u32,
        encoders: []u32,
        connector_count: usize,
        crtc_count: usize,

        fn deinit(self: Resources, allocator: std.mem.Allocator) void {
            allocator.free(self.connectors);
            allocator.free(self.crtcs);
            allocator.free(self.encoders);
        }
    };

    fn readResources(self: *Device, allocator: std.mem.Allocator) Error!Resources {
        for (0..read_attempts) |_| {
            var res: CardRes = .{};
            if (!call(self.fd, IOCTL_GETRESOURCES, &res)) return error.NoOutput;
            const connectors = try allocator.alloc(u32, res.count_connectors);
            errdefer allocator.free(connectors);
            const crtcs = try allocator.alloc(u32, res.count_crtcs);
            errdefer allocator.free(crtcs);
            const encoders = try allocator.alloc(u32, res.count_encoders);
            errdefer allocator.free(encoders);
            res = .{
                .connector_id_ptr = @intFromPtr(connectors.ptr),
                .crtc_id_ptr = @intFromPtr(crtcs.ptr),
                .encoder_id_ptr = @intFromPtr(encoders.ptr),
                .count_connectors = res.count_connectors,
                .count_crtcs = res.count_crtcs,
                .count_encoders = res.count_encoders,
            };
            if (!call(self.fd, IOCTL_GETRESOURCES, &res)) return error.NoOutput;
            if (res.count_connectors <= connectors.len and res.count_crtcs <= crtcs.len and res.count_encoders <= encoders.len)
                return .{
                    .connectors = connectors,
                    .crtcs = crtcs,
                    .encoders = encoders,
                    .connector_count = res.count_connectors,
                    .crtc_count = res.count_crtcs,
                };
            allocator.free(connectors);
            allocator.free(crtcs);
            allocator.free(encoders);
        }
        return error.NoOutput;
    }

    /// The screens to show the console on: the one the `display` setting names, or else every
    /// connected one. A name that matches nothing, a typo or an unplugged monitor, must not leave
    /// the console without a screen.
    pub fn probe(self: *Device, allocator: std.mem.Allocator) Error!Screens {
        const want = self.wantedDisplay();
        if (want.len > 0) {
            if (self.probeNamed(allocator, want)) |out| return .arrange(&.{out}) else |e| {
                if (e != error.NoOutput) return e;
                log.warn("no connected display is named {s} (see `dkconsole report` for the names); showing on every display", .{want});
            }
        }
        var found: [max_screens]Output = undefined;
        const n = try self.probeAll(allocator, &found);
        return .arrange(found[0..n]);
    }

    /// Every connected connector that can have a CRTC of its own.
    fn probeAll(self: *Device, allocator: std.mem.Allocator, found: *[max_screens]Output) Error!usize {
        const res = try self.readResources(allocator);
        defer res.deinit(allocator);

        // Screens of different sizes all take the smallest one's resolution, where they have it, so
        // that the picture fills them.
        var common: ModeRequest = self.want;
        // That mode's timings, for a panel that does not list it.
        var shared: ?ModeInfo = null;
        var connected: usize = 0;
        if (common.w == 0 and !self.separate) {
            var smallest: u32 = std.math.maxInt(u32);
            for (res.connectors[0..res.connector_count]) |cid| {
                const conn = self.readConnector(allocator, cid) orelse continue;
                defer conn.deinit(allocator);
                if (conn.info.connection != DRM_MODE_CONNECTED) continue;
                const m = pickMode(conn.modes[0..conn.mode_count]) orelse continue;
                const area = @as(u32, m.hdisplay) * m.vdisplay;
                if (area < smallest) {
                    smallest = area;
                    common = .{ .w = m.hdisplay, .h = m.vdisplay };
                }
            }
        }
        if (common.w != 0 and !self.separate) {
            for (res.connectors[0..res.connector_count]) |cid| {
                const conn = self.readConnector(allocator, cid) orelse continue;
                defer conn.deinit(allocator);
                if (conn.info.connection != DRM_MODE_CONNECTED) continue;
                connected += 1;
                if (shared == null) shared = findMode(conn.modes[0..conn.mode_count], common);
            }
        }

        var n: usize = 0;
        for (res.connectors[0..res.connector_count]) |cid| {
            if (n == max_screens) break;
            const conn = self.readConnector(allocator, cid) orelse continue;
            defer conn.deinit(allocator);
            const c = conn.info;
            if (c.connection != DRM_MODE_CONNECTED or conn.mode_count == 0) continue;
            const modes = conn.modes[0..conn.mode_count];
            const fill: ?ModeInfo = if (connected > 1 and !self.no_stretch and isPanel(c.connector_type)) stretchMode(modes, shared) else null;
            const mode = fill orelse findMode(modes, common) orelse pickModeFor(modes, self.want) orelse continue;
            var taken: [max_screens]u32 = undefined;
            for (found[0..n], 0..) |o, i| taken[i] = o.crtc_id;
            const crtc = self.pickCrtc(c.encoder_id, conn.encoders[0..conn.encoder_count], res.crtcs[0..res.crtc_count], taken[0..n]) orelse {
                var nb: [32]u8 = undefined;
                log.warn("{s}: the card has no CRTC left for this display", .{connectorName(&nb, c.connector_type, c.connector_type_id)});
                continue;
            };
            found[n] = .{ .connector_id = cid, .crtc_id = crtc, .mode = mode, .mm_width = c.mm_width, .mm_height = c.mm_height, .connector_type = c.connector_type, .connector_type_id = c.connector_type_id, .stretched = fill != null };
            n += 1;
        }
        return if (n == 0) error.NoOutput else n;
    }

    /// The first connected connector named `want_name`, or any when empty.
    fn probeNamed(self: *Device, allocator: std.mem.Allocator, want_name: []const u8) Error!Output {
        const res = try self.readResources(allocator);
        defer res.deinit(allocator);

        for (res.connectors[0..res.connector_count]) |cid| {
            const conn = self.readConnector(allocator, cid) orelse continue;
            defer conn.deinit(allocator);
            const c = conn.info;
            if (c.connection != DRM_MODE_CONNECTED or conn.mode_count == 0) continue;
            if (want_name.len > 0) {
                var nb: [32]u8 = undefined;
                if (!std.mem.eql(u8, connectorName(&nb, c.connector_type, c.connector_type_id), want_name)) continue;
            }
            const mode = pickModeFor(conn.modes[0..conn.mode_count], self.want) orelse continue;
            const crtc = self.pickCrtc(c.encoder_id, conn.encoders[0..conn.encoder_count], res.crtcs[0..res.crtc_count], &.{}) orelse continue;
            return .{ .connector_id = cid, .crtc_id = crtc, .mode = mode, .mm_width = c.mm_width, .mm_height = c.mm_height, .connector_type = c.connector_type, .connector_type_id = c.connector_type_id };
        }
        return error.NoOutput;
    }

    /// The kernel driver's name and version, `i915 1.6.0`.
    pub fn driver(self: *Device, buf: []u8) []const u8 {
        var name: [64]u8 = undefined;
        var v: Version = .{ .name_len = name.len, .name = @intFromPtr(&name) };
        if (!call(self.fd, IOCTL_VERSION, &v)) return "unknown";
        const n = @min(v.name_len, name.len);
        return std.fmt.bufPrint(buf, "{s} {d}.{d}.{d}", .{ name[0..n], v.major, v.minor, v.patch }) catch "unknown";
    }

    /// One line per connector and mode, for the log and `dkconsole report`.
    /// The connected displays' names (`modes` false) or the modes they offer, as WxH@R, without
    /// repeats. Reading needs no master, so it works while a console is using the card.
    pub fn listChoices(self: *Device, allocator: std.mem.Allocator, modes: bool, out: *std.ArrayList([]u8)) void {
        const res = self.readResources(allocator) catch return;
        defer res.deinit(allocator);
        for (res.connectors[0..res.connector_count]) |cid| {
            const conn = self.readConnector(allocator, cid) orelse continue;
            defer conn.deinit(allocator);
            if (conn.info.connection != DRM_MODE_CONNECTED) continue;
            if (!modes) {
                var nb: [32]u8 = undefined;
                const name = connectorName(&nb, conn.info.connector_type, conn.info.connector_type_id);
                addUnique(allocator, out, name);
                continue;
            }
            for (conn.modes[0..conn.mode_count]) |m| {
                if (m.flags & DRM_MODE_FLAG_INTERLACE != 0) continue;
                var mb: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&mb, "{d}x{d}@{d}", .{ m.hdisplay, m.vdisplay, m.vrefresh }) catch continue;
                addUnique(allocator, out, text);
            }
        }
    }

    fn addUnique(allocator: std.mem.Allocator, out: *std.ArrayList([]u8), text: []const u8) void {
        for (out.items) |t| if (std.mem.eql(u8, t, text)) return;
        const copy = allocator.dupe(u8, text) catch return;
        out.append(allocator, copy) catch allocator.free(copy);
    }

    pub fn describe(self: *Device, allocator: std.mem.Allocator, w: *std.Io.Writer) !void {
        var db: [96]u8 = undefined;
        try w.print("driver {s}\n", .{self.driver(&db)});
        const res = self.readResources(allocator) catch |e| return w.print("cannot read the display resources: {s}\n", .{@errorName(e)});
        defer res.deinit(allocator);
        try w.print("{d} connector(s), {d} crtc(s)\n", .{ res.connector_count, res.crtc_count });
        for (res.connectors[0..res.connector_count]) |cid| {
            const conn = self.readConnector(allocator, cid) orelse {
                try w.print("connector {d}: cannot be read\n", .{cid});
                continue;
            };
            defer conn.deinit(allocator);
            const c = conn.info;
            var nb: [32]u8 = undefined;
            const state = switch (c.connection) {
                1 => "connected",
                2 => "disconnected",
                else => "unknown",
            };
            try w.print("connector {d} {s}: {s}, {d}x{d} mm, {d} mode(s)\n", .{ cid, connectorName(&nb, c.connector_type, c.connector_type_id), state, c.mm_width, c.mm_height, conn.mode_count });
            if (c.connection != DRM_MODE_CONNECTED) continue;
            for (conn.modes[0..conn.mode_count]) |m| {
                try w.print("  mode {d}x{d}@{d}{s}{s}{s}\n", .{
                    m.hdisplay,                                                      m.vdisplay,                                                        m.vrefresh,
                    if (m.type & DRM_MODE_TYPE_PREFERRED != 0) " preferred" else "", if (m.flags & DRM_MODE_FLAG_INTERLACE != 0) " interlaced" else "", if (m.flags & DRM_MODE_FLAG_DBLSCAN != 0) " doublescan" else "",
                });
            }
        }
    }

    fn pickCrtc(self: *Device, current_encoder: u32, conn_encoders: []const u32, crtcs: []const u32, taken: []const u32) ?u32 {
        // The CRTC already driving the connector keeps it, so there is no flicker.
        if (current_encoder != 0) {
            var e: GetEncoder = .{ .encoder_id = current_encoder };
            if (call(self.fd, IOCTL_GETENCODER, &e) and e.crtc_id != 0 and std.mem.indexOfScalar(u32, taken, e.crtc_id) == null) return e.crtc_id;
        }
        for (conn_encoders) |eid| {
            var e: GetEncoder = .{ .encoder_id = eid };
            if (!call(self.fd, IOCTL_GETENCODER, &e)) continue;
            for (crtcs, 0..) |cid, i| {
                if (i < 32 and e.possible_crtcs & (@as(u32, 1) << @intCast(i)) != 0 and std.mem.indexOfScalar(u32, taken, cid) == null) return cid;
            }
        }
        return null;
    }

    /// A monitor lent to another process: `fd` drives its connector and CRTC and nothing else.
    pub const Lease = struct { fd: i32, id: u32 };

    pub fn lease(self: *Device, out: *const Output) ?Lease {
        const objects = [2]u32{ out.connector_id, out.crtc_id };
        var l: CreateLease = .{ .object_ids = @intFromPtr(&objects), .object_count = objects.len, .flags = sys.O_CLOEXEC };
        if (!call(self.fd, IOCTL_CREATE_LEASE, &l)) {
            log.warn("cannot lend connector {d} (errno {d})", .{ out.connector_id, sys.errno() });
            return null;
        }
        return .{ .fd = @intCast(l.fd), .id = l.lessee_id };
    }

    pub fn revoke(self: *Device, id: u32) void {
        // Fails when the borrower has already let go, which is as good.
        _ = call(self.fd, IOCTL_REVOKE_LEASE, &RevokeLease{ .lessee_id = id });
    }

    pub fn createBuffer(self: *Device, width: u32, height: u32) Error!Buffer {
        var cd: CreateDumb = .{ .width = width, .height = height, .bpp = 32 };
        if (!call(self.fd, IOCTL_CREATE_DUMB, &cd)) return error.BufferFailed;
        errdefer _ = call(self.fd, IOCTL_DESTROY_DUMB, &DestroyDumb{ .handle = cd.handle });

        var fb: FbCmd2 = .{ .width = width, .height = height, .pixel_format = FOURCC_XRGB8888 };
        fb.handles[0] = cd.handle;
        fb.pitches[0] = cd.pitch;
        if (!call(self.fd, IOCTL_ADDFB2, &fb)) return error.BufferFailed;
        errdefer {
            var id: c_uint = fb.fb_id;
            _ = call(self.fd, IOCTL_RMFB, &id);
        }

        var md: MapDumb = .{ .handle = cd.handle };
        if (!call(self.fd, IOCTL_MAP_DUMB, &md)) return error.BufferFailed;
        const p = mmap(null, @intCast(cd.size), PROT_READ | PROT_WRITE, MAP_SHARED, self.fd, @intCast(md.offset));
        if (p == null or @intFromPtr(p) == std.math.maxInt(usize)) return error.BufferFailed;
        const bytes: [*]align(4096) u8 = @ptrCast(@alignCast(p.?));
        @memset(bytes[0..@intCast(cd.size)], 0);
        return .{
            .handle = cd.handle,
            .fb_id = fb.fb_id,
            .pitch = cd.pitch,
            .size = @intCast(cd.size),
            .width = width,
            .height = height,
            .pixels = bytes[0..@intCast(cd.size)],
        };
    }

    pub fn destroyBuffer(self: *Device, b: *Buffer) void {
        _ = munmap(@ptrCast(@alignCast(b.pixels.ptr)), b.size);
        var id: c_uint = b.fb_id;
        _ = call(self.fd, IOCTL_RMFB, &id);
        _ = call(self.fd, IOCTL_DESTROY_DUMB, &DestroyDumb{ .handle = b.handle });
    }

    /// The id of the connector's property of this name, if the driver offers it.
    fn connectorProperty(self: *Device, connector_id: u32, name: []const u8) ?u32 {
        var ids: [64]u32 = undefined;
        var values: [64]u64 = undefined;
        var list: ObjProperties = .{ .props_ptr = @intFromPtr(&ids), .values_ptr = @intFromPtr(&values), .count = ids.len, .obj_id = connector_id, .obj_type = DRM_MODE_OBJECT_CONNECTOR };
        if (!call(self.fd, IOCTL_OBJ_GETPROPERTIES, &list) or list.count > ids.len) return null;
        for (ids[0..list.count]) |id| {
            var property: Property = .{ .prop_id = id };
            if (!call(self.fd, IOCTL_GETPROPERTY, &property)) continue;
            if (std.mem.eql(u8, std.mem.sliceTo(&property.name, 0), name)) return id;
        }
        return null;
    }

    /// Has a panel scale a smaller mode over the whole of itself; drivers otherwise tend to keep
    /// its shape and leave bars. Not every driver offers the choice.
    fn fillPanel(self: *Device, connector_id: u32) void {
        const id = self.connectorProperty(connector_id, "scaling mode") orelse return;
        var set: SetConnectorProperty = .{ .value = DRM_MODE_SCALE_FULLSCREEN, .prop_id = id, .connector_id = connector_id };
        if (!call(self.fd, IOCTL_SETPROPERTY, &set)) log.info("the panel keeps its shape when scaling (errno {d})", .{sys.errno()});
    }

    /// Switches the monitor on a connector off (it sleeps) or back on.
    pub fn setPower(self: *Device, connector_id: u32, on: bool) bool {
        const id = self.connectorProperty(connector_id, "DPMS") orelse return false;
        var set: SetConnectorProperty = .{ .value = if (on) 0 else 3, .prop_id = id, .connector_id = connector_id };
        if (call(self.fd, IOCTL_SETPROPERTY, &set)) return true;
        self.last_errno = sys.errno();
        return false;
    }

    /// Show `fb` on the screen with a full mode set.
    pub fn setMode(self: *Device, screen: *const Screen, b: *const Buffer) Error!void {
        const out = &screen.out;
        var conn = out.connector_id;
        if (out.stretched) self.fillPanel(conn);
        var crtc: Crtc = .{
            .set_connectors_ptr = @intFromPtr(&conn),
            .count_connectors = 1,
            .crtc_id = out.crtc_id,
            .fb_id = b.fb_id,
            .x = screen.x,
            .y = screen.y,
            .mode_valid = 1,
            .mode = out.mode,
        };
        if (!call(self.fd, IOCTL_SETCRTC, &crtc)) {
            self.last_errno = sys.errno();
            return error.ModeSetFailed;
        }
    }

    /// Queue a flip to `b`; completion arrives as an event on the fd, carrying `number`.
    pub fn flip(self: *Device, out: *const Output, b: *const Buffer, number: u64) bool {
        return call(self.fd, IOCTL_PAGE_FLIP, &PageFlip{ .crtc_id = out.crtc_id, .fb_id = b.fb_id, .flags = DRM_MODE_PAGE_FLIP_EVENT, .user_data = number });
    }

    /// Read the pending events. Returns how many say that flip `wanted` completed.
    pub fn readEvents(self: *Device, wanted: u64) u32 {
        var buf: [1024]u8 align(8) = undefined;
        const n = sys.read(self.fd, &buf, buf.len);
        if (n <= 0) return 0;
        return flipsDone(buf[0..@intCast(n)], wanted);
    }
};

const connector_names = [_][]const u8{ "Unknown", "VGA", "DVI-I", "DVI-D", "DVI-A", "Composite", "SVIDEO", "LVDS", "Component", "9PinDIN", "DP", "HDMI-A", "HDMI-B", "TV", "eDP", "Virtual", "DSI", "DPI", "Writeback", "SPI", "USB" };

/// The kernel's name for a connector, `HDMI-A-1` (what /sys/class/drm shows after `cardN-`).
pub fn connectorName(buf: []u8, connector_type: u32, type_id: u32) []const u8 {
    const base = if (connector_type < connector_names.len) connector_names[connector_type] else "Unknown";
    return std.fmt.bufPrint(buf, "{s}-{d}", .{ base, type_id }) catch base;
}

/// A mode the administrator asked for: `1920x1080` or `1920x1080@60`.
/// Zero fields mean "any".
pub const ModeRequest = @import("modes.zig").ModeRequest;

/// The requested mode if the display has it, else the preferred mode, else
/// the largest progressive one.
pub fn pickModeFor(modes: []const ModeInfo, want: ModeRequest) ?ModeInfo {
    if (want.w != 0) {
        if (findMode(modes, want)) |m| return m;
        log.warn("display has no {d}x{d} (refresh {d}, 0 = any) mode; using the default one", .{ want.w, want.h, want.hz });
    }
    return pickMode(modes);
}

/// LVDS, eDP and DSI: screens built into the machine, whose driver can scale.
fn isPanel(connector_type: u32) bool {
    return connector_type == 7 or connector_type == 14 or connector_type == 16;
}

/// `shared`, if a panel with these modes can be stretched over with it: smaller than its own mode
/// in one direction and larger in neither.
fn stretchMode(modes: []const ModeInfo, shared: ?ModeInfo) ?ModeInfo {
    var m = shared orelse return null;
    const own = pickMode(modes) orelse return null;
    if (m.hdisplay > own.hdisplay or m.vdisplay > own.vdisplay) return null;
    if (m.hdisplay == own.hdisplay and m.vdisplay == own.vdisplay) return null;
    // It is not one of this panel's preferred modes.
    m.type &= ~@as(u32, DRM_MODE_TYPE_PREFERRED);
    return m;
}

/// The progressive mode asked for, if there is one.
fn findMode(modes: []const ModeInfo, want: ModeRequest) ?ModeInfo {
    for (modes) |m| {
        if (m.flags & (DRM_MODE_FLAG_INTERLACE | DRM_MODE_FLAG_DBLSCAN) != 0) continue;
        if (m.hdisplay == want.w and m.vdisplay == want.h and (want.hz == 0 or m.vrefresh == want.hz)) return m;
    }
    return null;
}

/// The preferred mode, else the largest progressive one.
pub fn pickMode(modes: []const ModeInfo) ?ModeInfo {
    var best: ?ModeInfo = null;
    for (modes) |m| {
        if (m.flags & (DRM_MODE_FLAG_INTERLACE | DRM_MODE_FLAG_DBLSCAN) != 0) continue;
        if (m.type & DRM_MODE_TYPE_PREFERRED != 0) return m;
        if (best == null or @as(u32, m.hdisplay) * m.vdisplay > @as(u32, best.?.hdisplay) * best.?.vdisplay) best = m;
    }
    return best orelse if (modes.len > 0) modes[0] else null;
}

/// Pick the built-in font height (16, 24, 32 or 64) for a screen (SPEC.md 5.11,
/// *Fonts*): about the same physical size everywhere, at least 24 so that it can
/// be read comfortably, and never so large that fewer than 80x24 cells fit.
pub fn chooseFontHeight(width_px: u32, height_px: u32, mm_height: u32) u32 {
    const sizes = [_]u32{ 64, 32, 24, 16 };
    var want: u32 = 16;
    if (mm_height > 600 and mm_height <= 2000) {
        // A television or projector: read from across a room, so go by resolution.
        want = if (height_px >= 4000) 64 else if (height_px >= 2000) 32 else if (height_px >= 1000) 24 else 16;
    } else if (mm_height >= 50 and mm_height <= 2000) {
        // Aim for a cell about 4.7 mm tall, within a quarter of a step.
        const px_per_mm = @as(f32, @floatFromInt(height_px)) / @as(f32, @floatFromInt(mm_height));
        const target = px_per_mm * 4.7;
        want = 16;
        for (sizes) |s| {
            if (@as(f32, @floatFromInt(s)) <= target * 1.15) {
                want = s;
                break;
            }
        }
    } else {
        // Unknown size (virtual machines, simpledrm): go by resolution.
        want = if (height_px >= 4000) 64 else if (height_px >= 2000) 32 else if (height_px >= 1300) 24 else 16;
    }
    // 16 is hard to read on today's monitors and televisions.
    want = @max(want, 24);
    // Keep at least 80x24 cells: the cell is half as wide as it is tall.
    for (sizes) |s| {
        if (s > want) continue;
        if (width_px / (s / 2) >= 80 and height_px / s >= 24) return s;
    }
    return 16;
}

const testing = std.testing;

test "ioctl numbers match the kernel headers" {
    // Values computed from drm.h: DRM_IOWR(0xA0, struct drm_mode_card_res) etc.
    try testing.expectEqual(@as(c_ulong, 0xC04064A0), IOCTL_GETRESOURCES);
    try testing.expectEqual(@as(c_ulong, 0xC05064A7), IOCTL_GETCONNECTOR);
    try testing.expectEqual(@as(c_ulong, 0xC01864C6), IOCTL_CREATE_LEASE);
    try testing.expectEqual(@as(c_ulong, 0xC00464C9), IOCTL_REVOKE_LEASE);
    try testing.expectEqual(@as(c_ulong, 0xC02064B2), IOCTL_CREATE_DUMB);
    try testing.expectEqual(@as(c_ulong, 0x0000641E), IOCTL_SET_MASTER);
    try testing.expectEqual(@as(c_ulong, 0xC01864B0), IOCTL_PAGE_FLIP);
}

test "structure sizes match the kernel" {
    try testing.expectEqual(@as(usize, 68), @sizeOf(ModeInfo));
    try testing.expectEqual(@as(usize, 104), @sizeOf(Crtc));
    try testing.expectEqual(@as(usize, 80), @sizeOf(GetConnector));
    try testing.expectEqual(@as(usize, 64), @sizeOf(CardRes));
    try testing.expectEqual(@as(usize, 104), @sizeOf(FbCmd2));
}

test "font height follows physical size and keeps 80x24" {
    // 24-inch 1080p: about 3.6 px/mm -> 17 px target, raised to the minimum of 24.
    try testing.expectEqual(@as(u32, 24), chooseFontHeight(1920, 1080, 300));
    // 27-inch 4K monitor: about 6.4 px/mm -> 30 px target -> 32.
    try testing.expectEqual(@as(u32, 32), chooseFontHeight(3840, 2160, 336));
    // 14-inch 4K laptop: 12 px/mm -> 56 px target -> 64 (32 would be a 2.7 mm cell).
    try testing.expectEqual(@as(u32, 64), chooseFontHeight(3840, 2160, 180));
    // Unknown size, 1366x768.
    try testing.expectEqual(@as(u32, 24), chooseFontHeight(1366, 768, 0));
    // 640x480 can only hold 16 and still have 80 columns (640 / 8).
    try testing.expectEqual(@as(u32, 16), chooseFontHeight(640, 480, 0));
    // A 72-inch television at 1080p: 24, so the text can be read from the sofa.
    try testing.expectEqual(@as(u32, 24), chooseFontHeight(1920, 1080, 900));
    try testing.expectEqual(@as(u32, 16), chooseFontHeight(800, 480, 100));
}

test "preferred mode wins, interlaced is skipped" {
    var a = std.mem.zeroes(ModeInfo);
    a.hdisplay = 1920;
    a.vdisplay = 1080;
    var b = a;
    b.hdisplay = 1024;
    b.vdisplay = 768;
    b.type = DRM_MODE_TYPE_PREFERRED;
    var c = a;
    c.hdisplay = 3840;
    c.vdisplay = 2160;
    c.flags = DRM_MODE_FLAG_INTERLACE;
    try testing.expectEqual(@as(u16, 1024), pickMode(&.{ a, c, b }).?.hdisplay);
    try testing.expectEqual(@as(u16, 1920), pickMode(&.{ a, c }).?.hdisplay);
}

test "requested mode wins when present, else the default" {
    var a = std.mem.zeroes(ModeInfo);
    a.hdisplay = 1920;
    a.vdisplay = 1080;
    a.vrefresh = 60;
    var b = a;
    b.hdisplay = 1024;
    b.vdisplay = 768;
    b.type = DRM_MODE_TYPE_PREFERRED;
    var c = a;
    c.vrefresh = 30;
    try testing.expectEqual(@as(u16, 1920), pickModeFor(&.{ b, a }, .{ .w = 1920, .h = 1080 }).?.hdisplay);
    try testing.expectEqual(@as(u32, 30), pickModeFor(&.{ a, c, b }, .{ .w = 1920, .h = 1080, .hz = 30 }).?.vrefresh);
    try testing.expectEqual(@as(u16, 1024), pickModeFor(&.{ a, b }, .{ .w = 800, .h = 600 }).?.hdisplay);
    try testing.expectEqual(@as(u16, 1024), pickModeFor(&.{ a, b }, .{}).?.hdisplay);
}

test "mode request parsing" {
    try testing.expectEqual(ModeRequest{ .w = 1920, .h = 1080, .hz = 0 }, ModeRequest.parse("1920x1080").?);
    try testing.expectEqual(ModeRequest{ .w = 1280, .h = 720, .hz = 60 }, ModeRequest.parse("1280x720@60").?);
    try testing.expectEqual(ModeRequest{}, ModeRequest.parse("").?);
    try testing.expect(ModeRequest.parse("big") == null);
    try testing.expect(ModeRequest.parse("1920x") == null);
    try testing.expect(ModeRequest.parse("0x0") == null);
    try testing.expect(ModeRequest.parse("@60x1x2") == null);
}

test "connector names follow the kernel's" {
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("HDMI-A-1", connectorName(&b, 11, 1));
    try testing.expectEqualStrings("eDP-1", connectorName(&b, 14, 1));
    try testing.expectEqualStrings("DP-3", connectorName(&b, 10, 3));
    try testing.expectEqualStrings("Unknown-2", connectorName(&b, 99, 2));
}

test "only the flip asked about counts as done" {
    var bytes: [64]u8 = @splat(0);
    for ([_]u64{ 6, 7 }, 0..) |number, i| {
        const at = i * 32;
        std.mem.writeInt(u32, bytes[at..][0..4], DRM_EVENT_FLIP_COMPLETE, .little);
        std.mem.writeInt(u32, bytes[at + 4 ..][0..4], 32, .little);
        std.mem.writeInt(u64, bytes[at + 8 ..][0..8], number, .little);
    }
    try std.testing.expectEqual(@as(u32, 1), flipsDone(&bytes, 7));
    try std.testing.expectEqual(@as(u32, 0), flipsDone(bytes[0..32], 7));
}

fn testOutput(w: u16, h: u16, mm_height: u32) Output {
    var mode = std.mem.zeroes(ModeInfo);
    mode.hdisplay = w;
    mode.vdisplay = h;
    return .{ .connector_id = 0, .crtc_id = 0, .mode = mode, .mm_width = 0, .mm_height = mm_height };
}

test "a panel is stretched only over a mode it can hold" {
    var native = testOutput(2560, 1600, 0).mode;
    native.type = DRM_MODE_TYPE_PREFERRED;
    const tv = testOutput(1920, 1080, 0).mode;
    const modes = [_]ModeInfo{native};
    try testing.expectEqual(@as(u16, 1920), stretchMode(&modes, tv).?.hdisplay);
    try testing.expect(stretchMode(&modes, native) == null);
    try testing.expect(stretchMode(&modes, testOutput(3840, 1080, 0).mode) == null);
    try testing.expect(stretchMode(&modes, null) == null);
    try testing.expect(isPanel(14) and !isPanel(11));
}

test "mirrored screens show the whole picture, centred, whatever their sizes" {
    const sets = [_][]const Output{
        &.{testOutput(1920, 1080, 300)},
        &.{ testOutput(1920, 1080, 300), testOutput(1920, 1080, 300) },
        &.{ testOutput(1366, 768, 200), testOutput(1920, 1080, 300) },
        // Neither holds the other: wider against taller.
        &.{ testOutput(1920, 1080, 300), testOutput(1280, 1024, 300), testOutput(1025, 767, 0) },
    };
    for (sets) |outputs| {
        var s: Screens = .arrange(outputs);
        for (s.slice()) |screen| {
            // What the screen reads is inside the frame buffer, and the picture inside that.
            try testing.expect(screen.x + screen.out.width() <= s.fb_w and screen.y + screen.out.height() <= s.fb_h);
            try testing.expect(s.x >= screen.x and s.x + s.w <= screen.x + screen.out.width());
            try testing.expect(s.y >= screen.y and s.y + s.h <= screen.y + screen.out.height());
        }
    }
    const two: Screens = .arrange(sets[2]);
    try testing.expectEqual(@as(u32, 1366), two.width());
    try testing.expectEqual(@as(u32, 768), two.height());
    try testing.expectEqual(@as(u32, 277), two.x);
    try testing.expectEqual(@as(u32, 200), two.mm_height);
    const one: Screens = .arrange(sets[0]);
    try testing.expectEqual(@as(u32, 0), one.x + one.y + one.list[0].x + one.list[0].y);
    try testing.expectEqual(@as(u32, 300), one.mm_height);
}

test "the picture is drawn in the middle of the frame buffer" {
    var memory: [8 * 4 * 6]u8 align(4) = @splat(0);
    const s: Screens = .arrange(&.{ testOutput(8, 6, 0), testOutput(4, 2, 0) });
    const p = s.picture(.{ .pitch = 8 * 4, .width = 8, .height = 6, .pixels = &memory });
    p.row(0)[0] = 0xff;
    p.row(1)[3] = 0xff00;
    try testing.expectEqual(@as(u8, 0xff), memory[2 * 32 + 2 * 4]);
    try testing.expectEqual(@as(u8, 0xff), memory[3 * 32 + 5 * 4 + 1]);
}
