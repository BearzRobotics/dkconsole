// SPDX-License-Identifier: GPL-2.0-or-later
//! Drawing the terminal's cells into a dumb buffer with PSF bitmap fonts
//! (SPEC.md 5.11, *Display* and *Fonts*). It reads libghostty-vt's render
//! state, as dkde-term does, and writes XRGB8888 pixels; there is no
//! rasterizer, a glyph is a copy of bits.

const std = @import("std");
const vt = @import("ghostty-vt");
const psf = @import("psf.zig");
const symbols = @import("symbols.zig");
const ttf = @import("ttf.zig");
const Canvas = @import("canvas.zig").Canvas;

pub const Rgb = vt.color.RGB;

pub inline fn pack(c: Rgb) u32 {
    return (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
}

pub const Cursor = struct {
    x: u16,
    y: u16,
    style: enum { block, bar, underline, hollow },
    color: Rgb,
};

/// The codepoints of a cell's cluster to draw over its first one. A joiner or a skin tone starts
/// another whole picture, which these fonts cannot combine: only what comes before it is drawn.
fn overlaid(rest: []const u21) []const u21 {
    for (rest, 0..) |cp, i| {
        if (cp == 0x200D or (cp >= 0x1F3FB and cp <= 0x1F3FF)) return rest[0..i];
    }
    return rest;
}

pub const Renderer = struct {
    /// PSF fonts: the main font first unless `main_face`, then fallbacks.
    fonts: []const *const psf.Font,
    /// TrueType faces: the main font first if `main_face`, then fallbacks.
    faces: []const *ttf.Face = &.{},
    /// The main font is `faces[0]` rather than `fonts[0]`.
    main_face: bool = false,
    scale: u32,
    cell_w: u32,
    cell_h: u32,
    /// Bold text in colours 0 to 7 is drawn in 8 to 15.
    bold_bright: bool = true,
    /// A picture the size of the screen, already faded into the background colour; null for none.
    backdrop: ?[]const u32 = null,

    pub fn init(fonts: []const *const psf.Font, scale: u32) Renderer {
        return initMixed(fonts, &.{}, false, scale);
    }

    /// The main font sets the cell: `faces[0]` if `main_face`, else
    /// `fonts[0]`. A TrueType face is already sized in pixels, so `scale`
    /// applies to PSF only. Fallback faces must be as tall as the cell.
    pub fn initMixed(fonts: []const *const psf.Font, faces: []const *ttf.Face, main_face: bool, scale: u32) Renderer {
        if (main_face) return .{ .fonts = fonts, .faces = faces, .main_face = true, .scale = 1, .cell_w = faces[0].cell_w, .cell_h = faces[0].cell_h };
        const f = fonts[0];
        return .{ .fonts = fonts, .faces = faces, .scale = scale, .cell_w = f.width * scale, .cell_h = f.height * scale };
    }

    pub const Glyph = union(enum) {
        /// `x` and `y` place a glyph of another size in the cell, in font pixels.
        bitmap: struct { font: *const psf.Font, bitmap: []const u8, x: i32 = 0, y: i32 = 0, stretch: bool = false },
        coverage: []const u8,
        /// No font has it: `symbols.zig` draws it.
        drawn: u21,
    };

    pub fn glyphFor(self: *const Renderer, cp: u21, wide: bool, bold: bool) ?Glyph {
        // The main font's kind is searched first.
        if (self.main_face) {
            if (self.faceGlyph(cp, wide, bold)) |g| return g;
            // A blank glyph in the main face (a space) has no coverage: not "missing".
            if (self.faces[0].has(cp)) return null;
            return self.bitmapGlyph(cp) orelse self.lastGlyph(cp);
        }
        return self.bitmapGlyph(cp) orelse self.faceGlyph(cp, wide, bold) orelse self.lastGlyph(cp);
    }

    /// What no font of the cell's size has. Blocks are best drawn to measure; other marks are taken
    /// from a font of about the size before being drawn here.
    fn lastGlyph(self: *const Renderer, cp: u21) ?Glyph {
        if (symbols.isCellShape(cp)) return .{ .drawn = cp };
        return self.fittedGlyph(cp) orelse if (symbols.has(cp)) .{ .drawn = cp } else null;
    }

    fn faceGlyph(self: *const Renderer, cp: u21, wide: bool, bold: bool) ?Glyph {
        for (self.faces) |f| if (f.coverage(cp, wide, bold, self.cell_w)) |c| return .{ .coverage = c };
        return null;
    }

    fn bitmapGlyph(self: *const Renderer, cp: u21) ?Glyph {
        for (self.fonts) |f| {
            // Only fonts with the same cell size can share a grid.
            if (f.width * self.scale != self.cell_w or f.height * self.scale != self.cell_h) continue;
            if (f.lookup(cp)) |bm| return .{ .bitmap = .{ .font = f, .bitmap = bm } };
        }
        return null;
    }

    /// The last resort before the box: a glyph from a font of about the cell's size, such as the
    /// built-in 8x16 for a font 14 pixels tall. It is centred, moved up or down to keep its accent
    /// or tail if there is room for them, and cut where it still does not fit.
    fn fittedGlyph(self: *const Renderer, cp: u21) ?Glyph {
        const cell_w: i32 = @intCast(self.cell_w / self.scale);
        const cell_h: i32 = @intCast(self.cell_h / self.scale);
        for (self.fonts) |f| {
            const w: i32 = @intCast(f.width);
            const h: i32 = @intCast(f.height);
            // More than a third over or under would be unreadable, or a speck.
            if (w * 3 > cell_w * 4 or h * 3 > cell_h * 4 or w * 4 < cell_w * 3 or h * 4 < cell_h * 3) continue;
            const bm = f.lookup(cp) orelse continue;
            // Lines and blocks have to meet their neighbours: they are drawn to the cell's size.
            if (cp >= 0x2500 and cp <= 0x259F) return .{ .bitmap = .{ .font = f, .bitmap = bm, .stretch = true } };
            var first: i32 = h;
            var last: i32 = -1;
            var gy: u32 = 0;
            while (gy < f.height) : (gy += 1) {
                var gx: u32 = 0;
                while (gx < f.width) : (gx += 1) if (f.pixel(bm, gx, gy)) {
                    first = @min(first, @as(i32, @intCast(gy)));
                    last = @intCast(gy);
                    break;
                };
            }
            var y = @divFloor(cell_h - h, 2);
            if (last >= 0 and last - first < cell_h) y = std.math.clamp(y, -first, cell_h - 1 - last);
            return .{ .bitmap = .{ .font = f, .bitmap = bm, .x = @divFloor(cell_w - w, 2), .y = y } };
        }
        return null;
    }

    /// Whether a character with nothing to draw should get no "missing" box:
    /// some face has it, as an empty glyph.
    fn blank(self: *const Renderer, cp: u21) bool {
        for (self.faces) |f| if (f.has(cp)) return true;
        return false;
    }

    /// Colours of a cell after style, inverse, bold-as-bright and selection.
    pub const Colors = struct { fg: Rgb, bg: Rgb };

    pub fn cellColors(
        state: *const vt.RenderState,
        raw: vt.Cell,
        style: vt.Style,
        selected: bool,
        bold_bright: bool,
    ) Colors {
        const default_fg = state.colors.foreground;
        const default_bg = state.colors.background;
        var fg = default_fg;
        var bg = default_bg;
        switch (raw.content_tag) {
            .bg_color_palette => bg = state.colors.palette[raw.content.color_palette.data],
            .bg_color_rgb => bg = .{ .r = raw.content.color_rgb.r, .g = raw.content.color_rgb.g, .b = raw.content.color_rgb.b },
            else => {},
        }
        if (raw.style_id != 0) {
            fg = colorOf(state, style.fg_color, default_fg);
            bg = colorOf(state, style.bg_color, bg);
            if (bold_bright and style.flags.bold and style.fg_color == .palette and style.fg_color.palette < 8) {
                fg = state.colors.palette[style.fg_color.palette + 8];
            }
            if (style.flags.inverse) std.mem.swap(Rgb, &fg, &bg);
            if (style.flags.faint) fg = .{ .r = fg.r / 2 + bg.r / 2, .g = fg.g / 2 + bg.g / 2, .b = fg.b / 2 + bg.b / 2 };
        }
        if (selected) std.mem.swap(Rgb, &fg, &bg);
        return .{ .fg = fg, .bg = bg };
    }

    fn colorOf(state: *const vt.RenderState, c: vt.Style.Color, default: Rgb) Rgb {
        return switch (c) {
            .none => default,
            .palette => |i| state.colors.palette[i],
            .rgb => |v| v,
        };
    }

    fn cellCodepoint(raw: vt.Cell) u21 {
        return switch (raw.content_tag) {
            // The placeholder of a picture made of cells is not a character to draw.
            .codepoint, .codepoint_grapheme => if (raw.content.codepoint.data == 0x10EEEE) 0 else raw.content.codepoint.data,
            else => 0,
        };
    }

    /// Fill a rectangle, clipped to the buffer.
    pub fn fill(buf: *const Canvas, x: u32, y: u32, w: u32, h: u32, color: u32) void {
        if (x >= buf.width or y >= buf.height) return;
        const x1 = @min(buf.width, x + w);
        const y1 = @min(buf.height, y + h);
        var yy = y;
        while (yy < y1) : (yy += 1) @memset(buf.row(yy)[x..x1], color);
    }

    /// Draw one cell (or the first of two, for a wide character) at pixel (px, py).
    fn drawCell(
        self: *const Renderer,
        buf: *const Canvas,
        px: u32,
        py: u32,
        cp: u21,
        cells_wide: u32,
        fg: u32,
        bg: ?u32,
        flags: @FieldType(vt.Style, "flags"),
    ) void {
        const w = self.cell_w * cells_wide;
        if (bg) |color| fill(buf, px, py, w, self.cell_h, color);
        if (flags.invisible) return;

        const is_blank = cp == 0 or cp == ' ';
        if (!is_blank) {
            if (self.glyphFor(cp, cells_wide > 1, flags.bold)) |g| {
                switch (g) {
                    .bitmap => |b| if (b.stretch) self.blitStretched(buf, px, py, b.font, b.bitmap, fg, flags.bold) else self.blit(buf, px, py, b.font, b.bitmap, b.x, b.y, fg, flags.bold),
                    .coverage => |c| self.blend(buf, px, py, c, w, fg, bg),
                    .drawn => |d| symbols.draw(buf, px, py, w, self.cell_h, self.scale, d, fg),
                }
            } else if (!self.blank(cp)) self.box(buf, px, py, fg);
        }
        const s = self.scale;
        if (flags.underline != .none) fill(buf, px, py + (self.cell_h -| 2 * s), w, s, fg);
        if (flags.strikethrough) fill(buf, px, py + self.cell_h / 2, w, s, fg);
        if (flags.overline) fill(buf, px, py, w, s, fg);
    }

    /// Draws a further code point of a cell, an accent for one, over what is
    /// there. One no font has is left out: a box would hide the letter.
    fn drawMark(self: *const Renderer, buf: *const Canvas, px: u32, py: u32, cp: u21, cells_wide: u32, fg: u32, bold: bool) void {
        const w = self.cell_w * cells_wide;
        const glyph = self.glyphFor(cp, cells_wide > 1, bold) orelse return;
        switch (glyph) {
            .bitmap => |b| if (b.stretch) self.blitStretched(buf, px, py, b.font, b.bitmap, fg, bold) else self.blit(buf, px, py, b.font, b.bitmap, b.x, b.y, fg, bold),
            .coverage => |c| self.blend(buf, px, py, c, w, fg, null),
            .drawn => |d| symbols.draw(buf, px, py, w, self.cell_h, self.scale, d, fg),
        }
    }

    /// Mix `fg` over `bg` by an 8-bit coverage bitmap `w` pixels wide.
    /// A null `bg` mixes over the pixels already there.
    fn blend(self: *const Renderer, buf: *const Canvas, px: u32, py: u32, cov: []const u8, w: u32, fg: u32, bg: ?u32) void {
        var gy: u32 = 0;
        while (gy < self.cell_h) : (gy += 1) {
            const y = py + gy;
            if (y >= buf.height) return;
            const row = buf.row(y);
            const src = cov[gy * w ..][0..w];
            for (src, 0..) |c, gx| {
                if (c == 0) continue;
                const x = px + @as(u32, @intCast(gx));
                if (x >= buf.width) break;
                row[x] = if (c == 255) fg else mix(bg orelse row[x], fg, c);
            }
        }
    }

    /// A glyph scaled to fill the cell. A pixel is lit if any of those it stands for is, so that a
    /// line one pixel thick is never lost.
    fn blitStretched(self: *const Renderer, buf: *const Canvas, px: u32, py: u32, f: *const psf.Font, bitmap: []const u8, fg: u32, bold: bool) void {
        const s = self.scale;
        const w = self.cell_w / s;
        const h = self.cell_h / s;
        for (0..h) |dy| {
            const y0: u32 = @intCast(dy * f.height / h);
            const y1: u32 = @max(y0 + 1, @as(u32, @intCast((dy + 1) * f.height / h)));
            for (0..w) |dx| {
                var x0: u32 = @intCast(dx * f.width / w);
                const x1: u32 = @max(x0 + 1, @as(u32, @intCast((dx + 1) * f.width / w)));
                if (bold) x0 -|= 1;
                var on = false;
                for (y0..y1) |gy| for (x0..x1) |gx| {
                    on = on or f.pixel(bitmap, @intCast(gx), @intCast(gy));
                };
                if (on) fill(buf, px + @as(u32, @intCast(dx)) * s, py + @as(u32, @intCast(dy)) * s, s, s, fg);
            }
        }
    }

    fn blit(self: *const Renderer, buf: *const Canvas, px: u32, py: u32, f: *const psf.Font, bitmap: []const u8, at_x: i32, at_y: i32, fg: u32, bold: bool) void {
        const s = self.scale;
        var gy: u32 = 0;
        while (gy < f.height) : (gy += 1) {
            // A glyph placed by `fittedGlyph` is cut at the cell's edges.
            const down = @as(i32, @intCast(gy)) + at_y;
            if (down < 0 or down >= self.cell_h / s) continue;
            var sy: u32 = 0;
            while (sy < s) : (sy += 1) {
                const y = py + @as(u32, @intCast(down)) * s + sy;
                if (y >= buf.height) return;
                const row = buf.row(y);
                var gx: u32 = 0;
                while (gx < f.width) : (gx += 1) {
                    var on = f.pixel(bitmap, gx, gy);
                    // No bold font: smear the glyph one pixel to the right.
                    if (!on and bold and gx > 0) on = f.pixel(bitmap, gx - 1, gy);
                    if (!on) continue;
                    const across = @as(i32, @intCast(gx)) + at_x;
                    if (across < 0 or across >= self.cell_w / s) continue;
                    var sx: u32 = 0;
                    while (sx < s) : (sx += 1) {
                        const x = px + @as(u32, @intCast(across)) * s + sx;
                        if (x < buf.width) row[x] = fg;
                    }
                }
            }
        }
    }

    /// The box drawn for a character no font has.
    fn box(self: *const Renderer, buf: *const Canvas, px: u32, py: u32, fg: u32) void {
        const s = self.scale;
        const x0 = px + s;
        const y0 = py + 2 * s;
        const w = self.cell_w -| 2 * s;
        const h = self.cell_h -| 4 * s;
        if (w < 3 * s or h < 3 * s) return;
        fill(buf, x0, y0, w, s, fg);
        fill(buf, x0, y0 + h - s, w, s, fg);
        fill(buf, x0, y0, s, h, fg);
        fill(buf, x0 + w - s, y0, s, h, fg);
    }

    /// What of a row to paint. `all` is everything at once; the other three are the same in layers, so
    /// that pictures can go between them: the page's own background, then the cells that have a colour
    /// of their own, then the text and the cursor.
    pub const Pass = enum { all, base, backgrounds, text };

    /// The page's background in a rectangle: the picture behind the text where there is one, else
    /// the colour.
    fn page(self: *const Renderer, buf: *const Canvas, x: u32, y: u32, w: u32, h: u32, color: u32) void {
        const pixels = self.backdrop orelse return fill(buf, x, y, w, h, color);
        if (x >= buf.width or y >= buf.height) return;
        const x1 = @min(buf.width, x +| w);
        const y1 = @min(buf.height, y +| h);
        var yy = y;
        while (yy < y1) : (yy += 1) {
            const row = @as(usize, yy) * buf.width;
            @memcpy(buf.row(yy)[x..x1], pixels[row + x .. row + x1]);
        }
    }

    /// Draw row `y` completely: every cell, then the cursor if it is on this row.
    pub fn drawRow(
        self: *const Renderer,
        buf: *const Canvas,
        origin_x: u32,
        origin_y: u32,
        state: *const vt.RenderState,
        y: usize,
        cursor: ?Cursor,
    ) void {
        if (self.backdrop == null) return self.drawRowPass(buf, origin_x, origin_y, state, y, cursor, .all);
        // Cells with no colour of their own show the picture: that takes the layers, one by one.
        for ([_]Pass{ .base, .backgrounds, .text }) |pass| self.drawRowPass(buf, origin_x, origin_y, state, y, cursor, pass);
    }

    pub fn drawRowPass(
        self: *const Renderer,
        buf: *const Canvas,
        origin_x: u32,
        origin_y: u32,
        state: *const vt.RenderState,
        y: usize,
        cursor: ?Cursor,
        pass: Pass,
    ) void {
        const row_data = state.row_data.slice();
        const cells = row_data.items(.cells)[y];
        const selection = row_data.items(.selection)[y];
        const raws = cells.items(.raw);
        const graphemes = cells.items(.grapheme);
        const styles = cells.items(.style);
        const py = origin_y + @as(u32, @intCast(y)) * self.cell_h;
        const n = @min(raws.len, state.cols);

        // Margins at the sides of the grid carry the background colour too.
        const bg_default = pack(state.colors.background);
        if (pass == .all or pass == .base) {
            self.page(buf, 0, py, origin_x, self.cell_h, bg_default);
            self.page(buf, origin_x + @as(u32, @intCast(n)) * self.cell_w, py, buf.width, self.cell_h, bg_default);
        }
        if (pass == .base) return self.page(buf, origin_x, py, @as(u32, @intCast(n)) * self.cell_w, self.cell_h, bg_default);

        var x: usize = 0;
        while (x < n) : (x += 1) {
            const raw = raws[x];
            if (raw.wide == .spacer_tail or raw.wide == .spacer_head) continue;
            const style = if (raw.style_id != 0) styles[x] else vt.Style{};
            const sel = if (selection) |r| x >= r[0] and x <= r[1] else false;
            var colors = cellColors(state, raw, style, sel, self.bold_bright);
            const wide: u32 = if (raw.wide == .wide) 2 else 1;
            const cx = origin_x + @as(u32, @intCast(x)) * self.cell_w;
            if (pass == .backgrounds) {
                if (pack(colors.bg) != bg_default) fill(buf, cx, py, self.cell_w * wide, self.cell_h, pack(colors.bg));
                continue;
            }
            // A cursor on the second half of a wide character is shown on the whole of it.
            const is_cursor = if (cursor) |c| c.y == y and (c.x == x or (wide == 2 and c.x == x + 1)) else false;
            if (is_cursor and cursor.?.style == .block) {
                colors.bg = cursor.?.color;
                colors.fg = state.colors.background;
            }
            // In the text pass the background is already there; only a block cursor brings its own.
            const fill_bg = pass == .all or (is_cursor and cursor.?.style == .block);
            const cp = cellCodepoint(raw);
            self.drawCell(buf, cx, py, cp, wide, pack(colors.fg), if (fill_bg) pack(colors.bg) else null, style.flags);
            if (raw.content_tag == .codepoint_grapheme and cp != 0 and !style.flags.invisible) {
                for (overlaid(graphemes[x])) |mark| self.drawMark(buf, cx, py, mark, wide, pack(colors.fg), style.flags.bold);
            }
            if (is_cursor) {
                const cc = pack(cursor.?.color);
                const s = self.scale;
                switch (cursor.?.style) {
                    .block => {},
                    .bar => fill(buf, cx, py, 2 * s, self.cell_h, cc),
                    .underline => fill(buf, cx, py + (self.cell_h -| 2 * s), self.cell_w, 2 * s, cc),
                    .hollow => {
                        fill(buf, cx, py, self.cell_w, s, cc);
                        fill(buf, cx, py + self.cell_h - s, self.cell_w, s, cc);
                        fill(buf, cx, py, s, self.cell_h, cc);
                        fill(buf, cx + self.cell_w - s, py, s, self.cell_h, cc);
                    },
                }
            }
        }
    }

    /// Everything outside the grid: the margins above and below it.
    /// One line of text outside the grid, on pixel row `py`: `left` from the
    /// first of `cols` cells (starting at `origin_x`), `right` ending at the
    /// last, and the whole width of the screen in `bg`. Text that does not fit
    /// is cut off, `left` first.
    pub fn drawBar(self: *const Renderer, buf: *const Canvas, origin_x: u32, py: u32, cols: u32, left: []const u8, right: []const u8, fg: u32, bg: u32) void {
        fill(buf, 0, py, buf.width, self.cell_h, bg);
        // A cell of space at each end, so the host name and the AM/PM are not against the screen's edge.
        const pad: u32 = if (cols >= 8) 1 else 0;
        const inner = cols - 2 * pad;
        const right_cells = @min(inner, cellCount(right));
        const right_at = pad + inner - right_cells;
        self.drawText(buf, origin_x, py, pad, if (right_cells == 0) inner else right_at -| pad -| 1, left, fg, bg);
        self.drawText(buf, origin_x, py, right_at, right_cells, right, fg, bg);
    }

    /// `text` in single cells from column `first`, at most `room` of them.
    pub fn drawText(self: *const Renderer, buf: *const Canvas, origin_x: u32, py: u32, first: u32, room: u32, text: []const u8, fg: u32, bg: u32) void {
        var i: usize = 0;
        var n: u32 = 0;
        while (i < text.len and n < room) : (n += 1) {
            const cp = nextCodepoint(text, &i);
            self.drawCell(buf, origin_x + (first + n) * self.cell_w, py, cp, 1, fg, bg, .{});
        }
    }

    /// A box of text lines at cell (`col`, `row`) of the grid whose top-left pixel is (`origin_x`, `origin_y`),
    /// `cols` cells wide with a cell of space on each side: `bg` for the box and `fg` for the text. A line
    /// that does not fit is cut off.
    pub fn drawPanel(self: *const Renderer, buf: *const Canvas, origin_x: u32, origin_y: u32, col: u32, row: u32, cols: u32, lines: []const []const u8, fg: u32, bg: u32) void {
        const x = origin_x + col * self.cell_w;
        // One line of space above and below.
        fill(buf, x, origin_y + row * self.cell_h, cols * self.cell_w, (@as(u32, @intCast(lines.len)) + 2) * self.cell_h, bg);
        for (lines, 0..) |line, i| {
            self.drawText(buf, origin_x, origin_y + (row + 1 + @as(u32, @intCast(i))) * self.cell_h, col + 1, cols -| 2, line, fg, bg);
        }
    }

    pub fn drawMargins(self: *const Renderer, buf: *const Canvas, origin_y: u32, rows: u32, bg: u32) void {
        self.page(buf, 0, 0, buf.width, origin_y, bg);
        const below = origin_y + rows * self.cell_h;
        if (below < buf.height) self.page(buf, 0, below, buf.width, buf.height - below, bg);
    }
};

/// `bg` toward `fg` by `a`/255, per channel.
pub inline fn mix(bg: u32, fg: u32, a: u8) u32 {
    const al: u32 = a;
    const inv = 255 - al;
    const r = (((bg >> 16) & 255) * inv + ((fg >> 16) & 255) * al + 127) / 255;
    const g = (((bg >> 8) & 255) * inv + ((fg >> 8) & 255) * al + 127) / 255;
    const b = ((bg & 255) * inv + (fg & 255) * al + 127) / 255;
    return (r << 16) | (g << 8) | b;
}

/// How the bytes of a decoded image are laid out, per pixel.
pub const PixelFormat = enum {
    rgb,
    rgba,
    gray,
    gray_alpha,

    fn bytes(self: PixelFormat) usize {
        return switch (self) {
            .gray => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

/// The rectangle of the screen a picture may be drawn in.
pub const Clip = struct { x: u32, y: u32, w: u32, h: u32 };

/// Draws the part (`sx`, `sy`, `sw` by `sh`) of a `width` by `height` picture into the
/// `dw` by `dh` rectangle whose top-left corner is (`dx`, `dy`), which may be partly outside
/// `clip`: only what is inside is drawn. Nearest-pixel scaling, with transparency blended over
/// what is there.
pub fn drawImage(
    buf: *const Canvas,
    clip: Clip,
    dx: i32,
    dy: i32,
    dw: u32,
    dh: u32,
    data: []const u8,
    format: PixelFormat,
    width: u32,
    height: u32,
    sx: u32,
    sy: u32,
    sw: u32,
    sh: u32,
) void {
    if (dw == 0 or dh == 0 or sw == 0 or sh == 0 or width == 0 or height == 0) return;
    const bpp = format.bytes();
    if (data.len < @as(usize, width) * height * bpp) return;
    const x0: i64 = @max(dx, @as(i32, @intCast(@min(clip.x, std.math.maxInt(i32)))));
    const y0: i64 = @max(dy, @as(i32, @intCast(@min(clip.y, std.math.maxInt(i32)))));
    const x1: i64 = @min(@as(i64, dx) + dw, @min(@as(i64, clip.x) + clip.w, buf.width));
    const y1: i64 = @min(@as(i64, dy) + dh, @min(@as(i64, clip.y) + clip.h, buf.height));
    var y = y0;
    while (y < y1) : (y += 1) {
        const v: u64 = @min(sy + (@as(u64, @intCast(y - dy)) * sh) / dh, height - 1);
        const row = buf.row(@intCast(y));
        var x = x0;
        while (x < x1) : (x += 1) {
            const u: u64 = @min(sx + (@as(u64, @intCast(x - dx)) * sw) / dw, width - 1);
            const px = data[(v * width + u) * bpp ..][0..bpp];
            const r: u32, const g: u32, const b: u32, const a: u32 = switch (format) {
                .rgb => .{ px[0], px[1], px[2], 255 },
                .rgba => .{ px[0], px[1], px[2], px[3] },
                .gray => .{ px[0], px[0], px[0], 255 },
                .gray_alpha => .{ px[0], px[0], px[0], px[1] },
            };
            const slot = &row[@intCast(x)];
            slot.* = if (a == 255) (r << 16) | (g << 8) | b else if (a == 0) slot.* else mix(slot.*, (r << 16) | (g << 8) | b, @intCast(a));
        }
    }
}

/// Fills `out` (`w` x `h` pixels) with an RGBA picture scaled to cover it, the overflow cut off
/// evenly, faded into `bg`: `opacity` percent of the picture shows through.
pub fn coverBackdrop(out: []u32, w: u32, h: u32, rgba: []const u8, sw: usize, sh: usize, bg: u32, opacity: u32) void {
    if (w == 0 or h == 0 or sw == 0 or sh == 0 or out.len < @as(usize, w) * h or rgba.len / 4 / sw < sh) return @memset(out, bg);
    // The part of the picture with the screen's shape.
    var cw: u64 = sw;
    var ch: u64 = sh;
    if (@as(u64, sw) * h > @as(u64, sh) * w) cw = @max(1, @as(u64, sh) * w / h) else ch = @max(1, @as(u64, sw) * h / w);
    const x0 = (sw - cw) / 2;
    const y0 = (sh - ch) / 2;
    // Shrinking averages up to 4x4 points of what each screen pixel stands for.
    const nx: u64 = std.math.clamp(cw / w, 1, 4);
    const ny: u64 = std.math.clamp(ch / h, 1, 4);
    const strength = @min(opacity, 100);
    for (0..h) |y| {
        for (0..w) |x| {
            var sum = [4]u64{ 0, 0, 0, 0 };
            for (0..ny) |j| {
                const v = y0 + (y * ny + j) * ch / (h * ny);
                for (0..nx) |i| {
                    const u = x0 + (x * nx + i) * cw / (w * nx);
                    const px = rgba[(v * sw + u) * 4 ..][0..4];
                    for (&sum, px) |*s, c| s.* += c;
                }
            }
            const n = nx * ny;
            const color: u32 = @intCast(((sum[0] / n) << 16) | ((sum[1] / n) << 8) | (sum[2] / n));
            const alpha: u8 = @intCast(sum[3] / n * strength / 100);
            out[y * w + x] = mix(bg, color, alpha);
        }
    }
}

/// A 12x19 arrow, one bit per pixel: bit set means white, with a black outline
/// where `outline` has it.
pub const pointer_w = 12;
pub const pointer_h = 19;
const pointer_rows = [pointer_h]u16{
    0b100000000000, 0b110000000000, 0b111000000000, 0b111100000000,
    0b111110000000, 0b111111000000, 0b111111100000, 0b111111110000,
    0b111111111000, 0b111111111100, 0b111111000000, 0b110111100000,
    0b100111100000, 0b000011110000, 0b000011110000, 0b000001111000,
    0b000001111000, 0b000000110000, 0b000000000000,
};

/// Draw the pointer with its tip at (x, y).
/// The next code point of `text` at `i.*`, moving `i` past it; a byte that
/// is not valid UTF-8 comes out as `?`.
fn nextCodepoint(text: []const u8, i: *usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[i.*]) catch {
        i.* += 1;
        return '?';
    };
    if (i.* + len > text.len) {
        i.* = text.len;
        return '?';
    }
    const cp = std.unicode.utf8Decode(text[i.*..][0..len]) catch {
        i.* += 1;
        return '?';
    };
    i.* += len;
    return cp;
}

fn cellCount(text: []const u8) u32 {
    var i: usize = 0;
    var n: u32 = 0;
    while (i < text.len) : (n += 1) _ = nextCodepoint(text, &i);
    return n;
}

/// Where the thumb of a scroll bar goes in a track `track_h` pixels tall, for a
/// history of `total` rows of which `len` are shown from row `offset`. Null when
/// everything fits, so there is nothing to scroll.
pub const Thumb = struct { y: u32, h: u32 };

pub fn thumbFor(total: usize, offset: usize, len: usize, track_h: u32) ?Thumb {
    if (total <= len or len == 0 or track_h == 0) return null;
    // At least 8 pixels (or the whole track) so a long history leaves something to see.
    const want: u64 = @as(u64, track_h) * len / total;
    const h: u32 = @intCast(@min(@as(u64, track_h), @max(want, @min(track_h, 8))));
    const max_offset = total - len;
    const at: u64 = @as(u64, track_h - h) * @min(offset, max_offset) / max_offset;
    return .{ .y = @intCast(at), .h = h };
}

/// The row of the history the top of the screen should show when the pointer is
/// at `y` pixels down a track `track_h` tall, the middle of the thumb under it.
pub fn rowAt(total: usize, len: usize, y: u32, track_h: u32) usize {
    if (total <= len or track_h == 0) return 0;
    const max_offset: u64 = total - len;
    return @intCast(@min(max_offset, @as(u64, y) * max_offset / track_h));
}

/// A scroll bar: a faint track with a brighter thumb on it.
pub fn drawScrollbar(buf: *const Canvas, x: u32, y: u32, w: u32, h: u32, thumb: Thumb, track_color: u32, thumb_color: u32) void {
    Renderer.fill(buf, x, y, w, h, track_color);
    Renderer.fill(buf, x, y + thumb.y, w, thumb.h, thumb_color);
}

pub fn drawPointer(buf: *const Canvas, x: u32, y: u32) void {
    for (pointer_rows, 0..) |bits, j| {
        const yy = y + @as(u32, @intCast(j));
        if (yy >= buf.height) break;
        const row = buf.row(yy);
        var i: u32 = 0;
        while (i < pointer_w) : (i += 1) {
            const shift: u4 = @intCast(pointer_w - 1 - i);
            const on = bits >> shift & 1 != 0;
            // Black outline: any set neighbour to the left or right of an unset bit.
            const left = i > 0 and (bits >> (shift + 1)) & 1 != 0;
            const right = i + 1 < pointer_w and (bits >> (shift -| 1)) & 1 != 0 and shift > 0;
            const xx = x + i;
            if (xx >= buf.width) break;
            if (on) {
                row[xx] = 0xFFFFFF;
            } else if (left or right) row[xx] = 0x000000;
        }
    }
}

// ---- tests ---------------------------------------------------------------------

const testing = std.testing;

test "scroll bar thumb" {
    // Nothing to scroll.
    try testing.expect(thumbFor(24, 0, 24, 400) == null);
    try testing.expect(thumbFor(10, 0, 24, 400) == null);
    // 24 rows of 2424: a thumb 1% of the track, but never under 8 pixels.
    const top = thumbFor(2424, 0, 24, 400).?;
    try testing.expectEqual(@as(u32, 0), top.y);
    try testing.expectEqual(@as(u32, 8), top.h);
    // At the bottom the thumb ends at the end of the track.
    const bottom = thumbFor(2424, 2400, 24, 400).?;
    try testing.expectEqual(@as(u32, 400), bottom.y + bottom.h);
    // Half the history shown: half the track, at the start.
    const half = thumbFor(48, 0, 24, 400).?;
    try testing.expectEqual(@as(u32, 200), half.h);
    // An offset past the end is the end.
    try testing.expectEqual(bottom.y, thumbFor(2424, 9999, 24, 400).?.y);
}

test "pointer position to history row" {
    try testing.expectEqual(@as(usize, 0), rowAt(2424, 24, 0, 400));
    try testing.expectEqual(@as(usize, 1200), rowAt(2424, 24, 200, 400));
    try testing.expectEqual(@as(usize, 2400), rowAt(2424, 24, 400, 400));
    try testing.expectEqual(@as(usize, 2400), rowAt(2424, 24, 9999, 400));
    try testing.expectEqual(@as(usize, 0), rowAt(10, 24, 100, 400));
}
const termcore = @import("termcore");

test "a letter the font lacks is fitted from a built-in font of nearly its size" {
    const a = testing.allocator;
    var spare = try psf.Font.parse(a, psf.builtin_data[0].data);
    defer spare.deinit(a);
    // A PSF1 font 14 tall, as CyrAsia-Terminus14 is, with no table: it has only code points 0 to 255.
    var small: [4 + 256 * 14]u8 = @splat(0);
    small[0..4].* = .{ 0x36, 0x04, 0, 14 };
    var main = try psf.Font.parse(a, &small);
    defer main.deinit(a);
    const fonts = [_]*const psf.Font{ &main, &spare };
    const r = Renderer.init(&fonts, 2);
    const fitted = r.glyphFor(0x0160, false, false).?.bitmap;
    try testing.expectEqual(@as(*const psf.Font, &spare), fitted.font);
    // All of its ink is inside the 14 rows.
    var gy: u32 = 0;
    while (gy < 16) : (gy += 1) {
        for (0..8) |gx| if (spare.pixel(fitted.bitmap, @intCast(gx), gy)) {
            const down = @as(i32, @intCast(gy)) + fitted.y;
            try testing.expect(down >= 0 and down < 14);
        };
    }
    // A font twice the height of the cell is not squeezed in: that stays a box.
    var tiny: [4 + 256 * 8]u8 = @splat(0);
    tiny[0..4].* = .{ 0x36, 0x04, 0, 8 };
    var eight = try psf.Font.parse(a, &tiny);
    defer eight.deinit(a);
    const low = [_]*const psf.Font{ &eight, &spare };
    try testing.expect(Renderer.init(&low, 1).glyphFor(0x0160, false, false) == null);
}

test "borrowed lines meet each other, in a smaller cell and a taller one" {
    const a = testing.allocator;
    var spare = try psf.Font.parse(a, psf.builtin_data[0].data);
    defer spare.deinit(a);
    for ([_]u8{ 14, 18 }) |height| {
        var data: [4 + 256 * 18]u8 = @splat(0);
        data[0..4].* = .{ 0x36, 0x04, 0, height };
        var main = try psf.Font.parse(a, data[0 .. 4 + 256 * @as(usize, height)]);
        defer main.deinit(a);
        const fonts = [_]*const psf.Font{ &main, &spare };
        const r = Renderer.init(&fonts, 1);
        var buf = try fakeBuffer(a, 8, height);
        defer a.free(buf.pixels);
        // The rows lit in the right-hand column are where the line to the right goes.
        var joins: [4]u32 = @splat(0);
        for ([_]u21{ 0x2500, 0x250C, 0x2514, 0x253C }, &joins) |cp, *rows| {
            @memset(buf.pixels, 0);
            const g = r.glyphFor(cp, false, false).?.bitmap;
            try testing.expect(g.stretch);
            r.blitStretched(&buf, 0, 0, g.font, g.bitmap, 0xffffff, false);
            for (0..height) |y| if (buf.row(@intCast(y))[7] != 0) {
                rows.* |= @as(u32, 1) << @intCast(y);
            };
            try testing.expect(rows.* != 0);
        }
        for (joins) |rows| try testing.expectEqual(joins[0], rows);
        // An upright line reaches both edges of the cell.
        @memset(buf.pixels, 0);
        const upright = r.glyphFor(0x2502, false, false).?.bitmap;
        r.blitStretched(&buf, 0, 0, upright.font, upright.bitmap, 0xffffff, false);
        for ([_]u32{ 0, height - 1 }) |y| try testing.expect(std.mem.indexOfScalar(u32, buf.row(y), 0xffffff) != null);
    }
}

/// A buffer in ordinary memory, for drawing without a display.
fn fakeBuffer(a: std.mem.Allocator, w: u32, h: u32) !Canvas {
    const bytes = try a.alignedAlloc(u8, .@"4", w * h * 4);
    @memset(bytes, 0);
    return .{ .handle = 0, .fb_id = 0, .pitch = w * 4, .size = bytes.len, .width = w, .height = h, .pixels = bytes };
}

fn drawScreen(a: std.mem.Allocator, input: []const u8, cols: u16, rows: u16, scale: u32) !struct { buf: Canvas, r: Renderer, font: *psf.Font } {
    const font = try a.create(psf.Font);
    font.* = try psf.Font.parse(a, psf.builtin_data[0].data);
    const fonts = try a.alloc(*const psf.Font, 1);
    fonts[0] = font;
    const r = Renderer.init(fonts, scale);

    var io: vt.TinyIo = .init;
    var term = try vt.Terminal.init(io.io(), a, .{
        .cols = cols,
        .rows = rows,
        .colors = try termcore.glue.terminalColors(a, termcore.schemes.scheme("campbell")),
    });
    defer term.deinit(a);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice(input);

    var state: vt.RenderState = .empty;
    defer state.deinit(a);
    try state.update(a, &term);

    const buf = try fakeBuffer(a, cols * r.cell_w, rows * r.cell_h);
    for (0..rows) |y| r.drawRow(&buf, 0, 0, &state, y, null);
    return .{ .buf = buf, .r = r, .font = font };
}

fn countPixels(buf: *const Canvas, x0: u32, y0: u32, w: u32, h: u32, color: u32) u32 {
    var n: u32 = 0;
    var y = y0;
    while (y < y0 + h) : (y += 1) {
        for (buf.row(y)[x0 .. x0 + w]) |p| {
            if (p == color) n += 1;
        }
    }
    return n;
}

test "text is drawn in the colours the escape sequences ask for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const red = pack(termcore.glue.rgb(termcore.schemes.scheme("campbell").ansi[1]));
    const bg = pack(termcore.glue.rgb(termcore.schemes.scheme("campbell").background));
    const s = try drawScreen(a, "\x1b[31mA\x1b[0m B", 10, 2, 1);
    // Cell 0 is a red 'A' on the background; cell 2 is a default-colour 'B'.
    try testing.expect(countPixels(&s.buf, 0, 0, 8, 16, red) > 10);
    try testing.expect(countPixels(&s.buf, 0, 0, 8, 16, bg) > 40);
    try testing.expectEqual(@as(u32, 0), countPixels(&s.buf, 16, 0, 8, 16, red));
    // The empty second row is all background.
    try testing.expectEqual(@as(u32, 8 * 16), countPixels(&s.buf, 0, 16, 8, 16, bg));
}

test "drawImage scales, clips and blends" {
    const a = testing.allocator;
    var buf = try fakeBuffer(a, 16, 8);
    defer a.free(buf.pixels);
    Renderer.fill(&buf, 0, 0, 16, 8, 0x000000);
    // 2x1 picture: a red pixel and a green one, drawn 8 wide and 2 tall at (4, 2).
    const pic = [_]u8{ 255, 0, 0, 0, 255, 0 };
    const all: Clip = .{ .x = 0, .y = 0, .w = 16, .h = 8 };
    drawImage(&buf, all, 4, 2, 8, 2, &pic, .rgb, 2, 1, 0, 0, 2, 1);
    try testing.expectEqual(@as(u32, 0xFF0000), buf.row(2)[4]);
    try testing.expectEqual(@as(u32, 0xFF0000), buf.row(2)[7]);
    try testing.expectEqual(@as(u32, 0x00FF00), buf.row(3)[8]);
    try testing.expectEqual(@as(u32, 0), buf.row(4)[4]); // below it
    try testing.expectEqual(@as(u32, 0), buf.row(2)[3]); // left of it

    // Partly above and left of the clip: only the inside is drawn.
    Renderer.fill(&buf, 0, 0, 16, 8, 0);
    const box: Clip = .{ .x = 6, .y = 2, .w = 4, .h = 3 };
    drawImage(&buf, box, 4, 0, 8, 8, &pic, .rgb, 2, 1, 0, 0, 2, 1);
    try testing.expectEqual(@as(u32, 0), buf.row(2)[5]);
    try testing.expectEqual(@as(u32, 0xFF0000), buf.row(2)[6]);
    try testing.expectEqual(@as(u32, 0), buf.row(5)[6]);
    try testing.expectEqual(@as(u32, 0), buf.row(2)[10]);

    // Transparency: a half-transparent white over black is grey; a clear pixel changes nothing.
    Renderer.fill(&buf, 0, 0, 16, 8, 0);
    const glass = [_]u8{ 255, 255, 255, 128, 255, 255, 255, 0 };
    drawImage(&buf, all, 0, 0, 2, 1, &glass, .rgba, 2, 1, 0, 0, 2, 1);
    try testing.expect(buf.row(0)[0] & 0xFF >= 0x7F and buf.row(0)[0] & 0xFF <= 0x81);
    try testing.expectEqual(@as(u32, 0), buf.row(0)[1]);
    // A picture shorter than it claims, and a zero size, draw nothing and do not crash.
    drawImage(&buf, all, 0, 0, 2, 1, glass[0..3], .rgba, 2, 1, 0, 0, 2, 1);
    drawImage(&buf, all, 0, 0, 0, 1, &glass, .rgba, 2, 1, 0, 0, 2, 1);
    // Gray and gray-alpha pictures.
    Renderer.fill(&buf, 0, 0, 16, 8, 0);
    drawImage(&buf, all, 0, 0, 1, 1, &[_]u8{200}, .gray, 1, 1, 0, 0, 1, 1);
    try testing.expectEqual(@as(u32, 0xC8C8C8), buf.row(0)[0]);
}

test "scale 2 doubles every pixel" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fg = pack(termcore.glue.rgb(termcore.schemes.scheme("campbell").foreground));
    const one = try drawScreen(a, "W", 4, 1, 1);
    const two = try drawScreen(a, "W", 4, 1, 2);
    const n1 = countPixels(&one.buf, 0, 0, 8, 16, fg);
    const n2 = countPixels(&two.buf, 0, 0, 16, 32, fg);
    try testing.expectEqual(n1 * 4, n2);
}

test "a character no font has is drawn as a box, and inverse swaps colours" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fg = pack(termcore.glue.rgb(termcore.schemes.scheme("campbell").foreground));
    const bg = pack(termcore.glue.rgb(termcore.schemes.scheme("campbell").background));
    const boxed = try drawScreen(a, "\u{10FFFD}", 4, 1, 1);
    try testing.expect(countPixels(&boxed.buf, 0, 0, 8, 16, fg) > 10);
    const inv = try drawScreen(a, "\x1b[7m ", 4, 1, 1);
    try testing.expectEqual(@as(u32, 8 * 16), countPixels(&inv.buf, 0, 0, 8, 16, fg));
    try testing.expectEqual(@as(u32, 0), countPixels(&inv.buf, 0, 0, 8, 16, bg));
}

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fread(buf: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
extern fn fclose(f: *anyopaque) c_int;

// The built-in font has no combining marks, so this needs a TrueType one.
test "a combining mark is drawn over its letter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file = fopen("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", "rb") orelse return error.SkipZigTest;
    defer _ = fclose(file);
    const bytes = try a.alloc(u8, 4 << 20);
    var face = try ttf.Face.init(a, bytes[0..fread(bytes.ptr, 1, bytes.len, file)], 32);
    var faces = [_]*ttf.Face{&face};
    const r = Renderer.initMixed(&.{}, &faces, true, 1);

    var pixels: [2]u32 = undefined;
    for ([_][]const u8{ "e", "e\u{301}" }, &pixels) |input, *count| {
        var io: vt.TinyIo = .init;
        var term = try vt.Terminal.init(io.io(), a, .{ .cols = 4, .rows = 1, .colors = try termcore.glue.terminalColors(a, termcore.schemes.scheme("campbell")) });
        // In tests the terminal's pages come from the leak-checking allocator.
        defer term.deinit(a);
        var stream = term.vtStream();
        defer stream.deinit();
        stream.nextSlice(input);
        var state: vt.RenderState = .empty;
        defer state.deinit(a);
        try state.update(a, &term);
        const buf = try fakeBuffer(a, 4 * r.cell_w, r.cell_h);
        r.drawRow(&buf, 0, 0, &state, 0, null);
        const bg = pack(state.colors.background);
        // Everything in the first cell that is not background.
        count.* = r.cell_w * r.cell_h - countPixels(&buf, 0, 0, r.cell_w, r.cell_h, bg);
    }
    try testing.expect(pixels[1] > pixels[0] + 3);
}

test "a joined emoji draws its first picture only, accents are kept" {
    try std.testing.expectEqual(@as(usize, 0), overlaid(&.{ 0x200D, 0x1F469 }).len);
    try std.testing.expectEqual(@as(usize, 0), overlaid(&.{0x1F3FD}).len);
    try std.testing.expectEqual(@as(usize, 2), overlaid(&.{ 0x301, 0x308 }).len);
}

test "a background picture covers the screen and fades into the colour" {
    // Two pixels side by side, red and blue, onto a square: the middle half is cut out and stretched.
    const rgba = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 255 };
    var out: [4]u32 = undefined;
    coverBackdrop(&out, 2, 2, &rgba, 2, 1, 0x000000, 100);
    try std.testing.expect(out[0] == out[2] and out[1] == out[3]);
    coverBackdrop(&out, 2, 1, &rgba, 2, 1, 0x000000, 100);
    try std.testing.expectEqual([2]u32{ 0xFF0000, 0x0000FF }, out[0..2].*);
    coverBackdrop(&out, 2, 1, &rgba, 2, 1, 0x102030, 0);
    try std.testing.expectEqual([2]u32{ 0x102030, 0x102030 }, out[0..2].*);
}
