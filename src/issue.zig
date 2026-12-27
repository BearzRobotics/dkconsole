// SPDX-License-Identifier: GPL-2.0-or-later
//! `/etc/issue` with agetty's backslash escapes (SPEC.md 5.11, *Process
//! model*). The console prints this before it starts `login`.

const std = @import("std");
const builtin = @import("builtin");

/// What the escapes stand for. `System.read` fills it from the running system;
/// tests build it by hand.
pub const System = struct {
    sysname: []const u8 = "Linux",
    nodename: []const u8 = "localhost",
    release: []const u8 = "",
    version: []const u8 = "",
    machine: []const u8 = "",
    /// The line, `tty1` style, without `/dev/`.
    line: []const u8 = "tty1",
    /// `\d` and `\t`, already formatted by the caller.
    date: []const u8 = "",
    time: []const u8 = "",
    users: u32 = 0,
    /// NIS domain name, for `\o` and `\O`.
    domain: []const u8 = "",
    /// The text of /etc/os-release, for `\S` and `\S{VAR}`.
    os_release: []const u8 = "",
    /// Looks up the address for `\4` (family 4) and `\6` (family 6), on the
    /// named interface or on any when `iface` is empty. Returns "" if none.
    addr_fn: ?*const fn (family: u8, iface: []const u8, buf: []u8) []const u8 = null,
};

const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*const extern struct { family: u16, port: u16, data: [24]u8 },
};
extern fn getifaddrs(out: *?*IfAddrs) c_int;
extern fn freeifaddrs(list: ?*IfAddrs) void;

const IFF_LOOPBACK = 0x8;

/// Format an IPv6 address with the longest run of zero groups as `::`.
pub fn formatIp6(buf: []u8, a: [16]u8) []const u8 {
    var g: [8]u16 = undefined;
    for (0..8) |i| g[i] = std.mem.readInt(u16, a[i * 2 ..][0..2], .big);
    var best_start: usize = 8;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (g[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and g[j] == 0) j += 1;
        if (j - i > best_len and j - i >= 2) {
            best_start = i;
            best_len = j - i;
        }
        i = j;
    }
    var w: std.Io.Writer = .fixed(buf);
    i = 0;
    while (i < 8) {
        if (i == best_start) {
            w.writeAll("::") catch {};
            i += best_len;
            continue;
        }
        if (i > 0 and i != best_start + best_len) w.writeByte(':') catch {};
        w.print("{x}", .{g[i]}) catch {};
        i += 1;
    }
    return w.buffered();
}

/// The first usable address of `family` (4 or 6) on `iface` (empty: any),
/// skipping loopback and, for IPv6, link-local addresses.
pub fn systemAddress(family: u8, iface: []const u8, buf: []u8) []const u8 {
    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) != 0) return "";
    defer freeifaddrs(list);
    var it = list;
    while (it) |ifa| : (it = ifa.next) {
        const a = ifa.addr orelse continue;
        if (ifa.flags & IFF_LOOPBACK != 0) continue;
        if (iface.len > 0 and !std.mem.eql(u8, std.mem.span(ifa.name), iface)) continue;
        if (family == 4 and a.family == 2) {
            return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ a.data[0], a.data[1], a.data[2], a.data[3] }) catch "";
        }
        if (family == 6 and a.family == 10) {
            const ip: [16]u8 = a.data[4..20].*;
            if (ip[0] == 0xfe and ip[1] & 0xc0 == 0x80) continue; // fe80::/10
            return formatIp6(buf, ip);
        }
    }
    return "";
}

/// The value of `name` in os-release text (`NAME=value`, optionally quoted),
/// or null.
pub fn osReleaseValue(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len <= name.len or line[name.len] != '=' or !std.mem.startsWith(u8, line, name)) continue;
        var v = line[name.len + 1 ..];
        if (v.len >= 2 and (v[0] == '"' or v[0] == '\'') and v[v.len - 1] == v[0]) v = v[1 .. v.len - 1];
        return v;
    }
    return null;
}

extern fn time(t: ?*i64) i64;
extern fn localtime_r(t: *const i64, tm: *anyopaque) ?*anyopaque;
extern fn strftime(buf: [*]u8, max: usize, fmt: [*:0]const u8, tm: *const anyopaque) usize;

/// Local date and time as agetty prints them (`Fri Nov 13 2026`, `14:05:09`).
pub const Clock = struct {
    date_buf: [48]u8 = undefined,
    time_buf: [16]u8 = undefined,
    date: []const u8 = "",
    time: []const u8 = "",

    pub fn now(self: *Clock) void {
        var t: i64 = time(null);
        var tm: [64]u8 align(8) = undefined; // glibc's struct tm is 56 bytes
        if (localtime_r(&t, &tm) == null) return;
        self.date = self.date_buf[0..strftime(&self.date_buf, self.date_buf.len, "%a %b %e %Y", &tm)];
        self.time = self.time_buf[0..strftime(&self.time_buf, self.time_buf.len, "%H:%M:%S", &tm)];
    }
};

/// Logged-in users: USER_PROCESS records in utmp. Every Linux ABI uses
/// 384-byte records with the type in the first two bytes.
pub fn countUsers(utmp: []const u8) u32 {
    const rec = 384;
    var n: u32 = 0;
    var i: usize = 0;
    while (i + rec <= utmp.len) : (i += rec) {
        if (std.mem.readInt(u16, utmp[i..][0..2], builtin.cpu.arch.endian()) == 7) n += 1;
    }
    return n;
}

const Utsname = extern struct {
    sysname: [65]u8,
    nodename: [65]u8,
    release: [65]u8,
    version: [65]u8,
    machine: [65]u8,
    domainname: [65]u8,
};
extern fn uname(buf: *Utsname) c_int;

/// Backing storage for the slices in a `System` made by `read`.
pub const Uts = struct {
    raw: Utsname = undefined,

    pub fn system(self: *Uts, line: []const u8) System {
        if (uname(&self.raw) != 0) return .{ .line = line };
        const s = struct {
            fn z(a: *const [65]u8) []const u8 {
                return std.mem.sliceTo(a, 0);
            }
        }.z;
        return .{
            .sysname = s(&self.raw.sysname),
            .nodename = s(&self.raw.nodename),
            .release = s(&self.raw.release),
            .version = s(&self.raw.version),
            .machine = s(&self.raw.machine),
            .domain = s(&self.raw.domainname),
            .line = line,
        };
    }
};

/// The SGR parameter for an agetty `\e{name}` colour or attribute.
fn sgrFor(name: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "reset", "0" },      .{ "bold", "1" },       .{ "halfbright", "2" },
        .{ "underline", "4" },  .{ "blink", "5" },      .{ "reverse", "7" },
        .{ "black", "30" },     .{ "red", "31" },       .{ "green", "32" },
        .{ "brown", "33" },     .{ "blue", "34" },      .{ "magenta", "35" },
        .{ "cyan", "36" },      .{ "gray", "37" },      .{ "lightgray", "37" },
        .{ "darkgray", "90" },  .{ "lightred", "91" },  .{ "lightgreen", "92" },
        .{ "yellow", "93" },    .{ "lightblue", "94" }, .{ "lightmagenta", "95" },
        .{ "lightcyan", "96" }, .{ "white", "97" },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

/// Expand `text` into `out`. Unknown escapes are copied as written, as
/// agetty does. Newlines become CR LF because the console's pty is in raw
/// output mode until `login` takes over.
pub fn expand(out: *std.Io.Writer, text: []const u8, sys: System) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n') {
            try out.writeAll("\r\n");
            continue;
        }
        if (c != '\\' or i + 1 >= text.len) {
            try out.writeByte(c);
            continue;
        }
        i += 1;
        switch (text[i]) {
            'n' => try out.writeAll(sys.nodename),
            'l' => try out.writeAll(sys.line),
            's' => try out.writeAll(sys.sysname),
            'r' => try out.writeAll(sys.release),
            'm' => try out.writeAll(sys.machine),
            'v' => try out.writeAll(sys.version),
            'd' => try out.writeAll(sys.date),
            't' => try out.writeAll(sys.time),
            'e' => {
                // `\e{name}` is util-linux's named colour or attribute; a bare `\e` is ESC.
                if (i + 1 < text.len and text[i + 1] == '{') {
                    if (std.mem.indexOfScalarPos(u8, text, i + 2, '}')) |end| {
                        if (sgrFor(text[i + 2 .. end])) |code| {
                            try out.print("\x1b[{s}m", .{code});
                            i = end;
                            continue;
                        }
                    }
                }
                try out.writeByte(0x1b);
            },
            '4', '6' => {
                const family: u8 = text[i] - '0';
                var iface: []const u8 = "";
                if (i + 1 < text.len and text[i + 1] == '{') {
                    if (std.mem.indexOfScalarPos(u8, text, i + 2, '}')) |end| {
                        iface = text[i + 2 .. end];
                        i = end;
                    }
                }
                if (sys.addr_fn) |f| {
                    var b: [64]u8 = undefined;
                    try out.writeAll(f(family, iface, &b));
                }
            },
            'o', 'O' => try out.writeAll(sys.domain),
            'S' => {
                // `\S` is the distribution's pretty name, `\S{VAR}` any os-release field.
                var name: []const u8 = "PRETTY_NAME";
                if (i + 1 < text.len and text[i + 1] == '{') {
                    if (std.mem.indexOfScalarPos(u8, text, i + 2, '}')) |end| {
                        name = text[i + 2 .. end];
                        i = end;
                    }
                }
                try out.writeAll(osReleaseValue(sys.os_release, name) orelse if (std.mem.eql(u8, name, "PRETTY_NAME")) sys.sysname else "");
            },
            'u' => try out.print("{d}", .{sys.users}),
            'U' => try out.print("{d} user{s}", .{ sys.users, if (sys.users == 1) "" else "s" }),
            '\\' => try out.writeByte('\\'),
            else => |other| {
                try out.writeByte('\\');
                try out.writeByte(other);
            },
        }
    }
}

fn run(text: []const u8, sys: System) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer aw.deinit();
    try expand(&aw.writer, text, sys);
    return aw.toOwnedSlice();
}

test "escapes" {
    const sys: System = .{ .nodename = "dk", .release = "6.1", .machine = "x86_64", .line = "tty2", .users = 1 };
    const out = try run("Welcome to \\n (\\s \\r \\m) on \\l\nbye \\q \\\\ \\U", sys);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("Welcome to dk (Linux 6.1 x86_64) on tty2\r\nbye \\q \\ 1 user", out);
}

test "newlines get a carriage return and a lone trailing backslash is kept" {
    const out = try run("a\nb\\", .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("a\r\nb\\", out);
}

test "dates, domain and os-release" {
    const sys: System = .{
        .date = "Fri Nov 13 2026",
        .time = "14:05:09",
        .domain = "example.org",
        .sysname = "Linux",
        .os_release = "NAME=\"Ubuntu\"\nPRETTY_NAME=\"Ubuntu 26.04.1 LTS\"\nID=ubuntu\nVERSION_ID='26.04'\n",
    };
    const out = try run("\\d \\t \\o|\\S|\\S{VERSION_ID}|\\S{NOPE}|\\S{ID", sys);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("Fri Nov 13 2026 14:05:09 example.org|Ubuntu 26.04.1 LTS|26.04||Ubuntu 26.04.1 LTS{ID", out);
}

test "os-release falls back to the system name; escapes and \\e pass through" {
    const out = try run("\\S \\e[1m", .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("Linux \x1b[1m", out);
}

test "\\e{name} makes the colour; an unknown name keeps the bare ESC" {
    const out = try run("\\e{lightcyan}x\\e{reset} \\e{nope}", .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\x1b[96mx\x1b[0m \x1b{nope}", out);
}

test "user counting" {
    var buf: [384 * 3]u8 = @splat(0);
    std.mem.writeInt(u16, buf[0..2], 7, builtin.cpu.arch.endian());
    std.mem.writeInt(u16, buf[384..][0..2], 8, builtin.cpu.arch.endian());
    std.mem.writeInt(u16, buf[768..][0..2], 7, builtin.cpu.arch.endian());
    try std.testing.expectEqual(@as(u32, 2), countUsers(&buf));
    try std.testing.expectEqual(@as(u32, 0), countUsers(buf[0..100]));
}

fn fakeAddr(family: u8, iface: []const u8, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "ip{d}:{s}", .{ family, iface }) catch "";
}

test "address escapes" {
    const out = try run("\\4 \\6{eth0} \\4{", .{ .addr_fn = fakeAddr });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("ip4: ip6:eth0 ip4:{", out);
    const none = try run("[\\4]", .{});
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("[]", none);
}

test "ipv6 formatting" {
    var b: [64]u8 = undefined;
    var a: [16]u8 = @splat(0);
    a[0] = 0x20;
    a[1] = 0x01;
    a[2] = 0x0d;
    a[3] = 0xb8;
    a[15] = 1;
    try std.testing.expectEqualStrings("2001:db8::1", formatIp6(&b, a));
    try std.testing.expectEqualStrings("::", formatIp6(&b, @splat(0)));
    var c: [16]u8 = @splat(0);
    c[15] = 1;
    try std.testing.expectEqualStrings("::1", formatIp6(&b, c));
}

test "every colour and attribute name scripts/tty12-test puts in its banner is known" {
    const names = [_][]const u8{
        "bold",       "halfbright", "underline", "blink",        "reverse",   "reset", "black",    "red",
        "green",      "brown",      "blue",      "magenta",      "cyan",      "gray",  "darkgray", "lightred",
        "lightgreen", "yellow",     "lightblue", "lightmagenta", "lightcyan", "white",
    };
    for (names) |n| try std.testing.expect(sgrFor(n) != null);
    const script = try @import("sys.zig").readFile(std.testing.allocator, "scripts/tty12-test", 1 << 20);
    defer std.testing.allocator.free(script);
    // Each \e{name} in the script's banner (the here-document) is one the console knows.
    const from = std.mem.indexOf(u8, script, "<<'ISSUE'") orelse return error.TestUnexpectedResult;
    const banner = script[from .. std.mem.indexOfPos(u8, script, from, "\nISSUE\n") orelse return error.TestUnexpectedResult];
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, banner, i, "\\e{")) |at| {
        const end = std.mem.indexOfScalarPos(u8, banner, at, '}') orelse break;
        const name = banner[at + 3 .. end];
        if (!std.mem.eql(u8, name, "nope")) try std.testing.expect(sgrFor(name) != null);
        i = end;
    }
}
