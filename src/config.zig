// SPDX-License-Identifier: GPL-2.0-or-later
//! Console settings (SPEC.md 5.11, *Configuration*). One table describes every
//! key, so the loader and `dkconsole config list/get/set/reset` agree on
//! names, defaults and what is valid.

const std = @import("std");
const termcore = @import("termcore");
const toml = @import("toml");
const ini = @import("tomlcfg.zig");
const modes = @import("modes.zig");
const terminfo = @import("terminfo.zig");
const binds = @import("binds.zig");
const commands = @import("commands.zig");
const userscheme = @import("userscheme.zig");

pub const group = "console";

pub const Kind = enum { string, int, boolean, list };

pub const Key = struct {
    name: []const u8,
    /// An older name that still works.
    alias: ?[]const u8 = null,
    kind: Kind,
    default: []const u8,
    /// Inclusive limits for `.int`.
    min: i64 = 0,
    max: i64 = 0,
    /// Allowed values for a `.string` that is a choice; empty means any.
    choices: []const []const u8 = &.{},
    /// `choices` are only the ones to offer: any other valid name is accepted too (colour schemes
    /// can be files).
    open_choices: bool = false,
};

pub const color_schemes = termcore.schemes.names;

pub const keys = [_]Key{
    .{ .name = "font", .kind = .string, .default = "" },
    .{ .name = "fallback-fonts", .kind = .list, .default = "" },
    .{ .name = "font-size", .kind = .int, .default = "0", .min = 0, .max = 128 },
    .{ .name = "scale", .kind = .int, .default = "1", .min = 1, .max = 2 },
    // Space around the text, in pixels, and the largest grid to use (0: as large as fits).
    .{ .name = "padding", .kind = .int, .default = "0", .min = 0, .max = 500 },
    .{ .name = "max-columns", .kind = .int, .default = "0", .min = 0, .max = 1000 },
    .{ .name = "max-rows", .kind = .int, .default = "0", .min = 0, .max = 1000 },
    .{ .name = "mode", .kind = .string, .default = "" },
    .{ .name = "display", .kind = .string, .default = "" },
    .{ .name = "monitors", .kind = .string, .default = "mirror", .choices = &.{ "mirror", "separate" } },
    .{ .name = "login-program", .kind = .string, .default = "" },
    // Run login with -p, so that TERM and COLORTERM reach the shell; login clears the rest.
    .{ .name = "login-preserve-env", .kind = .boolean, .default = "true" },
    // Environment of the login; read when a login starts, so a change reaches the next one.
    .{ .name = "term", .kind = .string, .default = "xterm-256color" },
    .{ .name = "colorterm", .kind = .string, .default = "truecolor", .choices = &.{ "truecolor", "24bit", "" } },
    .{ .name = "issue-file", .kind = .string, .default = "/etc/issue" },
    // A line of text at the top or bottom of the screen, outside the terminal's rows.
    .{ .name = "status-bar", .kind = .string, .default = "top", .choices = &.{ "off", "top", "bottom" } },
    .{ .name = "status-left", .kind = .string, .default = "{host}  tty{vt}  {title}  {help}" },
    .{ .name = "status-right", .kind = .string, .default = "{camera}  {net}  {battery}  {date}  {time}" },
    .{ .name = "clock-24h", .kind = .boolean, .default = "false" },
    .{ .name = "clock-seconds", .kind = .boolean, .default = "false" },
    .{ .name = "date-format", .kind = .string, .default = "us", .choices = &.{ "iso", "us", "eu", "long" } },
    .{ .name = "status-foreground", .kind = .string, .default = "" },
    .{ .name = "status-background", .kind = .string, .default = "" },
    // `color-scheme`, `cursor-style`, `scrollback-lines` and `osc52` are the
    // terminal settings DKTerm shares; see `Settings.resolve`.
    .{ .name = "color-scheme", .alias = "colors", .kind = .string, .default = termcore.schemes.default_scheme, .choices = &color_schemes, .open_choices = true },
    // Colours override the scheme's: "#rrggbb", or empty for the scheme's own.
    .{ .name = "foreground", .kind = .string, .default = "" },
    .{ .name = "background", .kind = .string, .default = "" },
    .{ .name = "cursor-color", .kind = .string, .default = "" },
    // A picture behind the text, and how strongly it shows through the background colour (percent).
    .{ .name = "background-image", .kind = .string, .default = "" },
    .{ .name = "background-opacity", .kind = .int, .default = "30", .min = 0, .max = 100 },
    // The 16 ANSI colours, 0 to 15, as "#rrggbb" separated by commas or spaces; fewer set the first ones.
    .{ .name = "palette", .kind = .list, .default = "" },
    // Bold text in the colours 0 to 7 is drawn in 8 to 15, as the Linux console does.
    .{ .name = "bold-bright", .kind = .boolean, .default = "true" },
    .{ .name = "cursor-style", .kind = .string, .default = "block", .choices = &.{ "block", "bar", "underline" } },
    .{ .name = "scrollback-lines", .kind = .int, .default = "2000", .min = 0, .max = 100000 },
    // A strip at the right edge showing where the screen is in the scrollback.
    .{ .name = "scrollbar", .kind = .string, .default = "auto", .choices = &.{ "off", "auto", "always" } },
    .{ .name = "cursor-blink", .kind = .boolean, .default = "false" },
    .{ .name = "fallback", .kind = .string, .default = "/sbin/agetty --noclear tty%N linux" },
    // Off at a login console: any output, a displayed file included, could
    // otherwise choose what the next paste types.
    .{ .name = "osc52", .kind = .boolean, .default = "false" },
    .{ .name = "log-level", .kind = .string, .default = "info", .choices = &.{ "error", "warn", "info", "debug" } },
    // Input: key repeat (0: the kernel's), and the pointer.
    .{ .name = "key-repeat-delay", .kind = .int, .default = "0", .min = 0, .max = 2000 },
    .{ .name = "key-repeat-rate", .kind = .int, .default = "0", .min = 0, .max = 100 },
    .{ .name = "mouse", .kind = .boolean, .default = "true" },
    // A user's consoles share what is copied.
    .{ .name = "shared-clipboard", .kind = .boolean, .default = "true" },
    // Power and bell: blank after this many idle seconds (0: never), and flash on BEL.
    .{ .name = "blank-timeout", .kind = .int, .default = "0", .min = 0, .max = 86400 },
    // A blanked screen also puts the monitor to sleep.
    .{ .name = "blank-power-off", .kind = .boolean, .default = "false" },
    .{ .name = "visual-bell", .kind = .boolean, .default = "false" },
    // Where Print Screen (or Shift+F3) saves a PNG of the screen.
    .{ .name = "screenshot-dir", .kind = .string, .default = "" },
    // Where Shift+F4 saves a video, when ffmpeg is installed, and how long one may get.
    .{ .name = "record-dir", .kind = .string, .default = "" },
    .{ .name = "record-max-minutes", .kind = .int, .default = "60", .min = 0, .max = 1440 },
    .{ .name = "record-audio", .kind = .string, .default = "" },
    // The v4l2loopback device the webcam key writes to; empty: the first there is.
    .{ .name = "webcam-device", .kind = .string, .default = "" },
    .{ .name = "webcam-autostart", .kind = .boolean, .default = "false" },
    // Not in `user_keys`: it makes the console, which is root, load a kernel module.
    .{ .name = "webcam-load-module", .kind = .boolean, .default = "false" },
    // The console's own keys (binds.zig): "ctrl+shift+c", up to four separated by commas, or "none".
    .{ .name = "bind-copy", .kind = .list, .default = binds.defaults[0] },
    .{ .name = "bind-paste", .kind = .list, .default = binds.defaults[1] },
    .{ .name = "bind-copy-mode", .kind = .list, .default = binds.defaults[2] },
    .{ .name = "bind-help", .kind = .list, .default = binds.defaults[3] },
    .{ .name = "bind-blank", .kind = .list, .default = binds.defaults[4] },
    .{ .name = "bind-screenshot", .kind = .list, .default = binds.defaults[5] },
    .{ .name = "bind-record", .kind = .list, .default = binds.defaults[6] },
    .{ .name = "bind-scroll-up", .kind = .list, .default = binds.defaults[7] },
    .{ .name = "bind-scroll-down", .kind = .list, .default = binds.defaults[8] },
    .{ .name = "bind-scroll-top", .kind = .list, .default = binds.defaults[9] },
    .{ .name = "bind-scroll-bottom", .kind = .list, .default = binds.defaults[10] },
    .{ .name = "bind-webcam", .kind = .list, .default = binds.defaults[11] },
    // A second terminal over the top of the screen, and how much of the screen it takes.
    .{ .name = "bind-drop-down", .kind = .list, .default = binds.defaults[12] },
    .{ .name = "drop-down-height", .kind = .int, .default = "50", .min = 20, .max = 90 },
    .{ .name = "bind-next-screen", .kind = .list, .default = binds.defaults[13] },
    // A clock in a corner of the screen, with or without the status bar.
    .{ .name = "clock-overlay", .kind = .string, .default = "off", .choices = &.{ "off", "top-left", "top-right", "bottom-left", "bottom-right" } },
    .{ .name = "clock-overlay-text", .kind = .string, .default = "{date}  {time}" },
    // Settings a user may not change in their own file, separated by commas (see `user_keys`).
    .{ .name = "locked", .kind = .list, .default = "" },
    // Whether a logged-in user's own files are read at all (settings, colour schemes, and what they name).
    .{ .name = "user-settings", .kind = .boolean, .default = "true" },
    // Before anyone has logged in, read none of the files the administrator named: font, picture, schemes.
    .{ .name = "minimal", .kind = .boolean, .default = "false" },
    .{ .name = "image-memory", .kind = .int, .default = "256", .min = 0, .max = 4096 },
    .{ .name = "image-max-megapixels", .kind = .int, .default = "50", .min = 1, .max = 1000 },
    // Pictures sent by shared memory (kitty graphics t=s), as the graphical programs of dkde-run do.
    .{ .name = "image-shared-memory", .kind = .boolean, .default = "true" },
};

pub fn find(name: []const u8) ?*const Key {
    for (&keys) |*k| {
        if (std.mem.eql(u8, k.name, name)) return k;
        if (k.alias) |a| if (std.mem.eql(u8, a, name)) return k;
    }
    return null;
}

/// Shared terminal settings this console does not act on: it runs `login`,
/// never a shell or a command of the user's choosing.
pub const unused_shared_keys = [_][]const u8{ "command", "directory" };

/// `group`'s value of `key` under its name or its older one, if it passes.
fn valid(doc: *const ini.Document, group_name: []const u8, key: *const Key) ?[]const u8 {
    for ([_]?[]const u8{ key.name, key.alias }) |name| {
        const v = doc.get(group_name, name orelse continue) orelse continue;
        if (check(key, v) == null) return v;
    }
    return null;
}

pub const Source = enum { default, system_defaults, etc, vt, user };

pub const Value = struct { text: []const u8, source: Source };

/// Why a value was refused; `check` returns null for a good one.
pub fn check(key: *const Key, value: []const u8) ?[]const u8 {
    switch (key.kind) {
        .string, .list => {
            if (key.choices.len > 0) {
                for (key.choices) |c| if (std.mem.eql(u8, c, value)) return null;
                if (key.open_choices) return if (userscheme.validName(value)) null else "expected a scheme name: letters, digits, - and _";
                return "not one of the known choices";
            }
            if (std.mem.eql(u8, key.name, "mode") and modes.ModeRequest.parse(value) == null) return "expected WIDTHxHEIGHT or WIDTHxHEIGHT@HZ";
            if (std.mem.eql(u8, key.name, "fallback") and (value.len == 0 or value[0] != '/')) return "must be a command starting with an absolute path";
            if (std.mem.eql(u8, key.name, "login-program") and value.len > 0 and value[0] != '/') return "must be an absolute path";
            if (std.mem.eql(u8, key.name, "term") and !terminfo.validName(value)) return "expected a terminal name such as xterm-256color or linux";
            if ((std.mem.eql(u8, key.name, "status-left") or std.mem.eql(u8, key.name, "status-right") or std.mem.eql(u8, key.name, "clock-overlay-text")) and value.len > 200) return "too long (200 bytes at most)";
            if (std.mem.eql(u8, key.name, "locked")) {
                var it = std.mem.tokenizeAny(u8, value, ", ");
                while (it.next()) |name| if (find(name) == null and !std.mem.eql(u8, name, commands.group)) return "expected setting names separated by commas";
            }
            if (std.mem.eql(u8, key.name, "record-audio") and value.len > 0 and (value.len > 100 or value[0] == '-')) return "expected default, or the name of a sound source (empty: no sound)";
            if (std.mem.eql(u8, key.name, "webcam-device") and value.len > 0 and (value.len > 100 or !std.mem.startsWith(u8, value, "/dev/"))) return "expected a device such as /dev/video2, or empty";
            if ((std.mem.eql(u8, key.name, "screenshot-dir") or std.mem.eql(u8, key.name, "record-dir")) and (value.len > 200 or (value.len > 0 and value[0] != '/' and !(value[0] == '~' and (value.len == 1 or value[1] == '/'))))) return "expected an absolute directory path, or one starting with ~/ (empty: your Pictures or Videos folder, or your home)";
            if (std.mem.startsWith(u8, key.name, "bind-")) return binds.why(value);
            if (isColorKey(key.name) and value.len > 0 and parseColor(value) == null) return "expected a colour as #rrggbb";
            if (std.mem.eql(u8, key.name, "palette")) {
                var n: usize = 0;
                var it = std.mem.tokenizeAny(u8, value, ", ");
                while (it.next()) |c| : (n += 1) if (n >= 16 or parseColor(c) == null) return "expected up to 16 colours as #rrggbb, separated by commas";
            }
            if (std.mem.eql(u8, key.name, "display") and std.mem.indexOfAny(u8, value, " /\t") != null) return "expected a connector name such as HDMI-A-1";
            if (std.mem.eql(u8, key.name, "issue-file") and value.len > 0 and value[0] != '/') return "must be an absolute path";
            return null;
        },
        .int => {
            const n = std.fmt.parseInt(i64, value, 10) catch return "not a whole number";
            if (n < key.min or n > key.max) return "out of range";
            if (std.mem.eql(u8, key.name, "max-columns") and n != 0 and n < 20) return "at least 20, or 0 for no limit";
            if (std.mem.eql(u8, key.name, "max-rows") and n != 0 and n < 5) return "at least 5, or 0 for no limit";
            return null;
        },
        .boolean => {
            if (ini.parseBool(value) == null) return "must be true or false";
            return null;
        },
    }
}

fn isColorKey(name: []const u8) bool {
    for ([_][]const u8{ "foreground", "background", "cursor-color", "status-foreground", "status-background" }) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

/// "#rrggbb" or "rrggbb" as 0xRRGGBB.
pub fn parseColor(text: []const u8) ?u24 {
    const hex = if (text.len > 0 and text[0] == '#') text[1..] else text;
    if (hex.len != 6) return null;
    for (hex) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u24, hex, 16) catch null;
}

/// The scheme with the colours the settings override.
pub fn applyColors(scheme: *termcore.schemes.Scheme, s: Settings) void {
    if (parseColor(s.foreground)) |c| scheme.foreground = c;
    if (parseColor(s.background)) |c| scheme.background = c;
    var it = std.mem.tokenizeAny(u8, s.palette, ", ");
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= scheme.ansi.len) break;
        if (parseColor(tok)) |c| scheme.ansi[i] = c;
    }
}

/// The layers a value can come from, most specific first. Any document may
/// be absent (no file).
pub const Layers = struct {
    /// The logged-in user's own file, from `~/.config/dkconsole/config.toml`.
    user: ?*const ini.Document = null,
    etc: ?*const ini.Document = null,
    defaults: ?*const ini.Document = null,
};

/// What a user may set in their own file: how the console looks and feels, and their own keys.
/// Nothing is done with more than the user's rights: their commands run as them, and their files
/// are read as them. Not login-program, fallback, issue-file, term, image-memory or image-shared-memory.
pub const user_keys = [_][]const u8{
    "status-bar",       "status-left",        "status-right",      "clock-24h",
    "clock-seconds",    "date-format",        "status-foreground", "status-background",
    "color-scheme",     "foreground",         "background",        "cursor-color",
    "palette",          "bold-bright",        "cursor-style",      "cursor-blink",
    "scrollbar",        "scrollback-lines",   "padding",           "max-columns",
    "max-rows",         "font-size",          "scale",             "visual-bell",
    "blank-timeout",    "blank-power-off",    "key-repeat-delay",  "key-repeat-rate",
    "mouse",            "shared-clipboard",   "drop-down-height",   "font",              "fallback-fonts",
    "mode",             "display",            "osc52",             "screenshot-dir",
    "background-image", "background-opacity", "record-dir",        "record-max-minutes",
    "clock-overlay",    "clock-overlay-text", "record-audio",      "webcam-autostart",
    // Not the last binding, next-screen: it moves the keyboard between people's sessions.
} ++ binds.setting_names[0 .. binds.setting_names.len - 1].*;

/// The console's own action on a combination, as the settings have it; `skip` is not counted.
pub fn actionOn(layers: Layers, vt: u32, combo: binds.Combo, skip: ?binds.Action) ?binds.Action {
    for (binds.setting_names, 0..) |name, i| {
        const action: binds.Action = @fromBackingInt(@intCast(i));
        if (action == skip) continue;
        if (binds.has(lookup(layers, vt, find(name).?).text, combo)) return action;
    }
    return null;
}

/// A path as a shell writes it (`My\ File.jpg`, or in quotes) made plain, in `buf`.
pub fn unshell(buf: []u8, text: []const u8) []const u8 {
    var s = text;
    if (s.len >= 2 and (s[0] == '\'' or s[0] == '"') and s[s.len - 1] == s[0]) s = s[1 .. s.len - 1];
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
        buf[n] = s[i];
        n += 1;
    }
    return buf[0..n];
}

test "moving the keyboard between screens is not a user's to bind" {
    try std.testing.expect(!userMay("bind-next-screen"));
    try std.testing.expect(userMay("bind-copy"));
    try std.testing.expect(userMay("record-audio"));
}

test "a path pasted from a shell is made plain" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/p/Holo in Cart.jpg", unshell(&buf, "/p/Holo\\ in\\ Cart.jpg"));
    try std.testing.expectEqualStrings("/p/a b.png", unshell(&buf, "'/p/a b.png'"));
    try std.testing.expectEqualStrings("/p/plain.png", unshell(&buf, "/p/plain.png"));
}

pub fn userMay(name: []const u8) bool {
    // Not a setting but a table of them; the user's run with the user's rights.
    if (std.mem.eql(u8, name, commands.group)) return true;
    for (user_keys) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

/// Whether the administrator's `locked` list (in /etc) keeps users from setting `name`.
pub fn isLocked(etc: ?*const ini.Document, name: []const u8) bool {
    return isLockedIn(etc, group, name);
}

/// The same for one console: its `[vt.N]` list counts too.
pub fn isLockedFor(etc: ?*const ini.Document, vt: u32, name: []const u8) bool {
    var gbuf: [24]u8 = undefined;
    const vt_group = std.fmt.bufPrint(&gbuf, "vt:{d}", .{vt}) catch "";
    return isLocked(etc, name) or (vt != 0 and isLockedIn(etc, vt_group, name));
}

/// A `locked` list may use a setting's older name.
fn isLockedIn(etc: ?*const ini.Document, table: []const u8, name: []const u8) bool {
    const d = etc orelse return false;
    // A list that cannot be read, an array say, must not leave everything open.
    const list = d.get(table, "locked") orelse return d.has(table, "locked");
    const wanted = if (find(name)) |k| k.name else name;
    var it = std.mem.tokenizeAny(u8, list, ", ");
    while (it.next()) |l| {
        const locked = if (find(l)) |k| k.name else l;
        if (std.mem.eql(u8, locked, wanted)) return true;
    }
    return false;
}

/// Look up `key` for `vt` (0 = no VT): the user's `[vt:N]` then `[console]` (only for the settings
/// a user may set, and the administrator has not locked), then `[vt:N]` in /etc, then `[console]`
/// in /etc, then the shipped defaults file, then the compiled-in default. A value that fails
/// `check` is skipped, so a typo never breaks the console.
pub fn lookup(layers: Layers, vt: u32, key: *const Key) Value {
    var gbuf: [24]u8 = undefined;
    const vt_group = std.fmt.bufPrint(&gbuf, "vt:{d}", .{vt}) catch "";
    if (layers.user) |u| if (userMay(key.name) and !isLocked(layers.etc, key.name) and !isLockedIn(layers.etc, vt_group, key.name)) {
        if (vt != 0) if (valid(u, vt_group, key)) |v| return .{ .text = v, .source = .user };
        if (valid(u, group, key)) |v| return .{ .text = v, .source = .user };
    };
    if (layers.etc) |d| {
        if (vt != 0) if (valid(d, vt_group, key)) |v| return .{ .text = v, .source = .vt };
        if (valid(d, group, key)) |v| return .{ .text = v, .source = .etc };
    }
    if (layers.defaults) |d| {
        if (valid(d, group, key)) |v| return .{ .text = v, .source = .system_defaults };
    }
    return .{ .text = key.default, .source = .default };
}

/// Reads the shared terminal settings with DKTermCore's reader, so that both
/// terminals take them to mean the same. The values, already layered and
/// checked here, are handed to it as the TOML they stand for.
fn sharedOptions(color_scheme: []const u8, cursor: []const u8, scrollback: u32, osc52: bool) termcore.options.Options {
    // This console's own defaults, for anything that cannot be passed on.
    const base: termcore.options.Options = .{ .color_scheme = termcore.schemes.default_scheme, .scrollback_lines = 2000, .osc52 = false };
    var memory: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var doc = toml.Document.init(fixed.allocator()) catch return base;
    defer doc.deinit();
    doc.set(&.{"color-scheme"}, .{ .string = color_scheme }) catch return base;
    doc.set(&.{"cursor-style"}, .{ .string = cursor }) catch return base;
    doc.set(&.{"scrollback-lines"}, .{ .integer = scrollback }) catch return base;
    doc.set(&.{"osc52"}, .{ .boolean = osc52 }) catch return base;
    var read = termcore.options.Options.fromTableOver(doc.root, base);
    // Its strings live in `doc`.
    read.color_scheme = base.color_scheme;
    return read;
}

/// Typed, resolved settings for one VT.
pub const Settings = struct {
    font: []const u8,
    /// Whether the user's own file chose them: then they are read with the user's rights.
    font_from_user: bool,
    fallback_from_user: bool,
    fallback_fonts: []const u8,
    font_size: u32,
    scale: u32,
    mode: modes.ModeRequest,
    mode_text: []const u8,
    display: []const u8,
    /// A terminal and login of its own on each monitor, instead of the same on all.
    separate_screens: bool,
    login_program: []const u8,
    login_preserve_env: bool,
    term: []const u8,
    colorterm: []const u8,
    issue_file: []const u8,
    status_bar: []const u8,
    status_left: []const u8,
    status_right: []const u8,
    clock_24h: bool,
    clock_seconds: bool,
    date_format: []const u8,
    status_foreground: []const u8,
    status_background: []const u8,
    foreground: []const u8,
    background: []const u8,
    cursor_color: []const u8,
    background_image: []const u8,
    /// Whether the user's own file named the picture: then it is read with the user's rights.
    background_from_user: bool,
    background_opacity: u32,
    palette: []const u8,
    bold_bright: bool,
    padding: u32,
    max_columns: u32,
    max_rows: u32,
    color_scheme: []const u8,
    cursor: termcore.options.CursorStyle,
    scrollback_lines: u32,
    scrollbar: []const u8,
    cursor_blink: bool,
    osc52: bool,
    fallback: []const u8,
    image_memory_mb: u32,
    image_max_megapixels: u32,
    image_shared_memory: bool,
    screenshot_dir: []const u8,
    record_dir: []const u8,
    record_max_minutes: u32,
    record_audio: []const u8,
    webcam_device: []const u8,
    webcam_autostart: bool,
    webcam_load_module: bool,
    key_repeat_delay: u32,
    key_repeat_rate: u32,
    mouse: bool,
    shared_clipboard: bool,
    drop_down_height: u32,
    blank_timeout: u32,
    blank_power_off: bool,
    visual_bell: bool,
    log_level: []const u8,
    /// False: nothing of a user's is read (see `resolve`).
    user_settings: bool,
    minimal: bool,
    binds: binds.Table,
    commands: commands.Table,
    clock_overlay: []const u8,
    clock_overlay_text: []const u8,

    pub fn resolve(all: Layers, vt: u32) Settings {
        // `user-settings = false` is the administrator's alone: it is read without the user's layer, and
        // when it is off the user's layer is not used for anything.
        const users_on = ini.parseBool(lookup(.{ .etc = all.etc, .defaults = all.defaults }, vt, find("user-settings").?).text) orelse true;
        var layers = all;
        if (!users_on) layers.user = null;
        const L = struct {
            fn get(l: Layers, v: u32, name: []const u8) []const u8 {
                return lookup(l, v, find(name).?).text;
            }
            fn int(l: Layers, v: u32, name: []const u8) u32 {
                return std.fmt.parseInt(u32, get(l, v, name), 10) catch 0;
            }
        };
        const shared = sharedOptions(L.get(layers, vt, "color-scheme"), L.get(layers, vt, "cursor-style"), L.int(layers, vt, "scrollback-lines"), ini.parseBool(L.get(layers, vt, "osc52")) orelse false);
        var bound: [binds.setting_names.len][]const u8 = undefined;
        for (&bound, binds.setting_names) |*b, name| b.* = L.get(layers, vt, name);
        var gbuf: [24]u8 = undefined;
        const vt_group = std.fmt.bufPrint(&gbuf, "vt:{d}", .{vt}) catch group;
        const may_add = !isLocked(layers.etc, commands.group) and !isLockedIn(layers.etc, vt_group, commands.group);
        return .{
            .binds = binds.Table.from(bound),
            .commands = .{ .docs = .{ if (may_add) layers.user else null, layers.etc } },
            .clock_overlay = L.get(layers, vt, "clock-overlay"),
            .clock_overlay_text = L.get(layers, vt, "clock-overlay-text"),
            .font = L.get(layers, vt, "font"),
            .font_from_user = lookup(layers, vt, find("font").?).source == .user,
            .fallback_from_user = lookup(layers, vt, find("fallback-fonts").?).source == .user,
            .fallback_fonts = L.get(layers, vt, "fallback-fonts"),
            .font_size = L.int(layers, vt, "font-size"),
            .scale = @max(1, L.int(layers, vt, "scale")),
            .mode = modes.ModeRequest.parse(L.get(layers, vt, "mode")) orelse .{},
            .mode_text = L.get(layers, vt, "mode"),
            .display = L.get(layers, vt, "display"),
            .separate_screens = std.mem.eql(u8, L.get(layers, vt, "monitors"), "separate"),
            .login_program = L.get(layers, vt, "login-program"),
            .login_preserve_env = ini.parseBool(L.get(layers, vt, "login-preserve-env")) orelse true,
            .user_settings = users_on,
            .minimal = ini.parseBool(L.get(layers, vt, "minimal")) orelse false,
            .term = L.get(layers, vt, "term"),
            .colorterm = L.get(layers, vt, "colorterm"),
            .issue_file = L.get(layers, vt, "issue-file"),
            .status_bar = L.get(layers, vt, "status-bar"),
            .status_left = L.get(layers, vt, "status-left"),
            .status_right = L.get(layers, vt, "status-right"),
            .clock_24h = ini.parseBool(L.get(layers, vt, "clock-24h")) orelse false,
            .clock_seconds = ini.parseBool(L.get(layers, vt, "clock-seconds")) orelse false,
            .date_format = L.get(layers, vt, "date-format"),
            .status_foreground = L.get(layers, vt, "status-foreground"),
            .status_background = L.get(layers, vt, "status-background"),
            .foreground = L.get(layers, vt, "foreground"),
            .background = L.get(layers, vt, "background"),
            .cursor_color = L.get(layers, vt, "cursor-color"),
            .background_image = L.get(layers, vt, "background-image"),
            .background_from_user = lookup(layers, vt, find("background-image").?).source == .user,
            .background_opacity = L.int(layers, vt, "background-opacity"),
            .palette = L.get(layers, vt, "palette"),
            .bold_bright = ini.parseBool(L.get(layers, vt, "bold-bright")) orelse true,
            .padding = L.int(layers, vt, "padding"),
            .max_columns = L.int(layers, vt, "max-columns"),
            .max_rows = L.int(layers, vt, "max-rows"),
            // A name `check` has passed, so it is the one `shared` read.
            .color_scheme = L.get(layers, vt, "color-scheme"),
            .cursor = shared.cursor,
            .scrollback_lines = shared.scrollback_lines,
            .scrollbar = L.get(layers, vt, "scrollbar"),
            .cursor_blink = ini.parseBool(L.get(layers, vt, "cursor-blink")) orelse false,
            .osc52 = shared.osc52,
            .fallback = L.get(layers, vt, "fallback"),
            .image_memory_mb = L.int(layers, vt, "image-memory"),
            .image_max_megapixels = L.int(layers, vt, "image-max-megapixels"),
            .image_shared_memory = ini.parseBool(L.get(layers, vt, "image-shared-memory")) orelse true,
            .screenshot_dir = L.get(layers, vt, "screenshot-dir"),
            .record_dir = L.get(layers, vt, "record-dir"),
            .record_max_minutes = L.int(layers, vt, "record-max-minutes"),
            .record_audio = L.get(layers, vt, "record-audio"),
            .webcam_device = L.get(layers, vt, "webcam-device"),
            .webcam_autostart = ini.parseBool(L.get(layers, vt, "webcam-autostart")) orelse false,
            .webcam_load_module = ini.parseBool(L.get(layers, vt, "webcam-load-module")) orelse false,
            .key_repeat_delay = L.int(layers, vt, "key-repeat-delay"),
            .key_repeat_rate = L.int(layers, vt, "key-repeat-rate"),
            .mouse = ini.parseBool(L.get(layers, vt, "mouse")) orelse true,
            .drop_down_height = L.int(layers, vt, "drop-down-height"),
            .shared_clipboard = ini.parseBool(L.get(layers, vt, "shared-clipboard")) orelse true,
            .blank_timeout = L.int(layers, vt, "blank-timeout"),
            .blank_power_off = ini.parseBool(L.get(layers, vt, "blank-power-off")) orelse false,
            .visual_bell = ini.parseBool(L.get(layers, vt, "visual-bell")) orelse false,
            .log_level = L.get(layers, vt, "log-level"),
        };
    }
};

/// Expand `%N` in the fallback command with the VT number.
pub fn expandFallback(out: *std.Io.Writer, template: []const u8, vt: u32) !void {
    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        if (template[i] == '%' and i + 1 < template.len and template[i + 1] == 'N') {
            try out.print("{d}", .{vt});
            i += 1;
        } else try out.writeByte(template[i]);
    }
}

const testing = std.testing;

test "defaults when there is no file" {
    const s = Settings.resolve(.{}, 1);
    try testing.expectEqual(@as(u32, 2000), s.scrollback_lines);
    try testing.expectEqualStrings("linux", s.color_scheme);
    try testing.expect(!s.cursor_blink);
    try testing.expectEqual(@as(u32, 1), s.scale);
}

test "vt section beats console section beats defaults file" {
    var etc = try ini.Document.parse(testing.allocator, "[console]\nfont-size = 24\nscale = 2\n[vt.2]\nfont-size = 32\n");
    defer etc.deinit();
    var defs = try ini.Document.parse(testing.allocator, "[console]\nscrollback-lines = 500\nscale = 1\n");
    defer defs.deinit();
    const layers: Layers = .{ .etc = &etc, .defaults = &defs };
    const s1 = Settings.resolve(layers, 1);
    const s2 = Settings.resolve(layers, 2);
    try testing.expectEqual(@as(u32, 24), s1.font_size);
    try testing.expectEqual(@as(u32, 32), s2.font_size);
    try testing.expectEqual(@as(u32, 2), s2.scale);
    try testing.expectEqual(@as(u32, 500), s1.scrollback_lines);
    try testing.expectEqual(Source.vt, lookup(layers, 2, find("font-size").?).source);
    try testing.expectEqual(Source.system_defaults, lookup(layers, 1, find("scrollback-lines").?).source);
    try testing.expectEqual(Source.default, lookup(layers, 1, find("colors").?).source);
}

test "invalid values fall back instead of failing" {
    var etc = try ini.Document.parse(testing.allocator, "[console]\nscale = 7\ncolors = \"ne on\"\ncursor-blink = \"maybe\"\nscrollback-lines = -3\n");
    defer etc.deinit();
    const s = Settings.resolve(.{ .etc = &etc }, 1);
    try testing.expectEqual(@as(u32, 1), s.scale);
    try testing.expectEqualStrings("linux", s.color_scheme);
    try testing.expect(!s.cursor_blink);
    try testing.expectEqual(@as(u32, 2000), s.scrollback_lines);
}

test "check explains refusals" {
    try testing.expect(check(find("scale").?, "2") == null);
    try testing.expect(check(find("scale").?, "3") != null);
    try testing.expect(check(find("mode").?, "1920x1080@60") == null);
    try testing.expect(check(find("mode").?, "") == null);
    try testing.expect(check(find("mode").?, "huge") != null);
    try testing.expect(check(find("issue-file").?, "/etc/issue.net") == null);
    try testing.expect(check(find("issue-file").?, "issue") != null);
    try testing.expect(check(find("display").?, "HDMI-A-1") == null);
    try testing.expect(check(find("display").?, "HDMI A") != null);
    try testing.expect(check(find("record-max-minutes").?, "0") == null); // no limit
    try testing.expect(check(find("record-max-minutes").?, "-1") != null);
    try testing.expect(check(find("login-program").?, "/bin/login") == null);
    try testing.expect(check(find("login-program").?, "login") != null);
    try testing.expect(check(find("fallback").?, "/sbin/agetty --noclear tty%N linux") == null);
    try testing.expect(check(find("fallback").?, "agetty tty%N") != null);
    try testing.expect(check(find("fallback").?, "") != null);
    try testing.expect(check(find("colors").?, "campbell") == null);
    try testing.expect(check(find("colors").?, "x y") != null);
    try testing.expect(check(find("cursor-blink").?, "true") == null);
}

test "term and colorterm: defaults, a bad name, and unsetting colorterm" {
    const d = Settings.resolve(.{}, 1);
    try testing.expectEqualStrings("xterm-256color", d.term);
    try testing.expectEqualStrings("truecolor", d.colorterm);
    var etc = try ini.Document.parse(testing.allocator, "[console]\nterm = \"linux\"\ncolorterm = \"\"\n[vt.2]\nterm = \"../x\"\n");
    defer etc.deinit();
    const s1 = Settings.resolve(.{ .etc = &etc }, 1);
    try testing.expectEqualStrings("linux", s1.term);
    try testing.expectEqualStrings("", s1.colorterm);
    // A name that is not a terminfo name is skipped, not passed to the login.
    try testing.expectEqualStrings("linux", Settings.resolve(.{ .etc = &etc }, 2).term);
    try testing.expect(check(find("colorterm").?, "yes") != null);
}

test "user-settings = false keeps every file of a user's out, and only /etc can say so" {
    var etc = try ini.Document.parse(testing.allocator, "[console]\nstatus-bar = \"top\"\nuser-settings = false\n");
    defer etc.deinit();
    var user = try ini.Document.parse(testing.allocator, "[console]\nstatus-bar = \"bottom\"\nuser-settings = true\nfont-size = 32\n");
    defer user.deinit();
    const off = Settings.resolve(.{ .user = &user, .etc = &etc }, 1);
    try testing.expect(!off.user_settings);
    try testing.expectEqualStrings("top", off.status_bar);
    try testing.expectEqual(@as(u32, 0), off.font_size);
    var on_etc = try ini.Document.parse(testing.allocator, "[console]\nstatus-bar = \"top\"\n");
    defer on_etc.deinit();
    const on = Settings.resolve(.{ .user = &user, .etc = &on_etc }, 1);
    try testing.expect(on.user_settings);
    try testing.expectEqualStrings("bottom", on.status_bar);
    try testing.expectEqual(@as(u32, 32), on.font_size);
    // A user's own `user-settings` is not theirs to set.
    try testing.expect(!userMay("user-settings"));
}

test "login-preserve-env defaults on and can be turned off for one VT" {
    try testing.expect(Settings.resolve(.{}, 1).login_preserve_env);
    var etc = try ini.Document.parse(testing.allocator, "[vt.2]\nlogin-preserve-env = false\n");
    defer etc.deinit();
    try testing.expect(Settings.resolve(.{ .etc = &etc }, 1).login_preserve_env);
    try testing.expect(!Settings.resolve(.{ .etc = &etc }, 2).login_preserve_env);
}

test "scrollbar setting" {
    try testing.expectEqualStrings("auto", Settings.resolve(.{}, 1).scrollbar);
    var etc = try ini.Document.parse(testing.allocator, "[console]\nscrollbar = \"always\"\n[vt.3]\nscrollbar = \"sometimes\"\n");
    defer etc.deinit();
    try testing.expectEqualStrings("always", Settings.resolve(.{ .etc = &etc }, 1).scrollbar);
    try testing.expectEqualStrings("always", Settings.resolve(.{ .etc = &etc }, 3).scrollbar);
}

test "colours: parsing, checking and applying over a scheme" {
    try testing.expectEqual(@as(?u24, 0x1A2B3C), parseColor("#1a2b3c"));
    try testing.expectEqual(@as(?u24, 0xFFFFFF), parseColor("FFFFFF"));
    try testing.expectEqual(@as(?u24, null), parseColor("#fff"));
    try testing.expectEqual(@as(?u24, null), parseColor("#12345g"));
    try testing.expectEqual(@as(?u24, null), parseColor("+12345"));
    try testing.expect(check(find("foreground").?, "") == null);
    try testing.expect(check(find("foreground").?, "#ffffff") == null);
    try testing.expect(check(find("foreground").?, "white") != null);
    try testing.expect(check(find("palette").?, "#000000, #111111 #222222") == null);
    try testing.expect(check(find("palette").?, "#000000, nope") != null);
    try testing.expect(check(find("palette").?, "#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000,#000000") != null);

    var etc = try ini.Document.parse(testing.allocator, "[console]\nforeground = \"#112233\"\nbackground = \"000000\"\npalette = \"#010101, #020202\"\nbold-bright = false\n[vt.2]\nforeground = \"red\"\n");
    defer etc.deinit();
    const s1 = Settings.resolve(.{ .etc = &etc }, 1);
    var scheme = termcore.schemes.scheme("campbell");
    const untouched = scheme.ansi[5];
    applyColors(&scheme, s1);
    try testing.expectEqual(@as(u24, 0x112233), scheme.foreground);
    try testing.expectEqual(@as(u24, 0), scheme.background);
    try testing.expectEqual(@as(u24, 0x010101), scheme.ansi[0]);
    try testing.expectEqual(@as(u24, 0x020202), scheme.ansi[1]);
    try testing.expectEqual(untouched, scheme.ansi[5]);
    try testing.expect(!s1.bold_bright);
    // A colour that is not one is skipped, so VT 2 keeps the [console] one.
    try testing.expectEqualStrings("#112233", Settings.resolve(.{ .etc = &etc }, 2).foreground);
}

test "input and power settings" {
    const d = Settings.resolve(.{}, 1);
    try testing.expectEqual(@as(u32, 0), d.key_repeat_delay);
    try testing.expect(d.mouse and !d.visual_bell);
    try testing.expectEqual(@as(u32, 0), d.blank_timeout);
    try testing.expect(check(find("key-repeat-rate").?, "30") == null);
    try testing.expect(check(find("key-repeat-rate").?, "101") != null);
    try testing.expect(check(find("blank-timeout").?, "300") == null);
    try testing.expect(check(find("blank-timeout").?, "-1") != null);
    try testing.expect(check(find("mouse").?, "maybe") != null);
}

test "screenshot-dir must be an absolute path" {
    try testing.expectEqualStrings("", Settings.resolve(.{}, 1).screenshot_dir);
    try testing.expect(check(find("screenshot-dir").?, "/root/shots") == null);
    try testing.expect(check(find("screenshot-dir").?, "~/Pictures") == null);
    try testing.expect(check(find("screenshot-dir").?, "~") == null);
    try testing.expect(check(find("screenshot-dir").?, "") == null);
    try testing.expect(check(find("screenshot-dir").?, "shots") != null);
    try testing.expect(check(find("screenshot-dir").?, "~other/x") != null);
}

test "a user's file overrides the system's for the settings a user may set, unless locked" {
    var etc = try ini.Document.parse(testing.allocator, "[console]\nstatus-bar = \"top\"\nlogin-program = \"/bin/login\"\nscrollbar = \"always\"\nlocked = \"scrollbar\"\n[vt.2]\ncursor-style = \"bar\"\n");
    defer etc.deinit();
    var user = try ini.Document.parse(testing.allocator, "[console]\nstatus-bar = \"off\"\nlogin-program = \"/tmp/evil\"\nscrollbar = \"off\"\ncursor-style = \"underline\"\nscale = 7\n[vt.1]\nstatus-bar = \"bottom\"\n");
    defer user.deinit();
    const layers: Layers = .{ .user = &user, .etc = &etc };
    // The user turns the bar off, and has their own for tty1.
    try testing.expectEqualStrings("off", lookup(layers, 3, find("status-bar").?).text);
    try testing.expectEqual(Source.user, lookup(layers, 3, find("status-bar").?).source);
    try testing.expectEqualStrings("bottom", lookup(layers, 1, find("status-bar").?).text);
    // A setting that runs a program as root is not theirs to set.
    try testing.expectEqualStrings("/bin/login", lookup(layers, 1, find("login-program").?).text);
    // The administrator locked this one.
    try testing.expectEqualStrings("always", lookup(layers, 1, find("scrollbar").?).text);
    // Their own [console] wins over the administrator's [vt.2] for the same setting.
    try testing.expectEqualStrings("underline", lookup(layers, 2, find("cursor-style").?).text);
    // A value that fails its check is skipped, as in the system file.
    try testing.expectEqualStrings("1", lookup(layers, 1, find("scale").?).text);
    // Without a user, only the system's file counts.
    try testing.expectEqualStrings("top", lookup(.{ .etc = &etc }, 3, find("status-bar").?).text);
    try testing.expect(check(find("locked").?, "scrollbar, status-bar") == null);
    try testing.expect(check(find("locked").?, "not-a-setting") != null);
    // Everything a user may set is a real setting, and nothing dangerous is on the list.
    for (user_keys) |k| try testing.expect(find(k) != null);
    for ([_][]const u8{ "login-program", "issue-file", "term", "colorterm", "fallback", "locked", "image-memory", "image-max-megapixels", "image-shared-memory", "log-level", "login-preserve-env", "user-settings", "minimal" }) |k| try testing.expect(!userMay(k));
}

test "layout and date settings" {
    const d = Settings.resolve(.{}, 1);
    try testing.expectEqual(@as(u32, 0), d.padding);
    try testing.expectEqual(@as(u32, 0), d.max_columns);
    try testing.expectEqualStrings("us", d.date_format);
    try testing.expect(!d.clock_seconds);
    try testing.expect(check(find("max-columns").?, "80") == null);
    try testing.expect(check(find("max-columns").?, "0") == null);
    try testing.expect(check(find("max-columns").?, "10") != null);
    try testing.expect(check(find("max-rows").?, "3") != null);
    try testing.expect(check(find("padding").?, "501") != null);
    try testing.expect(check(find("date-format").?, "us") == null);
    try testing.expect(check(find("date-format").?, "french") != null);
}

test "status bar settings" {
    const d = Settings.resolve(.{}, 1);
    try testing.expectEqualStrings("top", d.status_bar);
    try testing.expect(!d.clock_24h);
    try testing.expectEqual(@as(u32, 0), d.font_size);
    var etc = try ini.Document.parse(testing.allocator, "[console]\nstatus-bar = \"bottom\"\nclock-24h = true\n[vt.2]\nstatus-bar = \"middle\"\n");
    defer etc.deinit();
    const s1 = Settings.resolve(.{ .etc = &etc }, 1);
    try testing.expectEqualStrings("bottom", s1.status_bar);
    try testing.expect(s1.clock_24h);
    // A choice that does not exist is skipped, so VT 2 gets the [console] value.
    try testing.expectEqualStrings("bottom", Settings.resolve(.{ .etc = &etc }, 2).status_bar);
}

test "fallback expands the vt number" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try expandFallback(&aw.writer, "/sbin/agetty --noclear tty%N linux", 3);
    try testing.expectEqualStrings("/sbin/agetty --noclear tty3 linux", aw.written());
}

test "the shared terminal settings are read as DKTerm reads them" {
    var etc = try ini.Document.parse(testing.allocator, "[console]\ncolor-scheme = \"one-half-dark\"\ncursor-style = \"underline\"\nscrollback-lines = 321\nosc52 = true\n");
    defer etc.deinit();
    const s = Settings.resolve(.{ .etc = &etc }, 1);
    try testing.expectEqualStrings("one-half-dark", s.color_scheme);
    try testing.expectEqual(termcore.options.CursorStyle.underline, s.cursor);
    try testing.expectEqual(@as(u32, 321), s.scrollback_lines);
    try testing.expect(s.osc52);
    const d = Settings.resolve(.{}, 1);
    try testing.expectEqual(termcore.options.CursorStyle.block, d.cursor);
    try testing.expect(!d.osc52);
}

test "the older name colors still works, and color-scheme beats it" {
    var old = try ini.Document.parse(testing.allocator, "[console]\ncolors = \"solarized-dark\"\n");
    defer old.deinit();
    try testing.expectEqualStrings("solarized-dark", Settings.resolve(.{ .etc = &old }, 1).color_scheme);
    // The newer name wins within a group, but a VT's group beats [console].
    var both = try ini.Document.parse(testing.allocator, "[console]\ncolors = \"solarized-dark\"\ncolor-scheme = \"one-half-dark\"\n[vt.2]\ncolors = \"solarized-light\"\n");
    defer both.deinit();
    try testing.expectEqualStrings("one-half-dark", Settings.resolve(.{ .etc = &both }, 1).color_scheme);
    try testing.expectEqualStrings("solarized-light", Settings.resolve(.{ .etc = &both }, 2).color_scheme);
    try testing.expectEqualStrings("color-scheme", find("colors").?.name);
}

test "a lock list works by either name, and for one console" {
    var etc = try @import("tomlcfg.zig").Document.parse(std.testing.allocator, "[console]\nlocked = \"colors\"\n[vt.2]\nlocked = \"status-bar\"\n");
    defer etc.deinit();
    var user = try @import("tomlcfg.zig").Document.parse(std.testing.allocator, "[console]\ncolor-scheme = \"solarized-light\"\nstatus-bar = \"off\"\n");
    defer user.deinit();
    try std.testing.expect(isLocked(&etc, "color-scheme"));
    const one = Settings.resolve(.{ .user = &user, .etc = &etc }, 1);
    try std.testing.expect(!std.mem.eql(u8, one.color_scheme, "solarized-light"));
    try std.testing.expectEqualStrings("off", one.status_bar);
    const two = Settings.resolve(.{ .user = &user, .etc = &etc }, 2);
    try std.testing.expect(!std.mem.eql(u8, two.status_bar, "off"));
}

test "the shipped defaults name every setting, with the built-in value or one it accepts" {
    const a = testing.allocator;
    const text = try @import("sys.zig").readFile(a, "data/config.example.toml", 1 << 20);
    defer a.free(text);
    var doc = try ini.Document.parse(a, text);
    defer doc.deinit();
    for (&keys) |*k| {
        const value = doc.get("console", k.name) orelse {
            std.debug.print("data/config.example.toml has no '{s}'\n", .{k.name});
            return error.MissingInDefaults;
        };
        if (check(k, value)) |why| {
            std.debug.print("data/config.example.toml: {s} = {s}: {s}\n", .{ k.name, value, why });
            return error.BadDefault;
        }
    }
}

test "a lock written as an array, or for one console, holds" {
    const a = std.testing.allocator;
    var arr = try ini.Document.parse(a, "[console]\nlocked = [\"font\"]\n");
    defer arr.deinit();
    try std.testing.expect(isLocked(&arr, "font") and isLocked(&arr, "status-bar"));
    var one = try ini.Document.parse(a, "[vt.2]\nlocked = \"status-bar\"\n");
    defer one.deinit();
    try std.testing.expect(isLockedFor(&one, 2, "status-bar"));
    try std.testing.expect(!isLockedFor(&one, 3, "status-bar") and !isLockedFor(&one, 0, "status-bar"));
}

test "every key setting has its own action's default" {
    for (binds.setting_names, binds.defaults) |name, default| try testing.expectEqualStrings(default, find(name).?.default);
}
