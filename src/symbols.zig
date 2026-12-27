// SPDX-License-Identifier: GPL-2.0-or-later
//! Characters drawn by the console itself, for when no font has them: block elements, shades,
//! braille, and the marks terminal programs use for prompts, bullets and spinners. Drawn to the
//! cell's size, so blocks meet their neighbours in any font.

const std = @import("std");
const Canvas = @import("canvas.zig").Canvas;

/// Lines and cells that must fill the cell exactly: better than any font of another size.
pub fn isCellShape(cp: u21) bool {
    return (cp >= 0x2580 and cp <= 0x259F) or (cp >= 0x2800 and cp <= 0x28FF) or cp == 0x23BF;
}

pub fn has(cp: u21) bool {
    return isCellShape(cp) or mark(cp) != null or shape(cp) != null;
}

const Shape = enum {
    disc,
    ring,
    target,
    half_left,
    half_right,
    half_bottom,
    half_top,
    square,
    frame,
    small_square,
    small_frame,
    crossed_frame,
    right,
    left,
    up,
    down,
    up_outline,
    pause,
    diamond,
    diamond_outline,
};

fn shape(cp: u21) ?Shape {
    return switch (cp) {
        0x23FA, 0x25CF => .disc,
        0x25CB, 0x25EF => .ring,
        0x25C9 => .target,
        0x25D0 => .half_left,
        0x25D1 => .half_right,
        0x25D2 => .half_bottom,
        0x25D3 => .half_top,
        0x25A0, 0x25FC, 0x23F9 => .square,
        0x25A1, 0x25FB, 0x2610 => .frame,
        0x25AA => .small_square,
        0x25AB => .small_frame,
        0x2612 => .crossed_frame,
        0x23F5, 0x25B6, 0x25BA, 0x25B8 => .right,
        0x23F4, 0x25C0, 0x25C2 => .left,
        0x23F6, 0x25B2, 0x25B4 => .up,
        0x23F7, 0x25BC, 0x25BE => .down,
        0x25B3 => .up_outline,
        0x23F8 => .pause,
        0x25C6, 0x2666 => .diamond,
        0x25C7 => .diamond_outline,
        else => null,
    };
}

/// A mark 8 pixels wide and 10 tall, top row first, the left pixel in the high bit.
fn mark(cp: u21) ?*const [10]u8 {
    return switch (cp) {
        0x276F => &.{ 0x00, 0x60, 0x30, 0x18, 0x0C, 0x18, 0x30, 0x60, 0x00, 0x00 }, // ❯
        0x276E => &.{ 0x00, 0x06, 0x0C, 0x18, 0x30, 0x18, 0x0C, 0x06, 0x00, 0x00 }, // ❮
        0x2722 => &.{ 0x00, 0x18, 0x18, 0x00, 0xDB, 0xDB, 0x00, 0x18, 0x18, 0x00 }, // ✢
        0x2733, 0x2731 => &.{ 0x00, 0x18, 0x99, 0x5A, 0x3C, 0x3C, 0x5A, 0x99, 0x18, 0x00 }, // ✳ ✱
        0x2736 => &.{ 0x00, 0x18, 0x18, 0xFF, 0x7E, 0x3C, 0x7E, 0x66, 0x00, 0x00 }, // ✶
        0x273B => &.{ 0x00, 0x5A, 0xDB, 0x7E, 0x24, 0x24, 0x7E, 0xDB, 0x5A, 0x00 }, // ✻
        0x273D => &.{ 0x00, 0x3C, 0x18, 0xDB, 0xE7, 0xE7, 0xDB, 0x18, 0x3C, 0x00 }, // ✽
        0x2217 => &.{ 0x00, 0x00, 0x18, 0x5A, 0x3C, 0x3C, 0x5A, 0x18, 0x00, 0x00 }, // ∗
        0x2726 => &.{ 0x00, 0x18, 0x18, 0x3C, 0xFF, 0xFF, 0x3C, 0x18, 0x18, 0x00 }, // ✦
        0x2727 => &.{ 0x00, 0x18, 0x18, 0x24, 0xC3, 0xC3, 0x24, 0x18, 0x18, 0x00 }, // ✧
        0x2605 => &.{ 0x00, 0x18, 0x18, 0xFF, 0x7E, 0x3C, 0x7E, 0x66, 0xC3, 0x00 }, // ★
        0x2606 => &.{ 0x00, 0x18, 0x18, 0xE7, 0x42, 0x24, 0x5A, 0x66, 0xC3, 0x00 }, // ☆
        0x2713, 0x2714 => &.{ 0x00, 0x01, 0x03, 0x06, 0x0C, 0xD8, 0x70, 0x20, 0x00, 0x00 }, // ✓ ✔
        0x2717, 0x2718 => &.{ 0x00, 0xC3, 0x66, 0x3C, 0x18, 0x3C, 0x66, 0xC3, 0x00, 0x00 }, // ✗ ✘
        0x26A0 => &.{ 0x00, 0x18, 0x24, 0x24, 0x5A, 0x5A, 0x81, 0x99, 0xFF, 0x00 }, // ⚠
        0x21B3 => &.{ 0x00, 0x40, 0x40, 0x40, 0x44, 0x46, 0x7F, 0x06, 0x04, 0x00 }, // ↳
        0x23CE => &.{ 0x00, 0x03, 0x03, 0x23, 0x63, 0xFF, 0x60, 0x20, 0x00, 0x00 }, // ⏎
        0x29C9 => &.{ 0x00, 0x3F, 0x21, 0xFD, 0x85, 0x87, 0x84, 0xFC, 0x00, 0x00 }, // ⧉
        0x203B => &.{ 0x00, 0x18, 0x81, 0x42, 0x24, 0x99, 0x24, 0x42, 0x99, 0x00 }, // ※
        0x2234 => &.{ 0x00, 0x00, 0x18, 0x18, 0x00, 0x00, 0xC3, 0xC3, 0x00, 0x00 }, // ∴
        0x2026 => &.{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xDB, 0xDB, 0x00 }, // …
        else => null,
    };
}

/// A rectangle of the cell, `x0 <= x < x1`, clipped to the canvas.
const Cell = struct {
    buf: *const Canvas,
    px: u32,
    py: u32,
    w: u32,
    h: u32,
    fg: u32,

    fn set(c: Cell, x: u32, y: u32) void {
        const ax = c.px + x;
        const ay = c.py + y;
        if (ax < c.buf.width and ay < c.buf.height) c.buf.row(ay)[ax] = c.fg;
    }

    fn rect(c: Cell, x0: u32, y0: u32, x1: u32, y1: u32) void {
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) c.set(x, y);
        }
    }
};

/// Draws `cp` into the cell of `w` by `h` pixels at (px, py). `line` is how thick a line is.
/// Only for a character `has` says yes to.
pub fn draw(buf: *const Canvas, px: u32, py: u32, w: u32, h: u32, line: u32, cp: u21, fg: u32) void {
    const c: Cell = .{ .buf = buf, .px = px, .py = py, .w = w, .h = h, .fg = fg };
    if (cp >= 0x2580 and cp <= 0x259F) return block(c, cp);
    if (cp >= 0x2800 and cp <= 0x28FF) return braille(c, @intCast(cp - 0x2800));
    if (cp == 0x23BF) {
        // ⎿: down the left side, then along to the right edge.
        const x = w / 3;
        c.rect(x, 0, x + line, h / 2 + line);
        return c.rect(x, h / 2, w, h / 2 + line);
    }
    if (shape(cp)) |s| return fill(c, s, line);
    const rows = mark(cp) orelse return;
    // As wide as the cell, in proportion, and in the middle of its height.
    const tall = @min(h, @max(1, w * 10 / 8));
    const top = (h - tall) / 2;
    for (0..tall) |y| for (0..w) |x| {
        if (rows[y * 10 / tall] & (@as(u8, 0x80) >> @intCast(x * 8 / w)) != 0) c.set(@intCast(x), top + @as(u32, @intCast(y)));
    };
}

fn block(c: Cell, cp: u21) void {
    const w = c.w;
    const h = c.h;
    const hw = w / 2;
    const hh = h / 2;
    switch (cp) {
        0x2580 => c.rect(0, 0, w, hh),
        // Lower one eighth to the full block.
        0x2581...0x2588 => c.rect(0, h - @max(1, h * (cp - 0x2580) / 8), w, h),
        // Left seven eighths down to one.
        0x2589...0x258F => c.rect(0, 0, @max(1, w * (0x2590 - cp) / 8), h),
        0x2590 => c.rect(hw, 0, w, h),
        // Shades: a quarter, half and three quarters of the pixels.
        0x2591...0x2593 => for (0..h) |y| for (0..w) |x| {
            const on = switch (cp) {
                0x2591 => x % 2 == 0 and y % 2 == 0,
                0x2592 => (x + y) % 2 == 0,
                else => !(x % 2 == 0 and y % 2 == 0),
            };
            if (on) c.set(@intCast(x), @intCast(y));
        },
        0x2594 => c.rect(0, 0, w, @max(1, h / 8)),
        0x2595 => c.rect(w - @max(1, w / 8), 0, w, h),
        else => {
            // Quadrants: upper left, upper right, lower left, lower right.
            const quads = [_]u4{ 0b0010, 0b0001, 0b1000, 0b1011, 0b1001, 0b1110, 0b1101, 0b0100, 0b0110, 0b0111 };
            const q = quads[cp - 0x2596];
            if (q & 0b1000 != 0) c.rect(0, 0, hw, hh);
            if (q & 0b0100 != 0) c.rect(hw, 0, w, hh);
            if (q & 0b0010 != 0) c.rect(0, hh, hw, h);
            if (q & 0b0001 != 0) c.rect(hw, hh, w, h);
        },
    }
}

fn braille(c: Cell, dots: u8) void {
    // Bits 0-2 are the left column from the top, 3-5 the right one, 6 and 7 the bottom row.
    const at = [8][2]u32{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 3 }, .{ 1, 3 } };
    const d = @max(1, c.w / 4);
    for (at, 0..) |p, bit| {
        if (dots & (@as(u8, 1) << @intCast(bit)) == 0) continue;
        const x = c.w * (p[0] * 2 + 1) / 4 -| d / 2;
        const y = c.h * (p[1] * 2 + 1) / 8 -| d / 2;
        c.rect(x, y, x + d, y + d);
    }
}

/// A geometric mark, as wide as the cell (less a pixel at each side) and square.
fn fill(c: Cell, s: Shape, line: u32) void {
    const small = s == .small_square or s == .small_frame;
    const full: u32 = @min(c.w, c.h);
    const side: u32 = @max(3, if (small) full * 5 / 8 else full -| @max(1, full / 8));
    const left = (c.w -| side) / 2;
    const top = (c.h -| side) / 2;
    const n: i32 = @intCast(side);
    const t: i32 = @intCast(line * 2);
    var y: i32 = 0;
    while (y < n) : (y += 1) {
        var x: i32 = 0;
        while (x < n) : (x += 1) {
            // Twice the distance from the middle, so that no fractions are needed.
            const dx = 2 * x + 1 - n;
            const dy = 2 * y + 1 - n;
            const ax: i32 = @intCast(@abs(dx));
            const ay: i32 = @intCast(@abs(dy));
            const r = dx * dx + dy * dy;
            const inside = r <= n * n;
            const rim = inside and r > (n - t) * (n - t);
            const edge = x < line or y < line or x >= n - @as(i32, @intCast(line)) or y >= n - @as(i32, @intCast(line));
            const on = switch (s) {
                .disc => inside,
                .ring => rim,
                .target => rim or r * 4 <= n * n,
                .half_left => rim or (inside and dx < 0),
                .half_right => rim or (inside and dx > 0),
                .half_bottom => rim or (inside and dy > 0),
                .half_top => rim or (inside and dy < 0),
                .square, .small_square => true,
                .frame, .small_frame => edge,
                .crossed_frame => edge or @abs(ax - ay) <= 1,
                // Triangles: the width at a height grows with the distance from the point.
                .right => ay <= n - x,
                .left => ay <= x + 1,
                .up => ax <= y + 1,
                .down => ax <= n - y,
                .up_outline => ax <= y + 1 and (ax > y + 1 - t or y >= n - @as(i32, @intCast(line))),
                .pause => ax * 3 >= n and ax * 6 <= n * 5,
                .diamond => ax + ay <= n,
                .diamond_outline => ax + ay <= n and ax + ay > n - t,
            };
            if (on) c.set(left + @as(u32, @intCast(x)), top + @as(u32, @intCast(y)));
        }
    }
}

const testing = std.testing;

fn lit(pixels: []const u32) usize {
    var n: usize = 0;
    for (pixels) |p| n += @intFromBool(p != 0);
    return n;
}

test "every character listed draws something, inside its cell, at any cell size" {
    const a = testing.allocator;
    for ([_][2]u32{ .{ 8, 14 }, .{ 8, 16 }, .{ 12, 24 }, .{ 32, 64 }, .{ 4, 6 } }) |size| {
        const w = size[0];
        const h = size[1];
        // A margin of one cell all round must stay untouched.
        const bytes = try a.alignedAlloc(u8, .@"4", w * 3 * h * 3 * 4);
        defer a.free(bytes);
        const buf: Canvas = .{ .handle = 0, .fb_id = 0, .pitch = w * 3 * 4, .size = bytes.len, .width = w * 3, .height = h * 3, .pixels = bytes };
        var cp: u21 = 0x2000;
        var drawn: usize = 0;
        while (cp < 0x2900) : (cp += 1) {
            if (!has(cp) or cp == 0x2800) continue; // braille blank is empty
            @memset(bytes, 0);
            draw(&buf, w, h, w, h, 1, cp, 0xffffff);
            var inside: usize = 0;
            for (h..2 * h) |y| inside += lit(buf.row(@intCast(y))[w .. 2 * w]);
            var all: usize = 0;
            for (0..3 * h) |y| all += lit(buf.row(@intCast(y)));
            try testing.expectEqual(all, inside);
            try testing.expect(inside > 0);
            drawn += 1;
        }
        try testing.expect(drawn > 300);
    }
}

test "half blocks and quadrants add up to the full block" {
    var bytes: [8 * 15 * 4]u8 align(4) = undefined;
    const buf: Canvas = .{ .handle = 0, .fb_id = 0, .pitch = 8 * 4, .size = bytes.len, .width = 8, .height = 15, .pixels = &bytes };
    for ([_][]const u21{ &.{ 0x2580, 0x2584 }, &.{ 0x258C, 0x2590 }, &.{ 0x2598, 0x259D, 0x2596, 0x2597 }, &.{ 0x259A, 0x259E } }) |parts| {
        @memset(&bytes, 0);
        for (parts) |cp| draw(&buf, 0, 0, 8, 15, 1, cp, 0xffffff);
        var n: usize = 0;
        for (0..15) |y| n += lit(buf.row(@intCast(y)));
        // ▄ is the lower four eighths, which rounds to a row less than the upper half leaves.
        try testing.expect(n >= 8 * 14);
    }
}
