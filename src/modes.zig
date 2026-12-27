// SPDX-License-Identifier: GPL-2.0-or-later
//! The `mode` setting: `WIDTHxHEIGHT` or `WIDTHxHEIGHT@HZ`, or empty for the display's own choice.

const std = @import("std");

pub const ModeRequest = struct {
    w: u16 = 0,
    h: u16 = 0,
    hz: u32 = 0,

    pub fn parse(text: []const u8) ?ModeRequest {
        if (text.len == 0) return .{};
        const x = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
        const at = std.mem.indexOfScalar(u8, text, '@');
        if (at != null and at.? < x) return null;
        const w = std.fmt.parseInt(u16, text[0..x], 10) catch return null;
        const h = std.fmt.parseInt(u16, text[x + 1 .. at orelse text.len], 10) catch return null;
        const hz: u32 = if (at) |a| (std.fmt.parseInt(u32, text[a + 1 ..], 10) catch return null) else 0;
        if (w == 0 or h == 0) return null;
        return .{ .w = w, .h = h, .hz = hz };
    }
};
