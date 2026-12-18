// SPDX-License-Identifier: GPL-2.0-or-later
//! The boxes over the terminal: the key help and the one about a command that failed.

const std = @import("std");
const binds = @import("binds.zig");
const commands = @import("commands.zig");
const render = @import("render.zig");
const view = @import("view.zig");
const Canvas = @import("canvas.zig").Canvas;

/// How long the box about a failed command stays, from when it is first seen.
pub const popup_ms = 15000;

/// The box about a command that did not work.
pub const Popup = struct {
    title: [64]u8 = undefined,
    title_len: usize = 0,
    /// The command, what went wrong, and the last thing it said.
    lines: [3][160]u8 = undefined,
    lens: [3]usize = @splat(0),
    /// Set when it is first drawn.
    until: ?i64 = null,

    pub fn make(title: []const u8, command: []const u8, why: []const u8, said: []const u8) Popup {
        var p: Popup = .{};
        p.title_len = @min(title.len, p.title.len);
        @memcpy(p.title[0..p.title_len], title[0..p.title_len]);
        for ([_][]const u8{ command, why, said }, &p.lines, &p.lens) |text, *line, *len| {
            len.* = @min(text.len, line.len);
            @memcpy(line[0..len.*], text[0..len.*]);
        }
        return p;
    }

    /// In the middle of the grid. `now_ms` is the caller's clock, which `until` is counted on.
    pub fn draw(self: *Popup, frame: view.Frame, canvas: *const Canvas, now_ms: i64) void {
        const at = frame.layout;
        const w: u32 = @min(at.cols, 64);
        if (w < 24 or at.rows < 9) return;
        if (self.until == null) self.until = now_ms + popup_ms;
        const fg = render.pack(frame.colors.foreground);
        const bg = render.mix(render.pack(frame.colors.background), fg, 40);
        const lines = [_][]const u8{
            self.title[0..self.title_len],
            "",
            self.lines[0][0..self.lens[0]],
            self.lines[1][0..self.lens[1]],
            self.lines[2][0..self.lens[2]],
            "",
            "Esc or Enter closes",
        };
        const col = (at.cols - w) / 2;
        const row = (at.rows - 9) / 2;
        frame.renderer.drawPanel(canvas, at.origin_x, at.origin_y, col, row, w, &lines, fg, bg);
        const title_y = at.origin_y + (row + 1) * frame.renderer.cell_h;
        const red = pickContrast(render.pack(frame.colors.palette[9]), fg, bg);
        frame.renderer.drawText(canvas, at.origin_x, title_y, col + 1, w - 2, lines[0], red, bg);
    }
};

/// What there is besides the terminal, so that the help names only keys that do something. The
/// defaults are a virtual terminal's, without ffmpeg.
pub const Has = struct {
    /// Switching consoles, Scroll Lock and reboot.
    tty: bool = true,
    blank: bool = true,
    screenshot: bool = true,
    record: bool = false,
    webcam: bool = false,
    /// More than one screen, each its own.
    screens: bool = false,
    /// A right click copies; elsewhere it may open a menu.
    right_click: bool = true,
};

const HelpLine = struct { keys: []const u8, text: []const u8 };

/// Columns taken by the keys, and the space after them.
const help_key_cols = 27;
const help_gap = 3;
/// The console's own lines, and room for commands: past that, or past the screen, the rest are counted.
const max_help_lines = 17 + 40;

pub const Help = struct {
    lines: [max_help_lines]HelpLine = undefined,
    len: usize = 0,
    /// Where the bound keys are written; `lines` point into it.
    text: [max_help_lines][help_key_cols]u8 = undefined,

    fn add(self: *Help, keys: []const u8, text: []const u8) void {
        self.lines[self.len] = .{ .keys = keys, .text = text };
        self.len += 1;
    }

    /// A line for the keys bound to `actions`; none when nothing is bound to them.
    fn bound(self: *Help, table: *const binds.Table, actions: []const binds.Action, text: []const u8) bool {
        const keys = table.describe(&self.text[self.len], actions);
        if (keys.len == 0) return false;
        self.add(keys, text);
        return true;
    }

    /// The user's commands, as many as `room` lines in all allow, and then how many more.
    pub fn addCommands(self: *Help, table: *const commands.Table, room: usize) void {
        const limit = @min(room, max_help_lines);
        var count: usize = 0;
        var counting = table.iterator();
        while (counting.next()) |_| count += 1;
        var it = table.iterator();
        var shown: usize = 0;
        while (it.next()) |c| : (shown += 1) {
            // The last line that fits says how many are left, if any would be.
            if (self.len + 1 >= limit and count - shown > 1) break;
            if (self.len >= limit) break;
            self.add(binds.show(&self.text[self.len], c.combo), c.shown);
        }
        if (shown < count and self.len < limit) {
            const more = std.fmt.bufPrint(&self.text[self.len], "and {d} more commands", .{count - shown}) catch return;
            self.add("", more);
        }
    }

    /// The key help: keys on the left, what they do on the right, with room between them.
    pub fn fill(self: *Help, table: *const binds.Table, has: Has) void {
        self.len = 0;
        _ = self.bound(table, &.{ .scroll_up, .scroll_down }, "scroll back and forward");
        _ = self.bound(table, &.{ .scroll_top, .scroll_bottom }, "oldest line / newest line");
        self.add("Drag, left button", "select (copies on release)");
        if (has.right_click) {
            const click = "Right click / ";
            const copy = table.describe(self.text[self.len][click.len..], &.{.copy});
            @memcpy(self.text[self.len][0..click.len], click);
            self.add(self.text[self.len][0..if (copy.len == 0) click.len - 3 else click.len + copy.len], "copy the selection");
        } else _ = self.bound(table, &.{.copy}, "copy the selection");
        if (!self.bound(table, &.{.paste}, "paste (middle click too)")) self.add("Middle click", "paste");
        if (self.bound(table, &.{.copy_mode}, "copy mode, without a mouse:")) {
            self.add("", "  arrows move, v or V selects");
            self.add("", "  y copies, Esc leaves");
        }
        if (has.tty) {
            self.add("Alt+F1 to F12", "switch tty (Ctrl+Alt+F too)");
            self.add("Alt+Left / Right", "previous / next tty");
            self.add("Scroll Lock / Ctrl+Alt+Del", "hold output / reboot");
        }
        _ = self.bound(table, &.{.help}, "this help (any key closes)");
        if (has.blank) _ = self.bound(table, &.{.blank}, "blank the screen (any key wakes)");
        if (has.screenshot) _ = self.bound(table, &.{.screenshot}, "save a screenshot (PNG)");
        if (has.record) _ = self.bound(table, &.{.record}, "start or stop recording");
        if (has.webcam) _ = self.bound(table, &.{.webcam}, "webcam on or off");
        if (has.tty) _ = self.bound(table, &.{.drop_down}, "drop-down terminal (once logged in)");
        if (has.screens) _ = self.bound(table, &.{.next_screen}, "type on the next monitor");
        self.add("Settings", "dkconsole config tui");
    }
};

/// Which of the four colors a key combination gets.
fn helpTint(piece: []const u8) usize {
    if (std.mem.startsWith(u8, piece, "Ctrl+Alt")) return 0;
    if (std.mem.startsWith(u8, piece, "Ctrl+Shift")) return 1;
    if (std.mem.startsWith(u8, piece, "Shift")) return 2;
    return 3;
}

fn luminance(c: u32) f32 {
    const ch = struct {
        fn f(v: u32) f32 {
            const x = @as(f32, @floatFromInt(v)) / 255.0;
            return if (x <= 0.03928) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
        }
    }.f;
    return 0.2126 * ch((c >> 16) & 255) + 0.7152 * ch((c >> 8) & 255) + 0.0722 * ch(c & 255);
}

/// WCAG contrast ratio of two colors.
fn contrastRatio(a: u32, b: u32) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// `tint` when it reads on `bg` (contrast 4.5), otherwise the plain text color.
fn pickContrast(tint: u32, plain: u32, bg: u32) u32 {
    return if (contrastRatio(tint, bg) >= 4.5) tint else plain;
}

/// The key help, in the middle of the grid; nothing on a grid too small for it. `color` false
/// draws it in the text colour only.
pub fn drawHelp(frame: view.Frame, canvas: *const Canvas, has: Has, color: bool) void {
    const w: u32 = @min(frame.layout.cols, 2 + help_key_cols + help_gap + 33);
    var help: Help = .{};
    help.fill(&frame.settings.binds, has);
    help.addCommands(&frame.settings.commands, frame.layout.rows -| 4);
    const lines = help.lines[0..help.len];
    const h: u32 = @intCast(lines.len + 4);
    if (w < 40 or frame.layout.rows < h) return; // no room: a tiny screen shows nothing rather than a cut-off box
    const fg = render.pack(frame.colors.foreground);
    const bg = render.mix(render.pack(frame.colors.background), fg, 40);
    const col = (frame.layout.cols - w) / 2;
    const row = (frame.layout.rows - h) / 2;
    const title_fg = if (color) pickContrast(render.pack(frame.colors.palette[11]), fg, bg) else fg;
    // Keys are colored by their modifiers: Ctrl+Alt one color, Ctrl+Shift another, Shift a third,
    // the rest a fourth. A bare key after a slash (PageDown) takes the color before it.
    const tints = [4]u32{
        pickContrast(render.pack(frame.colors.palette[14]), fg, bg),
        pickContrast(render.pack(frame.colors.palette[10]), fg, bg),
        pickContrast(render.pack(frame.colors.palette[11]), fg, bg),
        pickContrast(render.pack(frame.colors.palette[13]), fg, bg),
    };
    var blanks: [max_help_lines + 2][]const u8 = undefined;
    @memset(&blanks, "");
    frame.renderer.drawPanel(canvas, frame.layout.origin_x, frame.layout.origin_y, col, row, w, blanks[0 .. lines.len + 2], fg, bg);
    const y0 = frame.layout.origin_y + (row + 1) * frame.renderer.cell_h;
    frame.renderer.drawText(canvas, frame.layout.origin_x, y0, col + 1, w - 2, "dkconsole keys", title_fg, bg);
    for (lines, 0..) |l, i| {
        const y = y0 + @as(u32, @intCast(i + 2)) * frame.renderer.cell_h;
        var x: u32 = col + 1;
        var tint: u32 = fg;
        var pieces = std.mem.splitSequence(u8, l.keys, " / ");
        var first = true;
        while (pieces.next()) |piece| : (first = false) {
            if (!first) {
                frame.renderer.drawText(canvas, frame.layout.origin_x, y, x, 3, " / ", fg, bg);
                x += 3;
            }
            if (color and (first or std.mem.indexOfScalar(u8, piece, '+') != null)) tint = tints[helpTint(piece)];
            frame.renderer.drawText(canvas, frame.layout.origin_x, y, x, @intCast(piece.len), piece, tint, bg);
            x += @intCast(piece.len);
        }
        frame.renderer.drawText(canvas, frame.layout.origin_x, y, col + 1 + help_key_cols + help_gap, w -| (2 + help_key_cols + help_gap), l.text, fg, bg);
    }
}

/// Shift, Ctrl, Alt, AltGr and Meta, which do not close the help box on their own.
pub fn isModifierKey(code: u16) bool {
    return switch (code) {
        29, 42, 54, 56, 97, 100, 125, 126 => true,
        else => false,
    };
}

/// Esc and Enter close the box about a command; other keys are typed as ever, since it can appear
/// while something is being written.
pub fn closesPopup(code: u16) bool {
    return code == 1 or code == 28 or code == 96;
}

test "help colors group the modifiers, and a color that does not read gives way to the text color" {
    try std.testing.expectEqual(@as(usize, 0), helpTint("Ctrl+Alt+H"));
    try std.testing.expectEqual(@as(usize, 1), helpTint("Ctrl+Shift+V"));
    try std.testing.expectEqual(@as(usize, 2), helpTint("Shift+F2"));
    try std.testing.expectEqual(@as(usize, 3), helpTint("Print Screen"));
    try std.testing.expect(contrastRatio(0xffffff, 0x000000) > 20);
    try std.testing.expectEqual(@as(u32, 0xcccccc), pickContrast(0x303030, 0xcccccc, 0x202020));
    try std.testing.expectEqual(@as(u32, 0x00ffff), pickContrast(0x00ffff, 0xcccccc, 0x202020));
}

test "help for a window leaves out the keys that only a console has" {
    const config = @import("config.zig");
    const settings = config.Settings.resolve(.{}, 1);
    var help: Help = .{};
    help.fill(&settings.binds, .{});
    const console_lines = help.len;
    help.fill(&settings.binds, .{ .tty = false, .blank = false, .screenshot = false, .right_click = false });
    for (help.lines[0..help.len]) |l| try std.testing.expect(std.mem.indexOf(u8, l.keys, "Right click") == null);
    try std.testing.expect(help.len + 4 <= console_lines);
    for (help.lines[0..help.len]) |l| try std.testing.expect(std.mem.indexOf(u8, l.text, "tty") == null);
}
