// SPDX-License-Identifier: GPL-2.0-or-later
//! What the console draws into: rows of 32-bit pixels (0x00RRGGBB) in memory. On a virtual terminal
//! it is a buffer the display scans out (drm.zig); for a screenshot, a recording or another
//! program showing the console's picture, any memory will do.

const std = @import("std");

pub const Canvas = struct {
    /// Bytes from one row to the next: four a pixel or more, and a multiple of four.
    pitch: u32,
    width: u32,
    height: u32,
    /// The caller's: `pitch * height` bytes at least.
    pixels: []align(4) u8,
    /// The display driver's names for the memory, and how much was mapped; zero for any other.
    handle: u32 = 0,
    fb_id: u32 = 0,
    size: usize = 0,

    pub fn row(self: *const Canvas, y: u32) []u32 {
        const bytes = self.pixels[@as(usize, y) * self.pitch ..][0 .. self.width * 4];
        return @alignCast(std.mem.bytesAsSlice(u32, bytes));
    }
};

test "rows are found by the pitch, which may be wider than the picture" {
    var memory: [6 * 4 * 2]u8 align(4) = @splat(0);
    const c: Canvas = .{ .pitch = 6 * 4, .width = 4, .height = 2, .pixels = &memory };
    c.row(1)[3] = 0x00ff00;
    try std.testing.expectEqual(@as(usize, 4), c.row(0).len);
    try std.testing.expectEqual(@as(u8, 0xff), memory[6 * 4 + 3 * 4 + 1]);
}
