// SPDX-License-Identifier: GPL-2.0-or-later
//! The selection, by mouse and by the keyboard's copy mode. It works on the terminal alone: where
//! the copied text goes, and what is repainted, are the caller's business.

const std = @import("std");
const vt = @import("ghostty-vt");

/// Where a selection started: a pin the terminal keeps pointing at the same
/// text while output, scrolling and resizing move it.
const Anchor = struct {
    key: @FieldType(vt.Terminal, "screens").Key,
    /// Changes if the screen is destroyed, taking its pins with it.
    generation: usize,
    pin: *vt.Pin,
};

/// What a key in copy mode came to. On `copy` take `text` first; then, as on `leave`, call `end`.
pub const Outcome = enum { stay, copy, leave };

pub const Selector = struct {
    /// Keyboard copy mode: a cursor (x, y in the visible rows) that the keys move; `v` starts a
    /// selection there, `y` or Enter copies it.
    copy_mode: bool = false,
    x: u16 = 0,
    y: u16 = 0,
    marked: bool = false,
    lines: bool = false,
    anchor: ?Anchor = null,

    fn pinAt(term: *vt.Terminal, x: u16, y: u16) ?vt.Pin {
        return term.screens.active.pages.pin(.{ .viewport = .{ .x = x, .y = y } });
    }

    /// Enters copy mode at the program's own cursor, if that is in view, else at the bottom.
    pub fn start(self: *Selector, term: *vt.Terminal, cursor: ?struct { x: usize, y: usize }) void {
        self.copy_mode = true;
        self.marked = false;
        self.lines = false;
        term.screens.active.clearSelection();
        self.dropAnchor(term);
        if (cursor) |pos| {
            self.x = @intCast(@min(pos.x, term.cols - 1));
            self.y = @intCast(@min(pos.y, term.rows - 1));
        } else {
            self.x = 0;
            self.y = @intCast(term.rows - 1);
        }
    }

    /// Leaves copy mode and takes its highlight away.
    pub fn end(self: *Selector, term: *vt.Terminal) void {
        term.screens.active.clearSelection();
        self.dropAnchor(term);
        self.copy_mode = false;
        self.marked = false;
    }

    /// For a change that makes the cells mean something else, such as a new size: copy mode ends,
    /// and a drag under way is forgotten. A selection already made stays.
    pub fn cancel(self: *Selector, term: *vt.Terminal) void {
        if (self.copy_mode) term.screens.active.clearSelection(); // or its highlight stays
        self.copy_mode = false;
        self.marked = false;
        self.dropAnchor(term);
    }

    /// The character at a cell, or a space.
    fn char(term: *vt.Terminal, x: u16, y: u16) u21 {
        var pin = pinAt(term, x, y) orelse return ' ';
        // The second half of a wide character belongs to its word.
        if (x > 0 and pin.rowAndCell().cell.wide == .spacer_tail) pin = pinAt(term, x - 1, y) orelse return ' ';
        const cp = pin.rowAndCell().cell.codepoint();
        return if (cp == 0) ' ' else cp;
    }

    fn update(self: *Selector, term: *vt.Terminal) void {
        const screen = term.screens.active;
        if (!self.marked) return screen.clearSelection();
        const here = pinAt(term, self.x, self.y) orelse return;
        var anchor = self.anchorPin(term) orelse return screen.clearSelection();
        var last = here;
        if (self.lines) {
            if (anchor.before(last)) {
                anchor.x = 0;
                last.x = @intCast(term.cols - 1);
            } else {
                anchor.x = @intCast(term.cols - 1);
                last.x = 0;
            }
        }
        screen.select(vt.Selection.init(anchor, last, false)) catch return;
    }

    /// Moves the cursor by a row, scrolling the history when it is at the edge of the screen.
    fn row(self: *Selector, term: *vt.Terminal, delta: i32) void {
        if (delta < 0) {
            if (self.y > 0) self.y -= 1 else term.scrollViewport(.{ .delta = -1 });
        } else {
            if (self.y + 1 < term.rows) self.y += 1 else term.scrollViewport(.{ .delta = 1 });
        }
    }

    /// A key in copy mode, by its evdev code (see `usCode`).
    pub fn key(self: *Selector, term: *vt.Terminal, code: u16, shift: bool) Outcome {
        const cols: u16 = @intCast(term.cols);
        switch (code) {
            1, 16 => return .leave, // Esc, q
            28, 21 => return .copy, // Enter, y
            103, 37 => self.row(term, -1), // up, k
            108, 36 => self.row(term, 1), // down, j
            105, 35 => self.x -|= 1, // left, h
            106, 38 => self.x = @min(self.x + 1, cols - 1), // right, l
            104 => term.scrollViewport(.{ .delta = -@as(isize, @intCast(term.rows)) + 1 }), // PageUp
            109 => term.scrollViewport(.{ .delta = @as(isize, @intCast(term.rows)) - 1 }), // PageDown
            102 => self.x = 0, // Home: start of the row
            107 => { // End: end of the text on the row
                var x: u16 = cols - 1;
                while (x > 0 and char(term, x, self.y) == ' ') x -= 1;
                self.x = x;
            },
            17 => self.wordForward(term), // w
            48 => self.wordBack(term), // b
            47, 57 => { // v, Space: start (or stop) a selection; V: whole lines
                if (code == 47 and shift) {
                    self.lines = true;
                    self.marked = true;
                    if (pinAt(term, self.x, self.y)) |pin| self.setAnchor(term, pin);
                } else if (self.marked and !self.lines) {
                    self.marked = false;
                    self.dropAnchor(term);
                } else {
                    self.lines = false;
                    self.marked = true;
                    if (pinAt(term, self.x, self.y)) |pin| self.setAnchor(term, pin);
                }
            },
            else => {},
        }
        self.update(term);
        return .stay;
    }

    fn wordForward(self: *Selector, term: *vt.Terminal) void {
        const cols: u16 = @intCast(term.cols);
        // Past the rest of this word, then the blanks, onto the next word (the next row at the end).
        var x = self.x;
        var y = self.y;
        var guard: u32 = 0;
        var in_word = char(term, x, y) != ' ';
        while (guard < @as(u32, cols) * 2) : (guard += 1) {
            if (x + 1 >= cols) {
                if (y + 1 >= term.rows) break;
                x = 0;
                y += 1;
                in_word = false;
                if (char(term, x, y) != ' ') break;
                continue;
            }
            x += 1;
            const word = char(term, x, y) != ' ';
            if (in_word and !word) in_word = false else if (!in_word and word) break;
        }
        self.x = x;
        self.y = y;
    }

    fn wordBack(self: *Selector, term: *vt.Terminal) void {
        const cols: u16 = @intCast(term.cols);
        var x = self.x;
        var y = self.y;
        var guard: u32 = 0;
        // Step back over blanks, then to the start of that word.
        var seen_word = false;
        while (guard < @as(u32, cols) * 2) : (guard += 1) {
            if (x == 0) {
                if (seen_word or y == 0) break;
                y -= 1;
                x = cols - 1;
            } else x -= 1;
            const word = char(term, x, y) != ' ';
            if (word) seen_word = true else if (seen_word) {
                x += 1;
                break;
            }
        }
        self.x = x;
        self.y = y;
    }

    /// The left button went down on a cell: a new selection starts there. False off the screen.
    pub fn press(self: *Selector, term: *vt.Terminal, col: u16, line: u16) bool {
        const pin = pinAt(term, col, line) orelse return false;
        self.setAnchor(term, pin);
        term.screens.active.clearSelection();
        return true;
    }

    /// The pointer moved to a cell with the button down. `rectangle` selects a block.
    pub fn drag(self: *Selector, term: *vt.Terminal, col: u16, line: u16, rectangle: bool) void {
        const screen = term.screens.active;
        const pin = pinAt(term, col, line) orelse return;
        const anchor = self.anchorPin(term) orelse return screen.clearSelection();
        screen.select(vt.Selection.init(anchor, pin, rectangle)) catch return;
    }

    /// The button came up. False when the selection is not what was dragged over: its start is
    /// gone, or on another screen by now.
    pub fn release(self: *Selector, term: *vt.Terminal) bool {
        const intact = self.anchorPin(term) != null;
        self.dropAnchor(term);
        return intact;
    }

    fn setAnchor(self: *Selector, term: *vt.Terminal, at: vt.Pin) void {
        self.dropAnchor(term);
        const screens = &term.screens;
        const pin = screens.active.pages.trackPin(at) catch return;
        self.anchor = .{ .key = screens.active_key, .generation = screens.generation(screens.active_key), .pin = pin };
    }

    pub fn dropAnchor(self: *Selector, term: *vt.Terminal) void {
        const anchor = self.anchor orelse return;
        self.anchor = null;
        const screens = &term.screens;
        if (screens.generation(anchor.key) != anchor.generation) return;
        if (screens.get(anchor.key)) |screen| screen.pages.untrackPin(anchor.pin);
    }

    /// The anchor's pin, if it still marks text on the screen being shown.
    pub fn anchorPin(self: *const Selector, term: *const vt.Terminal) ?vt.Pin {
        const anchor = self.anchor orelse return null;
        const screens = &term.screens;
        if (screens.active_key != anchor.key or screens.generation(anchor.key) != anchor.generation) return null;
        // The text it marked has left the scrollback.
        if (anchor.pin.garbage) return null;
        return anchor.pin.*;
    }
};

/// The selected text, to be freed by the caller; null when nothing is selected.
pub fn text(a: std.mem.Allocator, term: *vt.Terminal) ?[:0]const u8 {
    const screen = term.screens.active;
    const selection = screen.selection orelse return null;
    return screen.selectionString(a, .{ .sel = selection }) catch null;
}

/// Copy mode's letters are the ones printed on the keys, wherever the layout puts them: the code
/// of that letter on a US keyboard, which is what `Selector.key` goes by. Keys that type no Latin
/// letter (arrows, or another script) are taken by their place.
pub fn usCode(code: u16, unshifted: u21) u16 {
    return switch (unshifted) {
        'q' => 16,
        'y' => 21,
        'k' => 37,
        'j' => 36,
        'h' => 35,
        'l' => 38,
        'w' => 17,
        'b' => 48,
        'v' => 47,
        'a', 'c'...'g', 'i', 'm'...'p', 'r'...'u', 'x', 'z' => 0,
        else => code,
    };
}

test "copy mode goes by the letters printed on the keys" {
    // German: the key in the US Y position types z, and the other way round.
    try std.testing.expectEqual(@as(u16, 21), usCode(44, 'y'));
    try std.testing.expectEqual(@as(u16, 0), usCode(21, 'z'));
    // French: the key in the US Q position types a.
    try std.testing.expectEqual(@as(u16, 0), usCode(16, 'a'));
    try std.testing.expectEqual(@as(u16, 103), usCode(103, 0)); // arrows
    try std.testing.expectEqual(@as(u16, 36), usCode(36, 0x43E)); // another script
}
