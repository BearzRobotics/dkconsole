// SPDX-License-Identifier: GPL-2.0-or-later
//! The console's own keys, and the `bind-*` settings that move them. A binding is written
//! `ctrl+shift+c`; a setting holds up to four, separated by commas, or `none`.
//!
//! Switching tty, Scroll Lock and Ctrl+Alt+Del are not here: they follow the kernel's keymap.

const std = @import("std");

pub const Action = enum { copy, paste, copy_mode, help, blank, screenshot, record, scroll_up, scroll_down, scroll_top, scroll_bottom, webcam, drop_down, next_screen };

const action_count = @typeInfo(Action).@"enum".field_names.len;
/// The most bindings one action may have.
pub const max_per_action = 4;

pub const Combo = struct {
    /// The evdev code of the key.
    code: u16,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
};

/// What a key may be bound without: nothing (a function key), Shift (a key that moves), or only
/// Ctrl, Alt or Super (a key that types).
const Class = enum { function, motion, typing };

const Name = struct { text: []const u8, shown: []const u8, code: u16, class: Class = .typing };

const names = [_]Name{
    .{ .text = "f1", .shown = "F1", .code = 59, .class = .function },
    .{ .text = "f2", .shown = "F2", .code = 60, .class = .function },
    .{ .text = "f3", .shown = "F3", .code = 61, .class = .function },
    .{ .text = "f4", .shown = "F4", .code = 62, .class = .function },
    .{ .text = "f5", .shown = "F5", .code = 63, .class = .function },
    .{ .text = "f6", .shown = "F6", .code = 64, .class = .function },
    .{ .text = "f7", .shown = "F7", .code = 65, .class = .function },
    .{ .text = "f8", .shown = "F8", .code = 66, .class = .function },
    .{ .text = "f9", .shown = "F9", .code = 67, .class = .function },
    .{ .text = "f10", .shown = "F10", .code = 68, .class = .function },
    .{ .text = "f11", .shown = "F11", .code = 87, .class = .function },
    .{ .text = "f12", .shown = "F12", .code = 88, .class = .function },
    .{ .text = "printscreen", .shown = "Print Screen", .code = 99, .class = .function },
    .{ .text = "pause", .shown = "Pause", .code = 119, .class = .function },
    .{ .text = "insert", .shown = "Ins", .code = 110, .class = .motion },
    .{ .text = "delete", .shown = "Del", .code = 111, .class = .motion },
    .{ .text = "home", .shown = "Home", .code = 102, .class = .motion },
    .{ .text = "end", .shown = "End", .code = 107, .class = .motion },
    .{ .text = "pageup", .shown = "PageUp", .code = 104, .class = .motion },
    .{ .text = "pagedown", .shown = "PageDown", .code = 109, .class = .motion },
    .{ .text = "up", .shown = "Up", .code = 103, .class = .motion },
    .{ .text = "down", .shown = "Down", .code = 108, .class = .motion },
    .{ .text = "left", .shown = "Left", .code = 105, .class = .motion },
    .{ .text = "right", .shown = "Right", .code = 106, .class = .motion },
    .{ .text = "space", .shown = "Space", .code = 57 },
    .{ .text = "enter", .shown = "Enter", .code = 28 },
    .{ .text = "tab", .shown = "Tab", .code = 15 },
    .{ .text = "escape", .shown = "Esc", .code = 1 },
    .{ .text = "backspace", .shown = "Backspace", .code = 14 },
    .{ .text = "a", .shown = "A", .code = 30 },
    .{ .text = "b", .shown = "B", .code = 48 },
    .{ .text = "c", .shown = "C", .code = 46 },
    .{ .text = "d", .shown = "D", .code = 32 },
    .{ .text = "e", .shown = "E", .code = 18 },
    .{ .text = "f", .shown = "F", .code = 33 },
    .{ .text = "g", .shown = "G", .code = 34 },
    .{ .text = "h", .shown = "H", .code = 35 },
    .{ .text = "i", .shown = "I", .code = 23 },
    .{ .text = "j", .shown = "J", .code = 36 },
    .{ .text = "k", .shown = "K", .code = 37 },
    .{ .text = "l", .shown = "L", .code = 38 },
    .{ .text = "m", .shown = "M", .code = 50 },
    .{ .text = "n", .shown = "N", .code = 49 },
    .{ .text = "o", .shown = "O", .code = 24 },
    .{ .text = "p", .shown = "P", .code = 25 },
    .{ .text = "q", .shown = "Q", .code = 16 },
    .{ .text = "r", .shown = "R", .code = 19 },
    .{ .text = "s", .shown = "S", .code = 31 },
    .{ .text = "t", .shown = "T", .code = 20 },
    .{ .text = "u", .shown = "U", .code = 22 },
    .{ .text = "v", .shown = "V", .code = 47 },
    .{ .text = "w", .shown = "W", .code = 17 },
    .{ .text = "x", .shown = "X", .code = 45 },
    .{ .text = "y", .shown = "Y", .code = 21 },
    .{ .text = "z", .shown = "Z", .code = 44 },
    .{ .text = "1", .shown = "1", .code = 2 },
    .{ .text = "2", .shown = "2", .code = 3 },
    .{ .text = "3", .shown = "3", .code = 4 },
    .{ .text = "4", .shown = "4", .code = 5 },
    .{ .text = "5", .shown = "5", .code = 6 },
    .{ .text = "6", .shown = "6", .code = 7 },
    .{ .text = "7", .shown = "7", .code = 8 },
    .{ .text = "8", .shown = "8", .code = 9 },
    .{ .text = "9", .shown = "9", .code = 10 },
    .{ .text = "0", .shown = "0", .code = 11 },
};

fn byText(text: []const u8) ?*const Name {
    for (&names) |*n| if (std.ascii.eqlIgnoreCase(n.text, text)) return n;
    return null;
}

fn byCode(code: u16) ?*const Name {
    for (&names) |*n| if (n.code == code) return n;
    return null;
}

/// What each action is called, in the order of `Action`.
pub const action_titles = [action_count][]const u8{
    "Copy",         "Paste",         "Copy mode",     "Key help",
    "Blank screen", "Screenshot",    "Record video",  "Scroll up",
    "Scroll down",  "Scroll to top", "Scroll to end", "Webcam",
    "Drop-down",    "Next screen",
};

/// A combination as a settings file writes it, such as `ctrl+alt+b`. Null for a key with no name.
pub fn nameCombo(buf: []u8, c: Combo) ?[]const u8 {
    const name = byCode(c.code) orelse return null;
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}", .{
        if (c.ctrl) "ctrl+" else "",
        if (c.shift) "shift+" else "",
        if (c.alt) "alt+" else "",
        if (c.super) "super+" else "",
        name.text,
    }) catch null;
}

/// Whether one of a setting's bindings is the combination.
pub fn has(value: []const u8, c: Combo) bool {
    const list = parseList(value) catch return false;
    for (list.slice()) |one| if (std.meta.eql(one, c)) return true;
    return false;
}

/// What the kernel's keymap does with a combination before the console's own keys are looked at.
pub const Kernel = enum {
    free,
    /// Always taken: nothing bound here would ever happen.
    taken,
    /// Taken by the usual keymaps.
    usually,
};

pub fn kernel(c: Combo) Kernel {
    const function = (c.code >= 59 and c.code <= 68) or c.code == 87 or c.code == 88;
    if (c.ctrl and c.alt and (function or c.code == 111)) return .taken;
    if (c.alt and !c.ctrl and !c.shift and !c.super and (function or c.code == 105 or c.code == 106)) return .usually;
    return .free;
}

pub const Error = error{ UnknownKey, NeedsModifier, TooMany };

/// One binding, such as `ctrl+shift+c`.
pub fn parse(text: []const u8) Error!Combo {
    var combo: Combo = .{ .code = 0 };
    var key: ?*const Name = null;
    var parts = std.mem.splitScalar(u8, text, '+');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        if (key != null) return error.UnknownKey; // the key comes last
        if (std.ascii.eqlIgnoreCase(part, "ctrl")) {
            combo.ctrl = true;
        } else if (std.ascii.eqlIgnoreCase(part, "shift")) {
            combo.shift = true;
        } else if (std.ascii.eqlIgnoreCase(part, "alt")) {
            combo.alt = true;
        } else if (std.ascii.eqlIgnoreCase(part, "super")) {
            combo.super = true;
        } else key = byText(part) orelse return error.UnknownKey;
    }
    const name = key orelse return error.UnknownKey;
    combo.code = name.code;
    const held = combo.ctrl or combo.alt or combo.super;
    switch (name.class) {
        .function => {},
        .motion => if (!held and !combo.shift) return error.NeedsModifier,
        .typing => if (!held) return error.NeedsModifier,
    }
    return combo;
}

const List = struct {
    combos: [max_per_action]Combo = undefined,
    len: u8 = 0,

    fn slice(self: *const List) []const Combo {
        return self.combos[0..self.len];
    }
};

fn parseList(value: []const u8) Error!List {
    var list: List = .{};
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "none")) return list;
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |one| {
        if (list.len == max_per_action) return error.TooMany;
        list.combos[list.len] = try parse(one);
        list.len += 1;
    }
    return list;
}

/// Why a setting's value is refused, or null for a good one.
pub fn why(value: []const u8) ?[]const u8 {
    _ = parseList(value) catch |e| return switch (e) {
        error.UnknownKey => "expected keys such as ctrl+shift+c or shift+f1, separated by commas, or none",
        error.NeedsModifier => "a key that types needs ctrl, alt or super, and one that moves needs a modifier",
        error.TooMany => "at most four bindings",
    };
    return null;
}

/// The settings' names, in the order of `Action`.
pub const setting_names = [action_count][]const u8{
    "bind-copy",        "bind-paste",       "bind-copy-mode",     "bind-help",
    "bind-blank",       "bind-screenshot",  "bind-record",        "bind-scroll-up",
    "bind-scroll-down", "bind-scroll-top",  "bind-scroll-bottom", "bind-webcam",
    "bind-drop-down",   "bind-next-screen",
};

pub const defaults = [action_count][]const u8{
    "ctrl+shift+c",   "ctrl+shift+v, shift+insert", "ctrl+shift+space, ctrl+shift+x", "shift+f1, ctrl+alt+h",
    "shift+f2",       "printscreen, shift+f3",      "shift+f4",                       "shift+pageup",
    "shift+pagedown", "shift+home",                 "shift+end",                      "shift+f5",
    "f12",            "super+tab",
};

fn onNumberPad(code: u16) bool {
    return switch (code) {
        55, 71...83, 96, 98, 117, 121 => true,
        else => false,
    };
}

/// The key a press counts as: a letter or digit is found where the layout puts it.
pub fn keyOf(code: u16, unshifted: u21) u16 {
    if (unshifted < 128) {
        const byte = [1]u8{@intCast(unshifted)};
        if (std.ascii.isAlphanumeric(byte[0])) if (byText(&byte)) |n| {
            // The number pad types digits too, and is not the digit row. Any other key counts:
            // Dvorak has V, W, S and Z where US keyboards have punctuation.
            if (!onNumberPad(code)) return n.code;
        };
    }
    return code;
}

/// Whether the key `wanted` (from `keyOf`) with these modifiers is the combination `c`.
pub fn is(c: Combo, wanted: u16, ctrl: bool, shift: bool, alt: bool, super: bool) bool {
    if (c.code != wanted) return false;
    // Print Screen bound bare takes it with any modifier held, as it always has.
    const any = c.code == 99 and !c.ctrl and !c.shift and !c.alt and !c.super;
    return any or (c.ctrl == ctrl and c.shift == shift and c.alt == alt and c.super == super);
}

/// One combination as the help box writes it.
pub fn show(out: []u8, c: Combo) []const u8 {
    var w: std.Io.Writer = .fixed(out);
    Table.write(&w, c, true) catch {};
    return w.buffered();
}

pub const Table = struct {
    lists: [action_count]List,

    /// `values` in the order of `Action`. A value that cannot be read binds nothing; `why` has
    /// already kept such a one out of the settings.
    pub fn from(values: [action_count][]const u8) Table {
        var table: Table = undefined;
        for (&table.lists, values) |*list, value| list.* = parseList(value) catch .{};
        return table;
    }

    /// What this key does. `unshifted` is what the key types on this keyboard layout: a letter or
    /// digit is found where the layout puts it, and where the layout has none (Cyrillic, Greek)
    /// the key's place decides. With two actions on one key, the first in `Action` has it.
    pub fn match(self: *const Table, code: u16, unshifted: u21, ctrl: bool, shift: bool, alt: bool, super: bool) ?Action {
        const wanted = keyOf(code, unshifted);
        for (&self.lists, 0..) |*list, i| for (list.slice()) |c| {
            if (is(c, wanted, ctrl, shift, alt, super)) return @fromBackingInt(@intCast(i));
        };
        return null;
    }

    pub fn combos(self: *const Table, action: Action) []const Combo {
        return self.lists[@backingInt(action)].slice();
    }

    /// The bindings of `actions` as the help box writes them: `Ctrl+Shift+Space / X`, where a
    /// repeated set of modifiers is not written twice. What does not fit in `out` is left off.
    pub fn describe(self: *const Table, out: []u8, actions: []const Action) []const u8 {
        var len: usize = 0;
        var last: ?Combo = null;
        for (actions) |action| for (self.combos(action)) |c| {
            var piece: [48]u8 = undefined;
            var w: std.Io.Writer = .fixed(&piece);
            const same = if (last) |l| l.ctrl == c.ctrl and l.shift == c.shift and l.alt == c.alt and l.super == c.super else false;
            write(&w, c, !same) catch continue;
            const sep: []const u8 = if (len == 0) "" else " / ";
            if (len + sep.len + w.buffered().len > out.len) return out[0..len];
            @memcpy(out[len..][0..sep.len], sep);
            len += sep.len;
            @memcpy(out[len..][0..w.buffered().len], w.buffered());
            len += w.buffered().len;
            last = c;
        };
        return out[0..len];
    }

    fn write(w: *std.Io.Writer, c: Combo, modifiers: bool) !void {
        if (modifiers) {
            if (c.ctrl) try w.writeAll("Ctrl+");
            if (c.alt) try w.writeAll("Alt+");
            if (c.super) try w.writeAll("Super+");
            if (c.shift) try w.writeAll("Shift+");
        }
        try w.writeAll(if (byCode(c.code)) |n| n.shown else "?");
    }
};

const testing = std.testing;

test "a binding is modifiers and then one key" {
    try testing.expectEqual(Combo{ .code = 46, .ctrl = true, .shift = true }, try parse("ctrl+shift+c"));
    try testing.expectEqual(Combo{ .code = 59, .shift = true }, try parse(" Shift + F1 "));
    try testing.expectEqual(Combo{ .code = 88 }, try parse("f12"));
    try testing.expectError(error.UnknownKey, parse("ctrl+"));
    try testing.expectError(error.UnknownKey, parse("c+ctrl"));
    try testing.expectError(error.UnknownKey, parse("hyper+c"));
}

test "a key that types or moves cannot be taken from programs bare" {
    try testing.expectError(error.NeedsModifier, parse("c"));
    try testing.expectError(error.NeedsModifier, parse("shift+c"));
    try testing.expectError(error.NeedsModifier, parse("enter"));
    try testing.expectError(error.NeedsModifier, parse("home"));
    _ = try parse("shift+home");
    _ = try parse("pause");
    try testing.expect(why("none") == null);
    try testing.expect(why("") == null);
    try testing.expect(why("shift+f1, ctrl+alt+h") == null);
    try testing.expect(why("shift+f1,") != null);
    try testing.expect(why("f1,f2,f3,f4,f5") != null);
}

test "the default bindings are the keys the console has always had" {
    const t = Table.from(defaults);
    for (defaults) |d| try testing.expect(why(d) == null);
    try testing.expectEqual(Action.copy, t.match(46, 'c', true, true, false, false).?);
    try testing.expectEqual(Action.paste, t.match(110, 0, false, true, false, false).?);
    try testing.expectEqual(Action.copy_mode, t.match(57, ' ', true, true, false, false).?);
    try testing.expectEqual(Action.help, t.match(35, 'h', true, false, true, false).?);
    try testing.expectEqual(Action.screenshot, t.match(99, 0, true, false, false, false).?);
    try testing.expectEqual(Action.screenshot, t.match(61, 0, false, true, false, false).?);
    try testing.expectEqual(Action.scroll_top, t.match(102, 0, false, true, false, false).?);
    // Extra or missing modifiers are another key, for the program.
    try testing.expect(t.match(46, 'c', true, false, false, false) == null);
    try testing.expect(t.match(46, 'c', true, true, true, false) == null);
    try testing.expect(t.match(61, 0, false, false, false, false) == null);
}

test "letters are found where the keyboard layout puts them" {
    const t = Table.from(defaults);
    // Dvorak: the key in US "i" types c.
    try testing.expectEqual(Action.copy, t.match(23, 'c', true, true, false, false).?);
    try testing.expect(t.match(46, 'j', true, true, false, false) == null);
    // Russian: no Latin letter, so the key's place decides.
    try testing.expectEqual(Action.copy, t.match(46, 0x441, true, true, false, false).?);
}

test "bindings are described for the help box" {
    const t = Table.from(defaults);
    var buf: [27]u8 = undefined;
    try testing.expectEqualStrings("Ctrl+Shift+Space / X", t.describe(&buf, &.{.copy_mode}));
    try testing.expectEqualStrings("Shift+PageUp / PageDown", t.describe(&buf, &.{ .scroll_up, .scroll_down }));
    try testing.expectEqualStrings("Ctrl+Shift+V / Shift+Ins", t.describe(&buf, &.{.paste}));
    try testing.expectEqualStrings("Print Screen / Shift+F3", t.describe(&buf, &.{.screenshot}));
    var moved = defaults;
    moved[@backingInt(Action.copy)] = "none";
    try testing.expectEqualStrings("", Table.from(moved).describe(&buf, &.{.copy}));
}

test "a combination is written back as it is read, and the kernel's are known" {
    var buf: [48]u8 = undefined;
    for ([_][]const u8{ "ctrl+alt+b", "shift+f5", "ctrl+shift+alt+super+pageup", "super+enter", "printscreen" }) |text| {
        try std.testing.expectEqualStrings(text, nameCombo(&buf, try parse(text)).?);
    }
    try std.testing.expect(nameCombo(&buf, .{ .code = 250 }) == null);
    try std.testing.expect(has("ctrl+shift+v, shift+insert", try parse("shift+insert")));
    try std.testing.expect(!has("ctrl+shift+v, shift+insert", try parse("ctrl+insert")));
    try std.testing.expect(!has("none", try parse("f1")));
    try std.testing.expectEqual(Kernel.taken, kernel(try parse("ctrl+alt+delete")));
    try std.testing.expectEqual(Kernel.taken, kernel(try parse("ctrl+alt+shift+f12")));
    try std.testing.expectEqual(Kernel.usually, kernel(try parse("alt+left")));
    try std.testing.expectEqual(Kernel.free, kernel(try parse("ctrl+alt+h")));
    try std.testing.expectEqual(Kernel.free, kernel(try parse("shift+alt+f2")));
}

test "a letter on a punctuation key is that letter, a digit on the number pad is not" {
    // US Dvorak: V is where a US keyboard has the full stop.
    try std.testing.expectEqual(keyOf(47, 'v'), keyOf(52, 'v'));
    try std.testing.expectEqual(@as(u16, 79), keyOf(79, '1'));
}
