// SPDX-License-Identifier: GPL-2.0-or-later
//! The text of the status bar: a template with `{host}`, `{vt}`, `{date}` and
//! `{time}` filled in. Pure apart from `now`, which reads the clock.

const std = @import("std");

extern fn time(t: ?*i64) i64;
extern fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
extern fn gethostname(name: [*]u8, len: usize) c_int;

/// struct tm as glibc and musl lay it out.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

pub const Fields = struct {
    host: []const u8,
    vt: u32,
    year: u32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    clock_24h: bool,
};

/// The host name goes into `host_buf`; the time is the local time.
pub fn now(host_buf: []u8, vt: u32, clock_24h: bool) Fields {
    var host: []const u8 = "?";
    if (host_buf.len > 1 and gethostname(host_buf.ptr, host_buf.len - 1) == 0) {
        host_buf[host_buf.len - 1] = 0;
        host = std.mem.sliceTo(host_buf, 0);
    }
    const t = time(null);
    var tm: Tm = std.mem.zeroes(Tm);
    if (localtime_r(&t, &tm) == null) tm = std.mem.zeroes(Tm);
    return .{
        .host = host,
        .vt = vt,
        .year = @intCast(@max(0, tm.year + 1900)),
        .month = @intCast(@max(0, tm.mon + 1)),
        .day = @intCast(@max(0, tm.mday)),
        .hour = @intCast(@max(0, tm.hour)),
        .minute = @intCast(@max(0, tm.min)),
        .clock_24h = clock_24h,
    };
}

/// Fills `template` into `out` and returns the text; a template too long for
/// `out` is cut off. A `{name}` that is not one of the four stays as written.
pub fn expand(out: []u8, template: []const u8, f: Fields) []const u8 {
    var w: std.Io.Writer = .fixed(out);
    expandTo(&w, template, f) catch {};
    return w.buffered();
}

fn expandTo(w: *std.Io.Writer, template: []const u8, f: Fields) !void {
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        if (c != '{') {
            try w.writeByte(c);
            i += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, template, i, '}') orelse {
            try w.writeAll(template[i..]);
            return;
        };
        const name = template[i + 1 .. end];
        if (std.mem.eql(u8, name, "host")) {
            try w.writeAll(f.host);
        } else if (std.mem.eql(u8, name, "vt")) {
            try w.print("{d}", .{f.vt});
        } else if (std.mem.eql(u8, name, "date")) {
            try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ f.year, f.month, f.day });
        } else if (std.mem.eql(u8, name, "time")) {
            if (f.clock_24h) {
                try w.print("{d:0>2}:{d:0>2}", .{ f.hour, f.minute });
            } else {
                const h = if (f.hour % 12 == 0) 12 else f.hour % 12;
                try w.print("{d:0>2}:{d:0>2} {s}", .{ h, f.minute, if (f.hour < 12) "AM" else "PM" });
            }
        } else {
            try w.writeAll(template[i .. end + 1]);
        }
        i = end + 1;
    }
}

const testing = std.testing;

const sample: Fields = .{ .host = "bearz", .vt = 3, .year = 2026, .month = 12, .day = 5, .hour = 13, .minute = 7, .clock_24h = true };

test "fields fill in" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("bearz  tty3", expand(&buf, "{host}  tty{vt}", sample));
    try testing.expectEqualStrings("2026-12-05  13:07", expand(&buf, "{date}  {time}", sample));
}

test "12-hour clock" {
    var buf: [64]u8 = undefined;
    var f = sample;
    f.clock_24h = false;
    try testing.expectEqualStrings("01:07 PM", expand(&buf, "{time}", f));
    f.hour = 0;
    try testing.expectEqualStrings("12:07 AM", expand(&buf, "{time}", f));
    f.hour = 12;
    try testing.expectEqualStrings("12:07 PM", expand(&buf, "{time}", f));
}

test "unknown names, a missing brace and a short buffer" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("{who}", expand(&buf, "{who}", sample));
    try testing.expectEqualStrings("a {host", expand(&buf, "a {host", sample));
    try testing.expectEqualStrings("bearzbea", expand(&buf, "{host}{host}", sample));
    try testing.expectEqualStrings("", expand(&buf, "", sample));
}

test "now reads a plausible clock and host name" {
    var host: [65]u8 = undefined;
    const f = now(&host, 2, true);
    try testing.expect(f.year >= 2024);
    try testing.expect(f.month >= 1 and f.month <= 12);
    try testing.expect(f.host.len > 0);
}
