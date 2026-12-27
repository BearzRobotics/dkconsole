// SPDX-License-Identifier: GPL-2.0-or-later
//! The battery and the network for the status bar, read from sysfs and procfs. Nothing is run and
//! nothing is sent: "online" means a link is up, not that anything beyond it answers.

const std = @import("std");
const sys = @import("sys.zig");

pub const Battery = struct {
    percent: u8,
    /// On mains: charging, full, or held at a charge limit.
    plugged: bool,

    /// 0 is fine, 1 is low, 2 is nearly empty.
    pub fn level(self: Battery) u8 {
        if (self.plugged) return 0;
        return if (self.percent <= 5) 2 else if (self.percent <= 15) 1 else 0;
    }
};

pub const Net = struct {
    /// Whether there is any network hardware at all.
    present: bool = false,
    wired: bool = false,
    wifi: bool = false,
    /// 1 to 4; 0 where the kernel does not say.
    signal: u8 = 0,
};

const Roots = struct {
    power: []const u8 = "/sys/class/power_supply",
    net: []const u8 = "/sys/class/net",
    wireless: []const u8 = "/proc/net/wireless",
};

/// A bar is drawn far more often than any of this changes.
const keep_ms = 10_000;
var read_at: ?i64 = null;
var kept_battery: ?Battery = null;
var kept_net: Net = .{};

fn refresh() void {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    const now = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    if (read_at) |at| if (now - at < keep_ms) return;
    read_at = now;
    kept_battery = readBattery(.{});
    kept_net = readNet(.{});
}

/// Null on a machine with no battery.
pub fn battery() ?Battery {
    refresh();
    return kept_battery;
}

pub fn net() Net {
    refresh();
    return kept_net;
}

/// `bat 87%`, `bat 87%+` on mains, `bat 12% LOW`; empty with no battery.
pub fn batteryText(out: []u8, b: ?Battery) []const u8 {
    const at = b orelse return "";
    const mark = if (at.plugged) "+" else if (at.level() > 0) " LOW" else "";
    return std.fmt.bufPrint(out, "bat {d}%{s}", .{ at.percent, mark }) catch "";
}

/// `eth`, `wifi ▂▄▆`, `offline`; empty with no network hardware.
pub fn netText(out: []u8, n: Net) []const u8 {
    if (!n.present) return "";
    if (n.wired) return "eth";
    if (!n.wifi) return "offline";
    const bars = [_][]const u8{ "", " ▂", " ▂▄", " ▂▄▆", " ▂▄▆█" };
    return std.fmt.bufPrint(out, "wifi{s}", .{bars[@min(n.signal, 4)]}) catch "wifi";
}

/// The first line or so of `dir/name/file`, trimmed.
fn attribute(buf: []u8, dir: []const u8, name: []const u8, file: []const u8) ?[]const u8 {
    var path: [512]u8 = undefined;
    const full = std.fmt.bufPrint(&path, "{s}/{s}/{s}", .{ dir, name, file }) catch return null;
    var fixed: std.heap.FixedBufferAllocator = .init(buf);
    const text = sys.readFile(fixed.allocator(), full, buf.len / 4) catch return null;
    return std.mem.trim(u8, text, " \t\r\n");
}

fn is(buf: []u8, dir: []const u8, name: []const u8, file: []const u8, want: []const u8) bool {
    return std.mem.eql(u8, attribute(buf, dir, name, file) orelse return false, want);
}

fn has(dir: []const u8, name: []const u8, file: []const u8) bool {
    var path: [512]u8 = undefined;
    return sys.exists(std.fmt.bufPrint(&path, "{s}/{s}/{s}", .{ dir, name, file }) catch return false);
}

const Entries = struct {
    dir: *std.c.DIR,

    fn open(path: []const u8) ?Entries {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const z = sys.pathZ(&buf, path) orelse return null;
        return .{ .dir = std.c.opendir(z.ptr) orelse return null };
    }

    fn next(self: Entries) ?[]const u8 {
        while (std.c.readdir(self.dir)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
            if (name.len > 0 and name[0] != '.') return name;
        }
        return null;
    }

    fn close(self: Entries) void {
        _ = std.c.closedir(self.dir);
    }
};

/// Every battery of the machine's own, averaged. A mouse's or a headset's is not one.
fn readBattery(roots: Roots) ?Battery {
    const entries = Entries.open(roots.power) orelse return null;
    defer entries.close();
    var total: u32 = 0;
    var count: u32 = 0;
    var discharging = false;
    var buf: [256]u8 = undefined;
    while (entries.next()) |name| {
        if (!is(&buf, roots.power, name, "type", "Battery")) continue;
        if (is(&buf, roots.power, name, "scope", "Device")) continue;
        const text = attribute(&buf, roots.power, name, "capacity") orelse continue;
        const percent = std.fmt.parseInt(u32, text, 10) catch continue;
        total += @min(percent, 100);
        count += 1;
        discharging = discharging or is(&buf, roots.power, name, "status", "Discharging");
    }
    if (count == 0) return null;
    return .{ .percent = @intCast(total / count), .plugged = !discharging };
}

/// Hardware interfaces only: loopback, bridges and tunnels have no `device`.
fn readNet(roots: Roots) Net {
    var n: Net = .{};
    const entries = Entries.open(roots.net) orelse return n;
    defer entries.close();
    var buf: [256]u8 = undefined;
    while (entries.next()) |name| {
        if (!has(roots.net, name, "device")) continue;
        n.present = true;
        const up = is(&buf, roots.net, name, "operstate", "up") or
            (is(&buf, roots.net, name, "operstate", "unknown") and is(&buf, roots.net, name, "carrier", "1"));
        if (!up) continue;
        if (has(roots.net, name, "wireless") or has(roots.net, name, "phy80211")) {
            n.wifi = true;
            n.signal = @max(n.signal, signalOf(roots.wireless, name));
        } else n.wired = true;
    }
    return n;
}

/// `/proc/net/wireless` gives the link's quality out of 70.
fn signalOf(path: []const u8, name: []const u8) u8 {
    var buf: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const text = sys.readFile(fixed.allocator(), path, buf.len / 4) catch return 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if (first.len != name.len + 1 or !std.mem.startsWith(u8, first, name) or first[name.len] != ':') continue;
        _ = words.next() orelse return 0;
        const quality = std.mem.trimEnd(u8, words.next() orelse return 0, ".");
        const q = std.fmt.parseInt(u32, quality, 10) catch return 0;
        return @intCast(std.math.clamp((q * 4 + 69) / 70, 1, 4));
    }
    return 0;
}

const testing = std.testing;

test "batteries and interfaces are read from a tree like sysfs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const files = [_][2][]const u8{
        .{ "power/AC/type", "Mains\n" },
        .{ "power/BAT0/type", "Battery\n" },
        .{ "power/BAT0/capacity", "10\n" },
        .{ "power/BAT0/status", "Discharging\n" },
        .{ "power/BAT1/type", "Battery\n" },
        .{ "power/BAT1/capacity", "20\n" },
        .{ "power/BAT1/status", "Unknown\n" },
        .{ "power/mouse/type", "Battery\n" },
        .{ "power/mouse/scope", "Device\n" },
        .{ "power/mouse/capacity", "90\n" },
        .{ "net/lo/operstate", "unknown\n" },
        .{ "net/docker0/operstate", "up\n" },
        .{ "net/enp1s0/device/x", "" },
        .{ "net/enp1s0/operstate", "down\n" },
        .{ "net/wlan0/device/x", "" },
        .{ "net/wlan0/wireless/x", "" },
        .{ "net/wlan0/operstate", "up\n" },
        .{ "wireless", "Inter-| sta\n face | tus\n wlan0: 0000   40.  -70.  -256\n" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    var c: [128]u8 = undefined;
    const roots: Roots = .{
        .power = try std.fmt.bufPrint(&a, ".zig-cache/tmp/{s}/power", .{tmp.sub_path}),
        .net = try std.fmt.bufPrint(&b, ".zig-cache/tmp/{s}/net", .{tmp.sub_path}),
        .wireless = try std.fmt.bufPrint(&c, ".zig-cache/tmp/{s}/wireless", .{tmp.sub_path}),
    };
    var out: [32]u8 = undefined;
    const at = readBattery(roots).?;
    try testing.expectEqual(@as(u8, 15), at.percent);
    try testing.expectEqualStrings("bat 15% LOW", batteryText(&out, at));
    try testing.expectEqualStrings("wifi ▂▄▆", netText(&out, readNet(roots)));
}

test "what the bar says" {
    var out: [32]u8 = undefined;
    try testing.expectEqualStrings("", batteryText(&out, null));
    try testing.expectEqualStrings("bat 4%+", batteryText(&out, .{ .percent = 4, .plugged = true }));
    try testing.expectEqual(@as(u8, 2), (Battery{ .percent = 4, .plugged = false }).level());
    try testing.expectEqualStrings("", netText(&out, .{}));
    try testing.expectEqualStrings("offline", netText(&out, .{ .present = true }));
    try testing.expectEqualStrings("eth", netText(&out, .{ .present = true, .wired = true, .wifi = true }));
    try testing.expectEqualStrings("wifi", netText(&out, .{ .present = true, .wifi = true }));
}
