// SPDX-License-Identifier: GPL-2.0-or-later
//! The console's screen around the text: where the grid goes, the status bar, the corner clock,
//! the scroll bar and the background picture. Settings and pixels in, no devices, so the console
//! and another program draw them the same way.

const std = @import("std");
const vt = @import("ghostty-vt");
const binds = @import("binds.zig");
const config = @import("config.zig");
const render = @import("render.zig");
const status = @import("status.zig");
const sensors = @import("sensors.zig");
const Canvas = @import("canvas.zig").Canvas;

/// The smallest grid worth drawing.
pub const min_cols = 20;
pub const min_rows = 5;

/// Where the text and the status bar go on a screen of some size.
pub const Layout = struct {
    cols: u16,
    rows: u16,
    /// The top left pixel of the grid.
    origin_x: u32,
    origin_y: u32,
    /// The top of the status bar; null for none.
    bar_y: ?u32,
};

const BarMode = enum { off, top, bottom };

/// Padding is space kept clear around the text; the grid is centred in what is left, and
/// `max-columns` and `max-rows` cap it (0: as large as fits).
pub fn layout(width: u32, height: u32, cell_w: u32, cell_h: u32, settings: *const config.Settings) Layout {
    const mode = std.meta.stringToEnum(BarMode, settings.status_bar) orelse .off;
    const pad = @min(settings.padding, (width -| cell_w * min_cols) / 2, (height -| cell_h * (min_rows + 1)) / 2);
    const cols = (width - 2 * pad) / cell_w;
    const total_rows: u32 = @max(1, @min((height - 2 * pad) / cell_h, 1000));
    // The status bar takes one row from the terminal; a screen too small to spare one has none.
    const bar_rows: u32 = if (mode != .off and total_rows > min_rows) 1 else 0;
    var term_rows = total_rows - bar_rows;
    if (settings.max_rows > 0) term_rows = @min(term_rows, @max(settings.max_rows, min_rows));
    var grid_cols = @max(2, @min(cols, 1000));
    if (settings.max_columns > 0) grid_cols = @min(grid_cols, @max(settings.max_columns, min_cols));
    const block_h = (term_rows + bar_rows) * cell_h;
    const base_y = (height -| block_h) / 2;
    const top = mode == .top;
    return .{
        .cols = @intCast(grid_cols),
        .rows = @intCast(term_rows),
        .origin_x = (width -| grid_cols * cell_w) / 2,
        .origin_y = base_y + if (bar_rows == 1 and top) cell_h else 0,
        .bar_y = if (bar_rows == 0) null else if (top) base_y else base_y + term_rows * cell_h,
    };
}

/// A cell of the grid.
pub const Cell = struct { col: u16, row: u16 };

/// The cell at pixel (x, y), or the nearest one for a point outside the grid.
pub fn cellAt(frame: Frame, x: i32, y: i32) Cell {
    const at = frame.layout;
    const col = @min(@as(u32, at.cols) - 1, (@as(u32, @intCast(@max(0, x))) -| at.origin_x) / frame.renderer.cell_w);
    const row = @min(@as(u32, at.rows) - 1, (@as(u32, @intCast(@max(0, y))) -| at.origin_y) / frame.renderer.cell_h);
    return .{ .col = @intCast(col), .row = @intCast(row) };
}

/// Room for the text of `{battery}` and `{net}`.
const Readings = struct { battery: [32]u8 = undefined, net: [32]u8 = undefined };

/// What the drawing below needs of one frame.
pub const Frame = struct {
    renderer: *const render.Renderer,
    settings: *const config.Settings,
    colors: *const @FieldType(vt.RenderState, "colors"),
    layout: Layout,
    /// The console's number, for `{vt}`; 0 where there is none.
    vt_num: u32 = 0,
    /// Whether the webcam is on, for `{camera}`.
    camera: bool = false,
    /// What is running, for `{title}`.
    title: []const u8 = "",

    /// The bar's colours: the terminal's, swapped, unless the settings say otherwise.
    fn barColors(self: Frame) struct { fg: u32, bg: u32 } {
        return .{
            .fg = if (config.parseColor(self.settings.status_foreground)) |c| @as(u32, c) else render.pack(self.colors.background),
            .bg = if (config.parseColor(self.settings.status_background)) |c| @as(u32, c) else render.pack(self.colors.foreground),
        };
    }

    fn fields(self: Frame, host: []u8, hint: []u8, readings: *Readings) status.Fields {
        var f = status.now(host, self.vt_num, statusStyle(self.settings));
        f.help = helpHint(hint, &self.settings.binds);
        f.camera = if (self.camera) "CAM" else "";
        f.title = self.title;
        f.battery = sensors.batteryText(&readings.battery, sensors.battery());
        f.net = sensors.netText(&readings.net, sensors.net());
        return f;
    }
};

pub fn statusStyle(settings: *const config.Settings) status.Style {
    return .{
        .clock_24h = settings.clock_24h,
        .seconds = settings.clock_seconds,
        .date = status.DateFormat.parse(settings.date_format),
    };
}

/// How often the clock changes, in milliseconds.
pub fn tickMs(settings: *const config.Settings) i64 {
    return if (settings.clock_seconds) 1000 else 60_000;
}

/// What `{help}` says: how to open the key help, if any key does.
pub fn helpHint(out: []u8, table: *const binds.Table) []const u8 {
    var w: std.Io.Writer = .fixed(out);
    for (table.combos(.help), 0..) |combo, i| {
        var piece: [32]u8 = undefined;
        w.print("{s}{s}", .{ if (i == 0) "" else " or ", binds.show(&piece, combo) }) catch break;
    }
    if (w.end > 0) w.writeAll(": help") catch {};
    return w.buffered();
}

pub fn drawStatusBar(frame: Frame, canvas: *const Canvas) void {
    const y = frame.layout.bar_y orelse return;
    var host: [65]u8 = undefined;
    var hint: [96]u8 = undefined;
    var readings: Readings = .{};
    const fields = frame.fields(&host, &hint, &readings);
    var left_buf: [256]u8 = undefined;
    var right_buf: [256]u8 = undefined;
    const left = status.expand(&left_buf, frame.settings.status_left, fields);
    const right = status.expand(&right_buf, frame.settings.status_right, fields);
    const colors = frame.barColors();
    frame.renderer.drawBar(canvas, frame.layout.origin_x, y, frame.layout.cols, left, right, colors.fg, colors.bg);
}

pub fn clockOn(settings: *const config.Settings) bool {
    return !std.mem.eql(u8, settings.clock_overlay, "off");
}

/// The row of the grid the corner clock is on.
pub fn clockRow(settings: *const config.Settings, rows: u16) u16 {
    return if (std.mem.startsWith(u8, settings.clock_overlay, "bottom")) rows -| 1 else 0;
}

/// The clock in a corner, over whatever text is there.
pub fn drawClock(frame: Frame, canvas: *const Canvas) void {
    if (!clockOn(frame.settings)) return;
    var host: [65]u8 = undefined;
    var hint: [96]u8 = undefined;
    var readings: Readings = .{};
    const fields = frame.fields(&host, &hint, &readings);
    var out: [256]u8 = undefined;
    var padded: [260]u8 = undefined;
    const text = std.fmt.bufPrint(&padded, " {s} ", .{status.expand(&out, frame.settings.clock_overlay_text, fields)}) catch return;
    const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
    const len: u32 = @intCast(@min(chars, frame.layout.cols));
    const col: u32 = if (std.mem.endsWith(u8, frame.settings.clock_overlay, "right")) frame.layout.cols - len else 0;
    const colors = frame.barColors();
    const y = frame.layout.origin_y + @as(u32, clockRow(frame.settings, frame.layout.rows)) * frame.renderer.cell_h;
    frame.renderer.drawText(canvas, frame.layout.origin_x, y, col, len, text, colors.fg, colors.bg);
}

/// A place in the history: `len` lines shown of `total`, the first of them at `offset`.
pub const History = struct { total: usize, offset: usize, len: usize };

const ScrollbarMode = enum { off, auto, always };

/// Whether the scroll bar shows: not when off, when the history fits the screen, or (auto) when the
/// screen is already at the bottom.
pub fn scrollbarShown(settings: *const config.Settings, at: History) bool {
    const mode = std.meta.stringToEnum(ScrollbarMode, settings.scrollbar) orelse .auto;
    if (mode == .off or at.total <= at.len) return false;
    return mode == .always or at.offset + at.len < at.total;
}

/// Width of the strip, and so of the place where a click counts as on it.
pub fn scrollbarWidth(cell_w: u32) u32 {
    return @max(4, cell_w / 2);
}

fn gridRight(frame: Frame) u32 {
    return frame.layout.origin_x + @as(u32, frame.layout.cols) * frame.renderer.cell_w;
}

fn gridHeight(frame: Frame) u32 {
    return @as(u32, frame.layout.rows) * frame.renderer.cell_h;
}

pub fn drawScrollbar(frame: Frame, canvas: *const Canvas, at: History) void {
    const h = gridHeight(frame);
    const thumb = render.thumbFor(at.total, at.offset, at.len, h) orelse return;
    const w = scrollbarWidth(frame.renderer.cell_w);
    const bg = render.pack(frame.colors.background);
    const fg = render.pack(frame.colors.foreground);
    render.drawScrollbar(canvas, gridRight(frame) -| w, frame.layout.origin_y, w, h, thumb, render.mix(bg, fg, 70), render.mix(bg, fg, 210));
}

/// Whether (x, y) is on the scroll bar, which takes a wider strip to click on than it shows.
pub fn onScrollbar(frame: Frame, x: i32, y: i32) bool {
    const top: i32 = @intCast(frame.layout.origin_y);
    const wide: i32 = @intCast(scrollbarWidth(frame.renderer.cell_w) * 2);
    return x >= @as(i32, @intCast(gridRight(frame))) - wide and y >= top and y < top + @as(i32, @intCast(gridHeight(frame)));
}

/// The line of the history a pointer at height `y` on the scroll bar asks for.
pub fn scrollbarLine(frame: Frame, y: i32, at: History) usize {
    const down: u32 = @intCast(@max(0, y - @as(i32, @intCast(frame.layout.origin_y))));
    return render.rowAt(at.total, at.len, down, gridHeight(frame));
}

/// The background picture, made the size of the screen and faded into the background colour.
/// Reading and decoding the file is the caller's business.
pub const Backdrop = struct {
    pixels: []u32 = &.{},
    /// The background colour it was faded into.
    color: u32 = 0,

    /// From `rgba`, `sw` by `sh` pixels, to cover `w` by `h`.
    pub fn make(self: *Backdrop, a: std.mem.Allocator, w: u32, h: u32, rgba: []const u8, sw: usize, sh: usize, color: u32, opacity: u32) !void {
        const pixels = try a.alloc(u32, @as(usize, w) * h);
        self.drop(a);
        render.coverBackdrop(pixels, w, h, rgba, sw, sh, color, opacity);
        self.* = .{ .pixels = pixels, .color = color };
    }

    pub fn drop(self: *Backdrop, a: std.mem.Allocator) void {
        a.free(self.pixels);
        self.pixels = &.{};
    }

    /// What the renderer should paint behind this frame. A program that changes the background
    /// colour gets the plain colour it asked for.
    pub fn behind(self: *const Backdrop, canvas: *const Canvas, background: u32) ?[]const u32 {
        const fits = self.pixels.len == @as(usize, canvas.width) * canvas.height and background == self.color;
        return if (fits) self.pixels else null;
    }
};

const testing = std.testing;

test "the grid is centred, and the status bar takes its row at the top or bottom" {
    var s = config.Settings.resolve(.{}, 1);
    s.padding = 0;
    s.status_bar = "off";
    const off = layout(805, 405, 10, 20, &s);
    try testing.expectEqual(Layout{ .cols = 80, .rows = 20, .origin_x = 2, .origin_y = 2, .bar_y = null }, off);
    s.status_bar = "top";
    try testing.expectEqual(Layout{ .cols = 80, .rows = 19, .origin_x = 2, .origin_y = 22, .bar_y = 2 }, layout(805, 405, 10, 20, &s));
    s.status_bar = "bottom";
    s.max_columns = 40;
    try testing.expectEqual(Layout{ .cols = 40, .rows = 19, .origin_x = 202, .origin_y = 2, .bar_y = 382 }, layout(805, 405, 10, 20, &s));
    // A window smaller than a cell still gives a grid, and does not trap.
    const tiny = layout(5, 5, 10, 20, &s);
    try testing.expect(tiny.cols >= 2 and tiny.rows >= 1 and tiny.bar_y == null);
}

test "the scroll bar shows when there is history to be in" {
    var s = config.Settings.resolve(.{}, 1);
    s.scrollbar = "auto";
    try testing.expect(!scrollbarShown(&s, .{ .total = 10, .offset = 0, .len = 10 }));
    try testing.expect(!scrollbarShown(&s, .{ .total = 50, .offset = 40, .len = 10 }));
    try testing.expect(scrollbarShown(&s, .{ .total = 50, .offset = 3, .len = 10 }));
    s.scrollbar = "always";
    try testing.expect(scrollbarShown(&s, .{ .total = 50, .offset = 40, .len = 10 }));
    s.scrollbar = "off";
    try testing.expect(!scrollbarShown(&s, .{ .total = 50, .offset = 3, .len = 10 }));
}
