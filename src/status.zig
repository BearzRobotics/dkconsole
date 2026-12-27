// SPDX-License-Identifier: GPL-2.0-or-later
//! The text of the status bar: a template with `{host}`, `{vt}`, `{date}`,
//! `{time}` and so on filled in. Pure apart from `now`, which reads the clock.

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

/// How `{date}` is written. The names are the values of the `date-format` setting.
pub const DateFormat = enum {
    /// 2026-12-05
    iso,
    /// 12/05/2026
    us,
    /// 05/12/2026
    eu,
    /// Sat 5 Dec 2026 (English names)
    long,

    pub fn parse(text: []const u8) DateFormat {
        return std.meta.stringToEnum(DateFormat, text) orelse .iso;
    }
};

/// How the clock and date read, from the settings.
pub const Style = struct {
    clock_24h: bool = true,
    seconds: bool = false,
    date: DateFormat = .iso,
};

const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

pub const Fields = struct {
    host: []const u8,
    vt: u32,
    year: u32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32 = 0,
    /// 0 is Sunday.
    weekday: u32 = 0,
    style: Style = .{},
    /// What `{help}` says; the console puts the bound keys here.
    help: []const u8 = "Shift+F1 or Ctrl+Alt+H: help",
    /// What `{camera}` says: that the screen is being sent to a webcam, or nothing.
    camera: []const u8 = "",
    /// What `{battery}` and `{net}` say; empty on a machine with neither.
    battery: []const u8 = "",
    net: []const u8 = "",
    /// What `{title}` says: what is running, by the title it set or its name.
    title: []const u8 = "",
};

/// The host name goes into `host_buf`; the time is the local time.
pub fn now(host_buf: []u8, vt: u32, style: Style) Fields {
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
        .second = @intCast(@max(0, @min(tm.sec, 59))),
        .weekday = @intCast(@max(0, @min(tm.wday, 6))),
        .style = style,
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
        const before = w.end;
        if (std.mem.eql(u8, name, "host")) {
            try w.writeAll(f.host);
        } else if (std.mem.eql(u8, name, "vt")) {
            // 0 is no virtual terminal, as in a window: "tty{vt}" then says nothing at all.
            if (f.vt != 0) try w.print("{d}", .{f.vt}) else if (std.mem.endsWith(u8, w.buffered(), "tty")) {
                w.end -= 3;
            }
        } else if (std.mem.eql(u8, name, "help")) {
            try w.writeAll(f.help);
        } else if (std.mem.eql(u8, name, "date")) {
            try writeDate(w, f);
        } else if (std.mem.eql(u8, name, "time")) {
            try writeTime(w, f);
        } else if (std.mem.eql(u8, name, "battery")) {
            try w.writeAll(f.battery);
        } else if (std.mem.eql(u8, name, "camera")) {
            try w.writeAll(f.camera);
        } else if (std.mem.eql(u8, name, "net")) {
            try w.writeAll(f.net);
        } else if (std.mem.eql(u8, name, "title")) {
            try w.writeAll(f.title);
        } else {
            try w.writeAll(template[i .. end + 1]);
        }
        i = end + 1;
        // A field with nothing to say leaves no gap behind it.
        if (w.end == before and (std.mem.eql(u8, name, "battery") or std.mem.eql(u8, name, "net") or std.mem.eql(u8, name, "camera") or std.mem.eql(u8, name, "title"))) {
            while (i < template.len and template[i] == ' ') i += 1;
        }
    }
}

fn writeDate(w: *std.Io.Writer, f: Fields) !void {
    switch (f.style.date) {
        .iso => try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ f.year, f.month, f.day }),
        .us => try w.print("{d:0>2}/{d:0>2}/{d:0>4}", .{ f.month, f.day, f.year }),
        .eu => try w.print("{d:0>2}/{d:0>2}/{d:0>4}", .{ f.day, f.month, f.year }),
        .long => try w.print("{s} {d} {s} {d}", .{
            weekdays[@min(f.weekday, 6)],
            f.day,
            months[@min(f.month -| 1, 11)],
            f.year,
        }),
    }
}

fn writeTime(w: *std.Io.Writer, f: Fields) !void {
    const h = if (f.style.clock_24h) f.hour else if (f.hour % 12 == 0) 12 else f.hour % 12;
    try w.print("{d:0>2}:{d:0>2}", .{ h, f.minute });
    if (f.style.seconds) try w.print(":{d:0>2}", .{f.second});
    if (!f.style.clock_24h) try w.print(" {s}", .{if (f.hour < 12) "AM" else "PM"});
}

const testing = std.testing;

const sample: Fields = .{ .host = "bearz", .vt = 3, .year = 2026, .month = 12, .day = 5, .hour = 13, .minute = 7, .second = 9, .weekday = 6 };

test "fields fill in" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("bearz  tty3", expand(&buf, "{host}  tty{vt}", sample));
    try testing.expectEqualStrings("2026-12-05  13:07", expand(&buf, "{date}  {time}", sample));
}

test "{battery} and {net}, and no gap when there is neither" {
    var buf: [64]u8 = undefined;
    var f = sample;
    try testing.expectEqualStrings("13:07", expand(&buf, "{net}  {battery}  {time}", f));
    f.battery = "bat 50%";
    try testing.expectEqualStrings("bat 50%  13:07", expand(&buf, "{net}  {battery}  {time}", f));
}

test "{title}, and no gap when nothing runs" {
    var buf: [64]u8 = undefined;
    var f = sample;
    try testing.expectEqualStrings("tty3  help", expand(&buf, "tty{vt}  {title}  help", f));
    f.title = "vim";
    try testing.expectEqualStrings("tty3  vim  help", expand(&buf, "tty{vt}  {title}  help", f));
}

/// A program's title or name, fit for the bar: whole characters, no control codes, and at most
/// `max_title_chars` of them.
pub fn cleanTitle(out: []u8, text: []const u8) []const u8 {
    var view = std.unicode.Utf8View.init(text) catch return "";
    var it = view.iterator();
    var len: usize = 0;
    var chars: usize = 0;
    while (it.nextCodepointSlice()) |piece| {
        const cp = std.unicode.utf8Decode(piece) catch break;
        if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) continue;
        if (chars == max_title_chars or len + piece.len > out.len) break;
        @memcpy(out[len..][0..piece.len], piece);
        len += piece.len;
        chars += 1;
    }
    return std.mem.trim(u8, out[0..len], " ");
}

pub const max_title_chars = 48;

test "a title is cut to whole characters and loses control codes" {
    var buf: [192]u8 = undefined;
    try testing.expectEqualStrings("ab", cleanTitle(&buf, " a\x1b\nb "));
    try testing.expectEqualStrings("", cleanTitle(&buf, "\xff\xfe"));
    const long: [100]u8 = @splat('x');
    try testing.expectEqual(@as(usize, max_title_chars), cleanTitle(&buf, &long).len);
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("\u{2733}", cleanTitle(&small, "\u{2733}\u{2733}"));
}

test "{help} reminds of the help key" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Shift+F1 or Ctrl+Alt+H: help  13:07", expand(&buf, "{help}  {time}", sample));
}

test "12-hour clock" {
    var buf: [64]u8 = undefined;
    var f = sample;
    f.style.clock_24h = false;
    try testing.expectEqualStrings("01:07 PM", expand(&buf, "{time}", f));
    f.hour = 0;
    try testing.expectEqualStrings("12:07 AM", expand(&buf, "{time}", f));
    f.hour = 12;
    try testing.expectEqualStrings("12:07 PM", expand(&buf, "{time}", f));
    f.hour = 11;
    try testing.expectEqualStrings("11:07 AM", expand(&buf, "{time}", f));
}

test "seconds, with either clock" {
    var buf: [64]u8 = undefined;
    var f = sample;
    f.style.seconds = true;
    try testing.expectEqualStrings("13:07:09", expand(&buf, "{time}", f));
    f.style.clock_24h = false;
    try testing.expectEqualStrings("01:07:09 PM", expand(&buf, "{time}", f));
}

test "date formats" {
    var buf: [64]u8 = undefined;
    var f = sample;
    f.style.date = .us;
    try testing.expectEqualStrings("12/05/2026", expand(&buf, "{date}", f));
    f.style.date = .eu;
    try testing.expectEqualStrings("05/12/2026", expand(&buf, "{date}", f));
    f.style.date = .long;
    try testing.expectEqualStrings("Sat 5 Dec 2026", expand(&buf, "{date}", f));
    f.month = 1;
    f.weekday = 0;
    try testing.expectEqualStrings("Sun 5 Jan 2026", expand(&buf, "{date}", f));
    try testing.expectEqual(DateFormat.iso, DateFormat.parse("nonsense"));
    try testing.expectEqual(DateFormat.us, DateFormat.parse("us"));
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
    const f = now(&host, 2, .{});
    try testing.expect(f.year >= 2024);
    try testing.expect(f.month >= 1 and f.month <= 12);
    try testing.expect(f.weekday <= 6 and f.second <= 59);
    try testing.expect(f.host.len > 0);
}

test "with no virtual terminal, the tty is not named" {
    var out: [64]u8 = undefined;
    var f = sample;
    f.vt = 0;
    try std.testing.expectEqualStrings("bearz  /", expand(&out, "{host} tty{vt} /{vt}", f));
}
