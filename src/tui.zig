// SPDX-License-Identifier: GPL-2.0-or-later
//! `dkconsole config tui`: a full-screen menu over the settings file, in the
//! style of `make menuconfig`. It reads /etc/dkconsole/config.toml and writes
//! it through the same checks and the same atomic write as `config set`, one
//! change at a time, so the running consoles pick each one up at once.
//!
//! The model (`App`) knows nothing of the terminal: it takes `Input`s and
//! draws into a writer, which is how the tests drive it. `run` adds raw mode
//! and the read loop.

const std = @import("std");

extern fn access(path: [*:0]const u8, mode: c_int) c_int;
const termcore = @import("termcore");
const config = @import("config.zig");
const userscheme = @import("userscheme.zig");
const commands = @import("commands.zig");
const configtool = @import("configtool.zig");
const help = @import("settings_help.zig");
const ini = @import("tomlcfg.zig");
const sys = @import("sys.zig");
const psf = @import("psf.zig");
const fontscan = @import("fontscan.zig");
const drm = @import("drm.zig");

pub const Input = union(enum) {
    up,
    down,
    left,
    right,
    page_up,
    page_down,
    enter,
    esc,
    backspace,
    delete,
    tab,
    char: u8,
    /// A key the menu has no use for.
    other,
};

/// The first key in `bytes` and how many bytes it took; null when `bytes` is empty or ends part way
/// through a key.
pub fn parseInput(bytes: []const u8) ?struct { input: Input, len: usize } {
    if (bytes.len == 0) return null;
    const c = bytes[0];
    if (c == 0x1b) {
        // Escape alone, or before something that does not start a key sequence.
        if (bytes.len == 1 or (bytes[1] != '[' and bytes[1] != 'O')) return .{ .input = .esc, .len = 1 };
        // ESC [ parameters final, or ESC O final: taken whole, whatever it is.
        var end: usize = 2;
        if (bytes[1] == '[') {
            while (end < bytes.len and bytes[end] >= 0x20 and bytes[end] <= 0x3f) end += 1;
        }
        if (end >= bytes.len) return null;
        const params = bytes[2..end];
        const input: Input = switch (bytes[end]) {
            'A' => if (params.len == 0) .up else .other,
            'B' => if (params.len == 0) .down else .other,
            'C' => if (params.len == 0) .right else .other,
            'D' => if (params.len == 0) .left else .other,
            'H' => .page_up, // Home
            'F' => .page_down, // End
            '~' => if (std.mem.eql(u8, params, "5") or std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7"))
                .page_up
            else if (std.mem.eql(u8, params, "6") or std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8"))
                .page_down
            else if (std.mem.eql(u8, params, "3"))
                .delete
            else
                .other,
            else => .other,
        };
        return .{ .input = input, .len = end + 1 };
    }
    return .{ .input = switch (c) {
        '\r', '\n' => .enter,
        0x7f, 0x08 => .backspace,
        '\t' => .tab,
        else => .{ .char = c },
    }, .len = 1 };
}

pub const App = struct {
    allocator: std.mem.Allocator,
    /// 0 edits the [console] table; a VT number edits that VT's own overrides.
    vt: u32,
    /// Edit the user's own file (~/.config/dkconsole/config.toml), and show only what a user may set.
    user: bool = false,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    /// The user's own settings, when `user`.
    mine: ?ini.Document = null,
    etc: ini.Document,
    defaults: ini.Document,
    group: usize = 0,
    row: usize = 0,
    editing: bool = false,
    /// The key of the command being edited, to take away if it moves to another.
    command_key: [64]u8 = undefined,
    command_key_len: usize = 0,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    /// Where the cursor is in `buf` while editing.
    at: usize = 0,
    message: [320]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,
    quit: bool = false,
    /// Leave, and run the menu again for the system's settings, through sudo.
    elevate: bool = false,
    /// Set after a change was written: the title says so, until the menu closes.
    saved: bool = false,
    /// Called to draw the screen while a slow step runs.
    redraw: ?*const fn (*App) void = null,
    /// Mistakes found in the file when leaving; the menu waits for the answer.
    audit_open: bool = false,
    audit_buf: [2048]u8 = undefined,
    audit_len: usize = 0,
    /// The font chooser: every font found, narrowed by what is typed.
    picker_open: bool = false,
    picker_kind: enum { font, mode, display, picture, folder, font_file, program, file } = .font,
    /// The directory the file browser is showing.
    browse_buf: [std.fs.max_path_bytes]u8 = undefined,
    browse_len: usize = 0,
    fonts: [][]u8 = &.{},
    pick_filter: [48]u8 = undefined,
    pick_filter_len: usize = 0,
    pick_row: usize = 0,

    pub fn init(allocator: std.mem.Allocator, vt: u32, user: bool) App {
        var app: App = .{ .allocator = allocator, .vt = vt, .user = user, .etc = ini.Document.init(allocator), .defaults = ini.Document.init(allocator) };
        if (user) {
            const p = configtool.userPath(&app.path_buf) orelse "";
            app.path_len = p.len;
            app.mine = ini.Document.init(allocator);
        } else {
            const p = configtool.etcPath();
            app.path_len = @min(p.len, app.path_buf.len);
            @memcpy(app.path_buf[0..app.path_len], p[0..app.path_len]);
        }
        app.group = app.firstGroup();
        app.reload();
        return app;
    }

    pub fn deinit(self: *App) void {
        self.etc.deinit();
        self.defaults.deinit();
        if (self.mine) |*m| m.deinit();
        self.freeFonts();
    }

    fn freeFonts(self: *App) void {
        for (self.fonts) |f| self.allocator.free(f);
        if (self.fonts.len > 0) self.allocator.free(self.fonts);
        self.fonts = &.{};
    }

    /// Asks to leave: the file is looked over first, and mistakes are shown before the menu closes.
    fn requestQuit(self: *App) void {
        var w: std.Io.Writer = .fixed(&self.audit_buf);
        const n = configtool.audit(self.allocator, self.path(), self.user, &w);
        self.audit_len = w.buffered().len;
        if (n == 0) self.quit = true else self.audit_open = true;
    }

    // ---- the font chooser ------------------------------------------------------

    fn openPicker(self: *App, kind: @TypeOf(@as(App, undefined).picker_kind)) void {
        self.freeFonts();
        self.picker_kind = kind;
        var list: std.ArrayList([]u8) = .empty;
        // The first entry is the default: an empty value.
        list.append(self.allocator, self.allocator.dupe(u8, "") catch return) catch return;
        if (kind == .font) {
            for (psf.builtin_data) |b| list.append(self.allocator, self.allocator.dupe(u8, b.name) catch continue) catch {};
            if (fontscan.scan(self.allocator)) |found| {
                defer self.allocator.free(found);
                for (found) |f| list.append(self.allocator, f) catch self.allocator.free(f);
            } else |_| {}
        } else self.listDisplays(kind == .mode, &list);
        self.fonts = list.toOwnedSlice(self.allocator) catch &.{};
        self.pick_filter_len = 0;
        self.pick_row = 0;
        self.picker_open = true;
    }

    // ---- the file browser ------------------------------------------------------

    /// What `f` browses for, for the settings that name a file or a folder.
    fn browses(name: []const u8) ?@TypeOf(@as(App, undefined).picker_kind) {
        const table = .{
            .{ "background-image", .picture },
            .{ "screenshot-dir", .folder },
            .{ "record-dir", .folder },
            .{ "font", .font_file },
            .{ "fallback-fonts", .font_file },
            .{ "login-program", .program },
            .{ "fallback", .program },
            .{ "issue-file", .file },
        };
        inline for (table) |entry| if (std.mem.eql(u8, name, entry[0])) return entry[1];
        return null;
    }

    fn browsing(self: *const App) bool {
        return switch (self.picker_kind) {
            .picture, .folder, .font_file, .program, .file => true,
            .font, .mode, .display => false,
        };
    }

    fn browseDir(self: *const App) []const u8 {
        return self.browse_buf[0..self.browse_len];
    }

    /// The file a value names: the last of a list of fonts, the program of a command.
    fn namedIn(name: []const u8, value: []const u8) []const u8 {
        var it = std.mem.tokenizeAny(u8, value, ", ");
        if (std.mem.eql(u8, name, "fallback-fonts")) {
            var last: []const u8 = "";
            while (it.next()) |one| last = one;
            return last;
        }
        if (std.mem.eql(u8, name, "fallback")) {
            var words = std.mem.tokenizeAny(u8, value, " \t");
            return words.next() orelse "";
        }
        if (std.mem.eql(u8, name, commands.group)) {
            const command = (commands.parse(value) catch null) orelse return "";
            const text = command.text;
            if (text[0] == '\'') return text[1 .. std.mem.indexOfScalarPos(u8, text, 1, '\'') orelse text.len];
            return text[0 .. std.mem.indexOfAny(u8, text, " \t") orelse text.len];
        }
        return value;
    }

    /// Starts where the current value is, or else where such files usually are, or at home.
    fn openBrowser(self: *App) void {
        const key = self.selected();
        const kind = browses(key.name) orelse return;
        if (self.refused()) return;
        if (self.locked()) return self.say(true, "{s}: the administrator has locked this setting", .{key.name});
        const home = sys.env("HOME") orelse "/";
        var full: [std.fs.max_path_bytes]u8 = undefined;
        var value: []const u8 = self.current(key).text;
        if (std.mem.eql(u8, value, "~") or std.mem.startsWith(u8, value, "~/")) {
            value = std.fmt.bufPrint(&full, "{s}{s}", .{ home, value[1..] }) catch "";
        }
        // A file's value names it in the folder to show.
        if (kind != .folder) {
            value = namedIn(key.name, value);
            // A command's program may be written from the home, inside the value.
            if (std.mem.startsWith(u8, value, "~/")) value = std.fmt.bufPrint(&full, "{s}{s}", .{ home, value[1..] }) catch "";
            value = if (std.mem.lastIndexOfScalar(u8, value, '/')) |i| value[0..@max(i, 1)] else "";
        }
        self.picker_kind = kind;
        if (value.len == 0 or value[0] != '/' or !printable(value) or !isDirectory(value)) {
            const usual: []const []const u8 = switch (kind) {
                .font_file => &.{ "/usr/share/consolefonts", "/usr/share/kbd/consolefonts", "/usr/share/fonts" },
                .program => &.{"/usr/bin"},
                .file => &.{"/etc"},
                else => &.{},
            };
            value = home;
            for (usual) |dir| if (isDirectory(dir)) {
                value = dir;
                break;
            };
        }
        self.message_len = 0;
        self.showDirectory(value);
        self.picker_open = true;
    }

    // ---- the commands ----------------------------------------------------------

    const commands_group = for (help.groups, 0..) |g, i| {
        if (std.mem.eql(u8, g, "Commands")) break i;
    } else unreachable;

    fn inCommands(self: *const App) bool {
        return self.group == commands_group;
    }

    /// One row of the Commands list.
    const Row = struct {
        key: []const u8,
        value: []const u8,
        /// The system's, seen from the user's menu.
        system: bool,
    };

    /// The file's own commands, then (in the user's menu) the system's that they do not replace.
    /// Null: the row that adds one.
    fn commandRow(self: *const App, index: usize) ?Row {
        const own: *const ini.Document = if (self.mine) |*m| m else &self.etc;
        var n: usize = 0;
        for (own.keyNames(commands.group)) |key| {
            if (n == index) return .{ .key = key, .value = own.get(commands.group, key) orelse "", .system = false };
            n += 1;
        }
        if (self.mine != null) next: for (self.etc.keyNames(commands.group)) |key| {
            for (own.keyNames(commands.group)) |mine| if (commands.sameKey(mine, key)) continue :next;
            if (n == index) return .{ .key = key, .value = self.etc.get(commands.group, key) orelse "", .system = true };
            n += 1;
        };
        return null;
    }

    fn commandCount(self: *const App) usize {
        var n: usize = 0;
        while (self.commandRow(n) != null) n += 1;
        return n + 1;
    }

    fn commandsRefused(self: *App) bool {
        if (!self.user or !config.isLocked(&self.etc, commands.group)) return false;
        self.say(true, "the administrator has locked commands", .{});
        return true;
    }

    /// The selected command as `KEY: run COMMAND`; empty on the row that adds one.
    fn commandLine(self: *const App, out: []u8) []const u8 {
        const row = self.commandRow(self.row) orelse return "";
        return std.fmt.bufPrint(out, "{s}: {s}", .{ row.key, row.value }) catch "";
    }

    fn editLine(self: *App, line: []const u8, cursor: usize) void {
        self.len = @min(line.len, self.buf.len);
        @memcpy(self.buf[0..self.len], line[0..self.len]);
        self.at = @min(cursor, self.len);
        self.editing = true;
        self.message_len = 0;
    }

    /// Remembers which of the file's own commands is being replaced.
    fn noteCommandKey(self: *App) void {
        self.command_key_len = 0;
        const row = self.commandRow(self.row) orelse return;
        if (row.system or row.key.len > self.command_key.len) return;
        @memcpy(self.command_key[0..row.key.len], row.key);
        self.command_key_len = row.key.len;
    }

    fn editCommand(self: *App) void {
        if (self.commandsRefused()) return;
        self.noteCommandKey();
        var line: [600]u8 = undefined;
        const text = self.commandLine(&line);
        // A new one: the cursor is where the key goes.
        if (text.len == 0) self.editLine(": run ", 0) else self.editLine(text, text.len);
    }

    fn writeCommand(self: *App, old: ?[]const u8, new: ?commands.Line) bool {
        self.say(false, "Saving ...", .{});
        if (self.redraw) |f| f(self);
        var problem: configtool.Problem = .{};
        if (!configtool.changeCommand(self.allocator, self.path(), self.user, old, new, &problem)) {
            self.say(true, "{s}", .{problem.text()});
            return false;
        }
        self.reload();
        self.saved = true;
        self.row = @min(self.row, self.commandCount() - 1);
        self.say(false, "Saved   (consoles read it again by themselves)", .{});
        return true;
    }

    /// Takes the line typed. What cannot be saved stays to be corrected.
    fn saveCommand(self: *App) void {
        var kept: [4096]u8 = undefined;
        @memcpy(kept[0..self.len], self.buf[0..self.len]);
        const text = std.mem.trim(u8, kept[0..self.len], " \t");
        const old: ?[]const u8 = if (self.command_key_len > 0) self.command_key[0..self.command_key_len] else null;
        self.editing = false;
        // Emptied: the command goes.
        if (text.len == 0 or std.mem.eql(u8, text, ": run")) {
            if (old) |key| _ = self.writeCommand(key, null);
            return;
        }
        const line = commands.split(text) catch |e| return self.keepEditing(commands.explainRefusal(e));
        _ = commands.parseEntry(line.key, line.value) catch |e| return self.keepEditing(commands.explainRefusal(e));
        const own: *const ini.Document = if (self.mine) |*m| m else &self.etc;
        for (own.keyNames(commands.group)) |other| {
            if (commands.sameKey(other, line.key) and !(old != null and commands.sameKey(other, old.?)))
                return self.keepEditing("that key already has a command");
        }
        if (!self.writeCommand(old, line)) self.editing = true;
    }

    fn keepEditing(self: *App, why: []const u8) void {
        self.editing = true;
        self.say(true, "{s}", .{why});
    }

    /// Takes the selected command away; one of the system's is turned off in the user's file.
    fn deleteCommand(self: *App) void {
        if (self.commandsRefused()) return;
        const row = self.commandRow(self.row) orelse return;
        var key: [64]u8 = undefined;
        if (row.key.len > key.len) return;
        @memcpy(key[0..row.key.len], row.key);
        const k = key[0..row.key.len];
        _ = if (row.system) self.writeCommand(null, .{ .key = k, .value = "none" }) else self.writeCommand(k, null);
    }

    /// Your own commands are more likely your own scripts than the system's programs.
    fn browseCommand(self: *App) void {
        if (self.commandsRefused()) return;
        self.noteCommandKey();
        const home = sys.env("HOME") orelse "/";
        var line: [600]u8 = undefined;
        var full: [std.fs.max_path_bytes]u8 = undefined;
        var value = namedIn(commands.group, self.commandLine(&line));
        if (std.mem.startsWith(u8, value, "~/")) value = std.fmt.bufPrint(&full, "{s}{s}", .{ home, value[1..] }) catch "";
        value = if (std.mem.lastIndexOfScalar(u8, value, '/')) |i| value[0..@max(i, 1)] else "";
        var scripts: [std.fs.max_path_bytes]u8 = undefined;
        if (value.len == 0 or value[0] != '/' or !printable(value) or !isDirectory(value)) {
            const bin = std.fmt.bufPrint(&scripts, "{s}/bin", .{home}) catch home;
            value = if (isDirectory(bin)) bin else home;
        }
        self.picker_kind = .program;
        self.message_len = 0;
        self.showDirectory(value);
        self.picker_open = true;
    }

    /// The program browsed to goes into the command; a new one still needs its key.
    fn commandChosen(self: *App, chosen: []const u8) void {
        var line: [600]u8 = undefined;
        var out: [std.fs.max_path_bytes + 700]u8 = undefined;
        const value = commandValue(&out, self.commandLine(&line), chosen) orelse return self.say(true, "a name with a quote in it cannot be used here", .{});
        self.editLine(value, 0);
        if (value[0] == ':') return self.say(false, "type the key in front, such as ctrl+alt+b, then Enter", .{});
        self.saveCommand();
    }

    fn renderCommands(self: *const App, w: *std.Io.Writer, width: usize, height: usize) !void {
        const list_h = height - 8;
        const count = self.commandCount();
        const top = if (self.row < list_h) 0 else self.row - list_h + 1;
        const name_w: usize = 21;
        var i = top;
        while (i < count and i - top < list_h) : (i += 1) {
            const sel = i == self.row;
            const row = self.commandRow(i);
            const system = row != null and row.?.system;
            if (system) try w.writeAll("\x1b[2m");
            if (sel) try w.writeAll("\x1b[7m");
            try w.writeAll(if (sel) "> " else "  ");
            if (sel and self.editing) {
                try self.renderEdit(w, width -| 5);
            } else if (row) |r| {
                try oneLine(w, r.key, name_w - 1);
                for (@min(r.key.len, name_w - 1)..name_w) |_| try w.writeByte(' ');
                const note: []const u8 = if (system) "  (system)" else "";
                try oneLine(w, if (std.mem.eql(u8, r.value, "none")) "(turned off)" else r.value, width -| (name_w + 3 + note.len));
                try w.writeAll(note);
            } else try w.writeAll("+ add a command");
            if (sel or system) try w.writeAll("\x1b[0m");
            try w.writeAll("\x1b[K\r\n");
        }
        try w.print("\x1b[{d};1H\x1b[2m", .{height - 4});
        try wrapped(w, "A key that runs a command or types one: KEY: run COMMAND, or KEY: type TEXT. Such as ctrl+alt+b: run ~/bin/backup.sh", width - 2);
        try w.writeAll("\x1b[0m");
        try self.renderMessage(w, width, height);
        const keys: [2][]const u8 = if (self.editing) .{
            " type KEY: run COMMAND   Left/Right/Home/End: move   Enter: save   Esc: cancel",
            " Enter: save   Esc: cancel   arrows, Home, End: move",
        } else if (self.user) .{
            " Up/Down: move   Left/Right: group   Enter: edit   f: browse   d: delete   S: system settings (sudo)   q: quit",
            " Arrows: move  Enter: edit  f: browse  d: delete  S: system (sudo)  q: quit",
        } else .{
            " Up/Down: move   Left/Right: group   Enter: edit   f: browse   d: delete   q: quit",
            " Arrows: move  Enter: edit  f: browse  d: delete  q: quit",
        };
        try w.print("\x1b[{d};1H\x1b[7m", .{height});
        try padded(w, if (keys[0].len <= width) keys[0] else keys[1], width);
        try w.writeAll("\x1b[0m");
    }

    fn renderMessage(self: *const App, w: *std.Io.Writer, width: usize, height: usize) !void {
        try w.print("\x1b[{d};1H", .{height - 1});
        if (self.message_len == 0) return;
        if (self.message_bad) try w.writeAll("\x1b[31;1m") else try w.writeAll("\x1b[32m");
        try w.writeAll(self.message[0..@min(self.message_len, width)]);
        try w.writeAll("\x1b[0m");
    }

    /// Only names the terminal can be shown as they are: no control characters, and valid UTF-8.
    fn printable(name: []const u8) bool {
        for (name) |c| if (c < 32 or c == 127) return false;
        var it = (std.unicode.Utf8View.init(name) catch return false).iterator();
        while (it.nextCodepoint()) |c| if (c >= 0x80 and c < 0xA0) return false;
        return true;
    }

    fn isDirectory(name: []const u8) bool {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const z = sys.pathZ(&b, name) orelse return false;
        const dir = std.c.opendir(z.ptr) orelse return false;
        _ = std.c.closedir(dir);
        return true;
    }

    fn isPicture(name: []const u8) bool {
        for ([_][]const u8{ ".png", ".jpg", ".jpeg" }) |end| if (std.ascii.endsWithIgnoreCase(name, end)) return true;
        return false;
    }

    fn isFont(name: []const u8) bool {
        for ([_][]const u8{ ".psf", ".psfu", ".psf.gz", ".psfu.gz", ".ttf", ".otf" }) |end| if (std.ascii.endsWithIgnoreCase(name, end)) return true;
        return false;
    }

    /// Whether the browser offers this file for the setting it was opened on.
    fn offers(self: *const App, name: []const u8, full: []const u8) bool {
        return switch (self.picker_kind) {
            .picture => isPicture(name),
            .font_file => isFont(name),
            .program => runnable(full),
            .file => true,
            .folder, .font, .mode, .display => false,
        };
    }

    fn runnable(name: []const u8) bool {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const z = sys.pathZ(&b, name) orelse return false;
        return access(z.ptr, 1) == 0; // X_OK
    }

    /// `./` (this folder, when a folder is wanted), `../`, the folders, then the files.
    fn showDirectory(self: *App, name: []const u8) void {
        var keep: [std.fs.max_path_bytes]u8 = undefined;
        const n = @min(name.len, keep.len);
        @memcpy(keep[0..n], name[0..n]);
        @memcpy(self.browse_buf[0..n], keep[0..n]);
        self.browse_len = n;
        self.freeFonts();
        self.pick_filter_len = 0;
        self.pick_row = 0;

        var list: std.ArrayList([]u8) = .empty;
        if (self.picker_kind == .folder) addChoice(self.allocator, &list, "./");
        if (!std.mem.eql(u8, self.browseDir(), "/")) addChoice(self.allocator, &list, "../");
        const fixed = list.items.len;
        var zb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&zb, self.browseDir())) |z| if (std.c.opendir(z.ptr)) |dir| {
            defer _ = std.c.closedir(dir);
            while (std.c.readdir(dir)) |e| {
                if (list.items.len >= 5000) break;
                const entry = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
                if (std.mem.eql(u8, entry, ".") or std.mem.eql(u8, entry, "..") or !printable(entry)) continue;
                var full: [std.fs.max_path_bytes]u8 = undefined;
                const p = std.fmt.bufPrint(&full, "{s}/{s}", .{ self.browseDir(), entry }) catch continue;
                // A link, or a filesystem that does not say: look.
                const folder = e.type == std.c.DT.DIR or ((e.type == std.c.DT.LNK or e.type == std.c.DT.UNKNOWN) and isDirectory(p));
                if (folder) {
                    var named: [300]u8 = undefined;
                    addChoice(self.allocator, &list, std.fmt.bufPrint(&named, "{s}/", .{entry}) catch continue);
                } else if ((e.type == std.c.DT.REG or e.type == std.c.DT.LNK or e.type == std.c.DT.UNKNOWN) and self.offers(entry, p)) {
                    addChoice(self.allocator, &list, entry);
                }
            }
        };
        std.mem.sort([]u8, list.items[fixed..], {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                const a_folder = std.mem.endsWith(u8, a, "/");
                if (a_folder != std.mem.endsWith(u8, b, "/")) return a_folder;
                return std.ascii.lessThanIgnoreCase(a, b);
            }
        }.less);
        self.fonts = list.toOwnedSlice(self.allocator) catch &.{};
        // Start on the first thing in the folder, not on the way out of it.
        if (self.picker_kind != .folder and fixed > 0 and self.pickCount() > fixed) self.pick_row = fixed;
    }

    fn browseUp(self: *App) void {
        const dir = self.browseDir();
        const i = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return;
        self.showDirectory(dir[0..@max(i, 1)]);
    }

    /// Enter or Right on an entry: into a folder, or take the file.
    fn browseChoose(self: *App, chosen: []const u8, take: bool) void {
        if (std.mem.eql(u8, chosen, "../")) return self.browseUp();
        var full: [std.fs.max_path_bytes]u8 = undefined;
        const sep: []const u8 = if (std.mem.eql(u8, self.browseDir(), "/")) "" else "/";
        const name = std.mem.trimEnd(u8, chosen, "/");
        const p = if (std.mem.eql(u8, chosen, "./")) self.browseDir() else std.fmt.bufPrint(&full, "{s}{s}{s}", .{ self.browseDir(), sep, name }) catch return;
        if (!std.mem.eql(u8, chosen, "./") and std.mem.endsWith(u8, chosen, "/")) return self.showDirectory(p);
        if (!take) return;
        if (self.inCommands()) {
            self.picker_open = false;
            return self.commandChosen(p);
        }
        var value: [2 * std.fs.max_path_bytes]u8 = undefined;
        const whole = self.chosenValue(&value, p) orelse return;
        self.picker_open = false;
        self.apply(whole);
    }

    /// The setting's new value for the file chosen: it joins the other fallback fonts, and keeps
    /// the fallback command's arguments. Null, with a message, when it cannot be written there.
    fn chosenValue(self: *App, out: []u8, chosen: []const u8) ?[]const u8 {
        const key = self.selected();
        const list = std.mem.eql(u8, key.name, "fallback-fonts");
        const command = std.mem.eql(u8, key.name, "fallback");
        var w: std.Io.Writer = .fixed(out);
        if ((list or command) and std.mem.indexOfAny(u8, chosen, if (list) ", " else " ") != null) {
            self.picker_open = false;
            self.say(true, "{s}: a name with a {s} cannot be used here", .{ key.name, if (list) "space or comma" else "space" });
            return null;
        }
        const old = self.current(key).text;
        if (list) {
            var it = std.mem.tokenizeAny(u8, old, ", ");
            var there = false;
            while (it.next()) |one| {
                there = there or std.mem.eql(u8, one, chosen);
                w.print("{s}{s}", .{ if (w.end == 0) "" else ", ", one }) catch return null;
            }
            if (!there) w.print("{s}{s}", .{ if (w.end == 0) "" else ", ", chosen }) catch return null;
        } else if (command) {
            const trimmed = std.mem.trimStart(u8, old, " \t");
            const args = if (std.mem.indexOfAny(u8, trimmed, " \t")) |i| trimmed[i..] else "";
            w.print("{s}{s}", .{ chosen, args }) catch return null;
        } else w.writeAll(chosen) catch return null;
        return w.buffered();
    }

    /// The modes or connector names the display hardware reports. A user who may not open /dev/dri/card*
    /// (it is root:video) gets the same from /sys/class/drm, which anyone may read; it has no refresh rate.
    fn listDisplays(self: *App, modes: bool, list: *std.ArrayList([]u8)) void {
        var opened = false;
        var n: u32 = 0;
        while (n < 8) : (n += 1) {
            var pb: [32]u8 = undefined;
            const card = std.fmt.bufPrintSentinel(&pb, "/dev/dri/card{d}", .{n}, 0) catch continue;
            const fd = sys.open(card.ptr, sys.O_RDWR | sys.O_CLOEXEC);
            if (fd < 0) continue;
            defer _ = sys.close(fd);
            opened = true;
            var dev: drm.Device = .{ .fd = fd };
            dev.listChoices(self.allocator, modes, list);
        }
        if (!opened) self.listDisplaysFromSysfs(modes, list);
    }

    fn listDisplaysFromSysfs(self: *App, modes: bool, list: *std.ArrayList([]u8)) void {
        self.listDisplaysUnder("/sys/class/drm", modes, list);
    }

    fn listDisplaysUnder(self: *App, root: [:0]const u8, modes: bool, list: *std.ArrayList([]u8)) void {
        const dir = std.c.opendir(root.ptr) orelse return;
        defer _ = std.c.closedir(dir);
        while (std.c.readdir(dir)) |e| {
            const entry = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
            // card1-HDMI-A-1: a connector of card1.
            if (!std.mem.startsWith(u8, entry, "card")) continue;
            const dash = std.mem.indexOfScalar(u8, entry, '-') orelse continue;
            const name = entry[dash + 1 ..];
            if (std.mem.startsWith(u8, name, "Writeback")) continue;
            var pb: [160]u8 = undefined;
            const status_path = std.fmt.bufPrint(&pb, "{s}/{s}/status", .{ root, entry }) catch continue;
            const status = sys.readFile(self.allocator, status_path, 64) catch continue;
            defer self.allocator.free(status);
            if (!std.mem.startsWith(u8, status, "connected")) continue;
            if (!modes) {
                addChoice(self.allocator, list, name);
                continue;
            }
            const mpath = std.fmt.bufPrint(&pb, "{s}/{s}/modes", .{ root, entry }) catch continue;
            const text = sys.readFile(self.allocator, mpath, 16384) catch continue;
            defer self.allocator.free(text);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |l| {
                if (l.len == 0 or l[l.len - 1] == 'i') continue; // interlaced
                addChoice(self.allocator, list, l);
            }
        }
    }

    fn addChoice(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), text: []const u8) void {
        for (list.items) |t| if (std.mem.eql(u8, t, text)) return;
        const copy = allocator.dupe(u8, text) catch return;
        list.append(allocator, copy) catch allocator.free(copy);
    }

    fn pickMatches(self: *const App, name: []const u8) bool {
        // Hidden files are shown only when the search starts with a dot.
        if (self.browsing() and name.len > 0 and name[0] == '.' and !std.mem.eql(u8, name, "./") and !std.mem.eql(u8, name, "../")) {
            if (self.pick_filter_len == 0 or self.pick_filter[0] != '.') return false;
        }
        if (self.pick_filter_len == 0) return true;
        const needle = self.pick_filter[0..self.pick_filter_len];
        if (name.len < needle.len) return false;
        var i: usize = 0;
        while (i + needle.len <= name.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(name[i..][0..needle.len], needle)) return true;
        }
        return false;
    }

    fn pickCount(self: *const App) usize {
        var n: usize = 0;
        for (self.fonts) |f| if (self.pickMatches(f)) {
            n += 1;
        };
        return n;
    }

    fn pickAt(self: *const App, index: usize) ?[]const u8 {
        var n: usize = 0;
        for (self.fonts) |f| if (self.pickMatches(f)) {
            if (n == index) return f;
            n += 1;
        };
        return null;
    }

    fn handlePicker(self: *App, input: Input) void {
        switch (input) {
            .esc => self.picker_open = false,
            .up => self.pick_row -|= 1,
            .down => self.pick_row = @min(self.pick_row + 1, self.pickCount() -| 1),
            .page_up => self.pick_row -|= 10,
            .page_down => self.pick_row = @min(self.pick_row + 10, self.pickCount() -| 1),
            .left => if (self.browsing()) self.browseUp(),
            .right => if (self.browsing()) {
                if (self.pickAt(self.pick_row)) |chosen| self.browseChoose(chosen, false);
            },
            .enter => {
                if (self.browsing()) {
                    if (self.pickAt(self.pick_row)) |chosen| self.browseChoose(chosen, true);
                    return;
                }
                const chosen = self.pickAt(self.pick_row) orelse return;
                self.picker_open = false;
                // `apply` reads `fonts`, and checks the file loads before it writes anything.
                var copy: [512]u8 = undefined;
                const n = @min(chosen.len, copy.len);
                @memcpy(copy[0..n], chosen[0..n]);
                self.apply(copy[0..n]);
            },
            .backspace => {
                if (self.browsing() and self.pick_filter_len == 0) return self.browseUp();
                while (self.pick_filter_len > 0) {
                    self.pick_filter_len -= 1;
                    if (self.pick_filter[self.pick_filter_len] & 0xC0 != 0x80) break;
                }
                self.pick_row = 0;
            },
            .char => |c| if (c >= 32 and c != 127 and self.pick_filter_len < self.pick_filter.len) {
                self.pick_filter[self.pick_filter_len] = c;
                self.pick_filter_len += 1;
                self.pick_row = 0;
            },
            else => {},
        }
    }

    fn path(self: *const App) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// The settings this menu shows: all of them, or those a user may set.
    fn isShown(self: *const App, info: *const help.Info) bool {
        _ = self;
        _ = info;
        return true;
    }

    /// In the user's menu, a setting only the administrator may change.
    fn adminOnly(self: *const App, name: []const u8) bool {
        return self.user and !config.userMay(name);
    }

    fn groupSize(self: *const App, g: usize) usize {
        // Commands are for every console: not shown while editing one console's settings.
        if (g == commands_group) return if (self.vt == 0) self.commandCount() else 0;
        var n: usize = 0;
        for (&help.table) |*i| if (std.mem.eql(u8, i.group, help.groups[g]) and self.isShown(i)) {
            n += 1;
        };
        return n;
    }

    fn firstGroup(self: *const App) usize {
        for (0..help.groups.len) |g| if (self.groupSize(g) > 0) return g;
        return 0;
    }

    /// Reads both files again. A file that cannot be read shows as empty, with
    /// the reason in the message; changes are refused while /etc's is unusable.
    pub fn reload(self: *App) void {
        var problem: configtool.Problem = .{};
        self.etc.deinit();
        self.etc = configtool.loadDoc(self.allocator, configtool.etcPath(), &problem) catch blk: {
            self.say(true, "{s}: {s}", .{ configtool.etcPath(), problem.text() });
            break :blk ini.Document.init(self.allocator);
        };
        if (self.mine) |*m| {
            m.deinit();
            self.mine = configtool.loadDoc(self.allocator, self.path(), &problem) catch blk: {
                self.say(true, "{s}: {s}", .{ self.path(), problem.text() });
                break :blk ini.Document.init(self.allocator);
            };
        }
        var dbuf: [std.fs.max_path_bytes]u8 = undefined;
        self.defaults.deinit();
        self.defaults = configtool.loadDoc(self.allocator, configtool.defaultsPath(&dbuf), &problem) catch ini.Document.init(self.allocator);
    }

    fn say(self: *App, bad: bool, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.message);
        w.print(fmt, args) catch {};
        self.message_len = w.buffered().len;
        self.message_bad = bad;
    }

    fn layers(self: *const App) config.Layers {
        return .{ .user = if (self.mine) |*m| m else null, .etc = &self.etc, .defaults = &self.defaults };
    }

    /// The settings of the group on show, in menu order.
    fn rowCount(self: *const App) usize {
        return self.groupSize(self.group);
    }

    pub fn rowInfo(self: *const App, index: usize) *const help.Info {
        var n: usize = 0;
        for (&help.table) |*i| if (std.mem.eql(u8, i.group, help.groups[self.group]) and self.isShown(i)) {
            if (n == index) return i;
            n += 1;
        };
        unreachable;
    }

    /// Puts the menu on the setting called `name` (for tests).
    fn selectName(self: *App, name: []const u8) void {
        for (help.groups, 0..) |_, g| {
            if (g == commands_group) continue;
            self.group = g;
            for (0..self.groupSize(g)) |r| {
                self.row = r;
                if (std.mem.eql(u8, self.rowInfo(r).name, name)) return;
            }
        }
        unreachable;
    }

    fn selected(self: *const App) *const config.Key {
        return config.find(self.rowInfo(self.row).name).?;
    }

    fn current(self: *const App, key: *const config.Key) config.Value {
        return config.lookup(self.layers(), self.vt, key);
    }

    fn apply(self: *App, value: ?[]const u8) void {
        const key = self.selected();
        if (self.refused()) return;
        // The same value again changes nothing, and in your own file would pin it over the system's.
        if (value) |v| if (std.mem.eql(u8, v, self.current(key).text) and !(self.mineHas(key))) {
            self.say(false, "{s}: unchanged", .{key.name});
            return;
        };
        // Writing waits for the disk, which can take long on a busy machine: say so first.
        self.say(false, "Saving {s} ...", .{key.name});
        if (self.redraw) |f| f(self);
        var problem: configtool.Problem = .{};
        if (self.user and config.isLocked(&self.etc, key.name)) {
            self.say(true, "{s}: the administrator has locked this setting", .{key.name});
            return;
        }
        if (configtool.change(self.allocator, self.path(), self.user, self.vt, key.name, value, &problem)) {
            self.reload();
            self.saved = true;
            if (value) |v| self.say(false, "Saved: {s} = {s}   (consoles read it again by themselves)", .{ key.name, if (v.len == 0) "(empty)" else v }) else self.say(false, "Saved: {s} is back to its default", .{key.name});
        } else self.say(true, "{s}: {s}", .{ key.name, problem.text() });
    }

    /// Whether the file being edited sets `key` itself.
    fn mineHas(self: *const App, key: *const config.Key) bool {
        var gbuf: [24]u8 = undefined;
        const g = if (self.vt == 0) config.group else (std.fmt.bufPrint(&gbuf, "vt:{d}", .{self.vt}) catch config.group);
        const doc: *const ini.Document = if (self.mine) |*m| m else &self.etc;
        return doc.has(g, key.name);
    }

    fn locked(self: *const App) bool {
        return self.user and config.isLocked(&self.etc, self.selected().name);
    }

    /// Says why the selected setting cannot be changed from here, if it cannot.
    fn refused(self: *App) bool {
        if (self.adminOnly(self.selected().name)) {
            self.say(true, "{s}: an administrator setting. Press S to change the system's settings (asks for sudo)", .{self.selected().name});
            return true;
        }
        return false;
    }

    /// The start of the character before `i`, and of the one after: a UTF-8 character goes whole.
    fn before(self: *const App, i: usize) usize {
        var n = i;
        while (n > 0) {
            n -= 1;
            if (self.buf[n] & 0xC0 != 0x80) break;
        }
        return n;
    }

    fn after(self: *const App, i: usize) usize {
        var n = @min(i + 1, self.len);
        while (n < self.len and self.buf[n] & 0xC0 == 0x80) n += 1;
        return n;
    }

    fn cut(self: *App, from: usize, to: usize) void {
        std.mem.copyForwards(u8, self.buf[from .. self.len - (to - from)], self.buf[to..self.len]);
        self.len -= to - from;
    }

    /// The value being typed, with the cursor underlined. A long one is shown from where the cursor
    /// is still in sight, within `room` bytes.
    fn renderEdit(self: *const App, w: *std.Io.Writer, room: usize) !void {
        var from = self.at -| (room -| 1);
        while (from < self.len and self.buf[from] & 0xC0 == 0x80) from += 1;
        var to = @min(self.len, from + room);
        while (to > self.at and to < self.len and self.buf[to] & 0xC0 == 0x80) to -= 1;
        const next = self.after(self.at);
        const under: []const u8 = if (self.at < self.len) self.buf[self.at..next] else "_";
        try w.print("[{s}\x1b[27;4m{s}\x1b[24;7m{s}]", .{ self.buf[from..self.at], under, if (next < to) self.buf[next..to] else "" });
    }

    fn startEditing(self: *App) void {
        if (self.refused()) return;
        if (self.locked()) return self.say(true, "{s}: the administrator has locked this setting", .{self.selected().name});
        const v = self.current(self.selected()).text;
        // Saving a cut-off value would damage it.
        if (v.len > self.buf.len) return self.say(true, "{s}: too long to edit here; edit the file", .{self.selected().name});
        self.len = v.len;
        @memcpy(self.buf[0..self.len], v[0..self.len]);
        self.at = self.len;
        self.editing = true;
        self.message_len = 0;
    }

    /// Enter on a setting: a switch flips, a choice moves to the next one, and
    /// anything else is typed.
    /// The next colour scheme: the built-in ones, then the scheme files there are (the system's, and
    /// the caller's own).
    fn cycleSchemes(self: *App, now: []const u8) void {
        var files: std.ArrayList([]u8) = .empty;
        defer {
            for (files.items) |n| self.allocator.free(n);
            files.deinit(self.allocator);
        }
        userscheme.fileNames(self.allocator, sys.env("HOME"), &termcore.schemefiles.system_dirs, &files);
        const builtin_count = config.color_schemes.len;
        const total = builtin_count + files.items.len;
        var next: usize = 0;
        for (0..total) |i| {
            if (std.mem.eql(u8, self.schemeAt(i, files.items), now)) next = (i + 1) % total;
        }
        self.apply(self.schemeAt(next, files.items));
    }

    fn schemeAt(_: *App, i: usize, files: []const []u8) []const u8 {
        return if (i < config.color_schemes.len) config.color_schemes[i] else files[i - config.color_schemes.len];
    }

    fn activate(self: *App) void {
        const key = self.selected();
        if (self.refused()) return;
        if (self.locked()) return self.say(true, "{s}: the administrator has locked this setting", .{key.name});
        if (std.mem.eql(u8, key.name, "font")) return self.openPicker(.font);
        if (std.mem.eql(u8, key.name, "mode")) return self.openPicker(.mode);
        if (std.mem.eql(u8, key.name, "display")) return self.openPicker(.display);
        const now = self.current(key).text;
        if (key.kind == .boolean) {
            self.apply(if (std.mem.eql(u8, now, "true")) "false" else "true");
        } else if (key.open_choices and std.mem.eql(u8, key.name, "color-scheme")) {
            self.cycleSchemes(now);
        } else if (key.choices.len > 0) {
            const choices = key.choices;
            var next: usize = 0;
            for (choices, 0..) |c, i| if (std.mem.eql(u8, c, now)) {
                next = (i + 1) % choices.len;
            };
            self.apply(choices[next]);
        } else self.startEditing();
    }

    pub fn handle(self: *App, input: Input) void {
        if (input == .other) return;
        if (self.audit_open) {
            switch (input) {
                .char => |c| if (c == 'q' or c == 'Q') {
                    self.quit = true;
                } else if (c == 'b' or c == 'B') {
                    self.audit_open = false;
                },
                .esc, .enter => self.audit_open = false,
                else => {},
            }
            return;
        }
        if (self.picker_open) return self.handlePicker(input);
        if (self.editing) {
            switch (input) {
                .enter => {
                    if (self.inCommands()) return self.saveCommand();
                    self.editing = false;
                    self.apply(self.buf[0..self.len]);
                },
                .esc => {
                    self.editing = false;
                    self.say(false, "not changed", .{});
                },
                .left => self.at = self.before(self.at),
                .right => self.at = self.after(self.at),
                .page_up => self.at = 0, // Home
                .page_down => self.at = self.len, // End
                .backspace => {
                    const from = self.before(self.at);
                    self.cut(from, self.at);
                    self.at = from;
                },
                .delete => self.cut(self.at, self.after(self.at)),
                .char => |c| if ((c >= 32 and c != 127) and self.len < self.buf.len) {
                    std.mem.copyBackwards(u8, self.buf[self.at + 1 .. self.len + 1], self.buf[self.at..self.len]);
                    self.buf[self.at] = c;
                    self.len += 1;
                    self.at += 1;
                },
                else => {},
            }
            return;
        }
        // The Commands list is not made of settings: its own keys first.
        if (self.inCommands()) switch (input) {
            .enter => return self.editCommand(),
            .delete => return self.deleteCommand(),
            .char => |c| switch (c) {
                ' ', 'e' => return self.editCommand(),
                'r', 'd' => return self.deleteCommand(),
                'f' => return self.browseCommand(),
                else => {},
            },
            else => {},
        };
        switch (input) {
            .up => self.row -|= 1,
            .down => self.row = @min(self.row + 1, self.rowCount() - 1),
            .page_up => self.row = 0,
            .page_down => self.row = self.rowCount() - 1,
            .left => self.moveGroup(false),
            .right, .tab => self.moveGroup(true),
            .enter => self.activate(),
            .esc => self.requestQuit(),
            .backspace, .delete, .other => {},
            .char => |c| switch (c) {
                'q', 'Q' => self.requestQuit(),
                'k' => self.handle(.up),
                'j' => self.handle(.down),
                'h' => self.handle(.left),
                'l' => self.handle(.right),
                ' ' => self.activate(),
                'e' => if (self.selected().kind != .boolean and (self.selected().choices.len == 0 or self.selected().open_choices)) self.startEditing() else self.activate(),
                'r', 'd' => self.apply(null),
                'f' => self.openBrowser(),
                's', 'S' => if (self.user) {
                    self.elevate = true;
                    self.quit = true;
                },
                else => {},
            },
        }
    }

    fn moveGroup(self: *App, forward: bool) void {
        const n = help.groups.len;
        // A user's menu has groups with nothing in them: step over those.
        var tries: usize = 0;
        while (tries < n) : (tries += 1) {
            self.group = if (forward) (self.group + 1) % n else (self.group + n - 1) % n;
            if (self.groupSize(self.group) > 0) break;
        }
        self.row = 0;
        self.message_len = 0;
    }

    fn renderAudit(self: *const App, w: *std.Io.Writer, width: usize, height: usize) !void {
        _ = height;
        try w.writeAll("\x1b[7;31m");
        try padded(w, " Mistakes in the settings file", width);
        try w.print("\x1b[0m\r\n\r\n {s}\r\n\r\n", .{self.path()});
        var lines = std.mem.splitScalar(u8, self.audit_buf[0..self.audit_len], '\n');
        while (lines.next()) |l| if (l.len > 0) {
            try w.writeAll(" \x1b[31m\u{2022}\x1b[0m ");
            try w.writeAll(l[0..@min(l.len, width - 4)]);
            try w.writeAll("\r\n");
        };
        try w.writeAll("\r\n The console ignores a setting it cannot use. Fix it from the menu (b), or leave it (q).\r\n\r\n");
        try w.writeAll("\x1b[7m");
        try padded(w, " b / Enter: back to the menu   q: quit anyway", width);
        try w.writeAll("\x1b[0m");
    }

    fn renderPicker(self: *const App, w: *std.Io.Writer, width: usize, height: usize) !void {
        try w.writeAll("\x1b[7m");
        try padded(w, switch (self.picker_kind) {
            .font => " Choose a font   (PSF and monospace TrueType found on this system)",
            .mode => " Choose a display mode   (what the connected display reports)",
            .display => " Choose a display   (the connected ones)",
            .picture => " Choose a picture   (PNG and JPEG)",
            .folder => " Choose a folder",
            .font_file => " Choose a font file   (PSF and TrueType)",
            .program => " Choose a program",
            .file => " Choose a file",
        }, width);
        // A long path shows its end, from a whole character.
        var from = self.browse_len -| (width -| 2);
        while (from < self.browse_len and self.browse_buf[from] & 0xC0 == 0x80) from += 1;
        const where: []const u8 = if (self.browsing()) self.browse_buf[from..self.browse_len] else "";
        try w.print("\x1b[0m\r\n Search: {s}_\r\n {s}\r\n", .{ self.pick_filter[0..self.pick_filter_len], where });
        const list_h = height - 6;
        const count = self.pickCount();
        const top = if (self.pick_row < list_h) 0 else self.pick_row - list_h + 1;
        var shown: usize = 0;
        var i = top;
        while (i < count and shown < list_h) : ({
            i += 1;
            shown += 1;
        }) {
            const name = self.pickAt(i).?;
            const sel = i == self.pick_row;
            if (sel) try w.writeAll("\x1b[7m");
            try w.writeAll(if (sel) "> " else "  ");
            const label = if (name.len == 0) (if (self.picker_kind == .font) "(the built-in font)" else "(the default)") else if (self.picker_kind == .folder and std.mem.eql(u8, name, "./")) "./   (use this folder)" else name;
            var end = @min(label.len, width - 3);
            while (end > 0 and end < label.len and label[end] & 0xC0 == 0x80) end -= 1;
            try padded(w, label[0..end], width - 2);
            if (sel) try w.writeAll("\x1b[0m");
            try w.writeAll("\r\n");
        }
        if (count == 0) try w.writeAll("  nothing matches\r\n");
        // In the browser the whole list includes the hidden files, so only what is shown is counted.
        if (self.browsing()) {
            try w.print("\x1b[{d};1H\x1b[2m {d} shown\x1b[0m", .{ height - 1, count });
        } else try w.print("\x1b[{d};1H\x1b[2m {d} of {d}\x1b[0m", .{ height - 1, count, self.fonts.len });
        try w.print("\x1b[{d};1H\x1b[7m", .{height});
        try padded(w, if (self.browsing()) " type: search  Up/Down: move  Right: open  Left: back  Enter: use  Esc: cancel" else " type: search   Up/Down: move   Enter: use this   Esc: cancel", width);
        try w.writeAll("\x1b[0m");
    }

    /// Draws the whole screen: `cols` by `rows` characters, ANSI.
    /// Columns the tabs from `first` to `last` take.
    fn tabsWidth(self: *const App, first: usize, last: usize) usize {
        var n: usize = 0;
        for (help.groups[first .. last + 1], first..) |g, i| if (self.groupSize(i) > 0) {
            n += g.len + 2;
        };
        return n;
    }

    pub fn render(self: *const App, w: *std.Io.Writer, cols: usize, rows: usize) !void {
        const width = @max(cols, 40);
        const height = @max(rows, 12);
        try w.writeAll("\x1b[H\x1b[2J");
        if (self.audit_open) return self.renderAudit(w, width, height);
        if (self.picker_open) return self.renderPicker(w, width, height);
        // Title.
        try w.writeAll("\x1b[7m");
        var title: [512]u8 = undefined;
        const whose = if (self.user) "your" else "the system's";
        const t = if (self.vt == 0)
            std.fmt.bufPrint(&title, " dkconsole: {s} settings   {s}", .{ whose, self.path() }) catch ""
        else
            std.fmt.bufPrint(&title, " dkconsole: {s} settings for tty{d}   {s}", .{ whose, self.vt, self.path() }) catch "";
        try padded(w, t, width);
        try w.writeAll("\x1b[0m\r\n");
        if (self.saved) try w.writeAll("\x1b[s\x1b[1;" ++ "1H\x1b[7;32m \u{2713} saved \x1b[0m\x1b[u");
        // Groups.
        var first: usize = 0;
        while (first < self.group and self.tabsWidth(first, self.group) > width -| 2) first += 1;
        var used: usize = 0;
        if (first > 0) try w.writeAll("<");
        for (help.groups, 0..) |g, i| {
            if (i < first or self.groupSize(i) == 0) continue;
            used += g.len + 2;
            if (i > self.group and used > width -| 2) {
                try w.writeAll(">");
                break;
            }
            if (i == self.group) try w.print("\x1b[7m {s} \x1b[0m", .{g}) else try w.print(" {s} ", .{g});
        }
        try w.writeAll("\r\n\r\n");

        if (self.inCommands()) return self.renderCommands(w, width, height);

        // Settings: leave the title, groups, blank, help (2), message and keys (2) lines.
        const list_h = height - 8;
        const count = self.rowCount();
        const top = if (self.row < list_h) 0 else self.row - list_h + 1;
        const name_w: usize = 21;
        var shown: usize = 0;
        var i = top;
        while (i < count and shown < list_h) : ({
            i += 1;
            shown += 1;
        }) {
            const info = self.rowInfo(i);
            const key = config.find(info.name).?;
            const v = self.current(key);
            const sel = i == self.row;
            const grey = self.adminOnly(info.name);
            if (grey) try w.writeAll("\x1b[2m");
            if (sel) try w.writeAll("\x1b[7m");
            try w.writeAll(if (sel) "> " else "  ");
            try padded(w, info.name, name_w);
            if (sel and self.editing) {
                try self.renderEdit(w, width -| (name_w + 5));
            } else {
                const shown_value = if (v.text.len == 0) emptyMeans(info.name) else v.text;
                const mine = if (self.user) v.source == .user else (v.source == .etc or v.source == .vt);
                const is_locked = self.user and config.isLocked(&self.etc, info.name);
                const lock_note = "  (locked by the administrator)";
                const taken = 2 + name_w + (if (mine) @as(usize, 3) else 0) + (if (is_locked) lock_note.len else 0);
                try oneLine(w, shown_value, width -| taken -| 1);
                if (mine) try w.writeAll("  *");
                if (is_locked) try w.writeAll(lock_note);
            }
            if (sel or grey) try w.writeAll("\x1b[0m");
            try w.writeAll("\x1b[K\r\n");
        }
        // Help for the setting, wrapped to two lines.
        try w.print("\x1b[{d};1H", .{height - 4});
        const sel_info = self.rowInfo(self.row);
        try w.writeAll("\x1b[2m");
        try wrapped(w, sel_info.help, width - 2);
        try w.writeAll("\x1b[0m");
        try self.renderMessage(w, width, height);
        // Keys. The short line fits 80 columns.
        try w.print("\x1b[{d};1H\x1b[7m", .{height});
        const keys: [2][]const u8 = if (self.editing) .{
            " type the value   Left/Right/Home/End: move   Backspace/Delete: erase   Enter: save   Esc: cancel",
            " Enter: save   Esc: cancel   arrows, Home, End: move   Backspace, Delete",
        } else if (std.mem.eql(u8, self.selected().name, "font") and !self.adminOnly("font")) if (self.user) .{
            " Up/Down: move   Left/Right: group   Enter: choose   f: browse   r: default   S: system settings (sudo)   q: quit",
            " Arrows: move  Enter: choose  f: browse  r: default  S: system (sudo)  q: quit",
        } else .{
            " Up/Down: move   Left/Right: group   Enter: choose   f: browse   r: default   q: quit",
            " Arrows: move  Enter: choose  f: browse  r: default  q: quit",
        } else if (browses(self.selected().name) != null and !self.adminOnly(self.selected().name)) if (self.user) .{
            " Up/Down: move   Left/Right: group   Enter: type it   f: browse   r: default   S: system settings (sudo)   q: quit",
            " Arrows: move  Enter: type it  f: browse  r: default  S: system (sudo)  q: quit",
        } else .{
            " Up/Down: move   Left/Right: group   Enter: type it   f: browse   r: default   q: quit",
            " Arrows: move  Enter: type it  f: browse  r: default  q: quit",
        } else if (self.user) .{
            " Up/Down: move  Left/Right: group  Enter: change  r: default  S: system settings (sudo)  q: quit   grey: administrator only",
            " Arrows: move  Enter: change  r: default  S: system (sudo)  q: quit",
        } else .{
            " Up/Down: move   Left/Right: group   Enter: change (font: choose)   r: default   q: quit   * set in the file",
            " Arrows: move  Enter: change  r: default  q: quit  *: set in the file",
        };
        try padded(w, if (keys[0].len <= width) keys[0] else keys[1], width);
        try w.writeAll("\x1b[0m");
    }
};

/// A command line with the program just browsed to: its key and arguments are kept. A new one has
/// no key yet.
fn commandValue(out: []u8, old: []const u8, chosen: []const u8) ?[]const u8 {
    var quoted_buf: [std.fs.max_path_bytes + 2]u8 = undefined;
    // The shell would split or expand a name like this.
    const plain = std.mem.indexOfAny(u8, chosen, " \t'\"\\$`&|;<>()*?[]#!{}") == null;
    const path = if (plain) chosen else quoted: {
        if (std.mem.indexOfScalar(u8, chosen, '\'') != null) return null;
        break :quoted std.fmt.bufPrint(&quoted_buf, "'{s}'", .{chosen}) catch return null;
    };
    const parsed = (commands.parse(old) catch null) orelse {
        const key = if (commands.split(old)) |line| line.key else |_| "";
        return std.fmt.bufPrint(out, "{s}: run {s}", .{ key, path }) catch null;
    };
    const text = parsed.text;
    const end = if (text[0] == '\'')
        (if (std.mem.indexOfScalarPos(u8, text, 1, '\'')) |i| i + 1 else text.len)
    else
        std.mem.indexOfAny(u8, text, " \t") orelse text.len;
    const key = (commands.split(old) catch return null).key;
    return std.fmt.bufPrint(out, "{s}: {s} {s}{s}", .{ key, @tagName(parsed.kind), path, text[end..] }) catch null;
}

test "browsing for a command keeps its key and arguments" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(": run /bin/x", commandValue(&out, "", "/bin/x").?);
    try std.testing.expectEqualStrings("f5: run /bin/x", commandValue(&out, "f5: none", "/bin/x").?);
    try std.testing.expectEqualStrings("f5: type /bin/new -a b", commandValue(&out, "f5: type old -a b", "/bin/new").?);
    try std.testing.expectEqualStrings("f5: run '/a b/c' -v", commandValue(&out, "f5: run '/old one' -v", "/a b/c").?);
    try std.testing.expect(commandValue(&out, "", "/it's here") == null);
    try std.testing.expectEqualStrings("~/bin/x", App.namedIn("commands", "f5: run ~/bin/x -a"));
    try std.testing.expectEqualStrings("/a b/c", App.namedIn("commands", "f5: run '/a b/c' -v"));
}

test "the Commands list adds, edits and deletes, as many as you like" {
    const a = testing.allocator;
    var nb: [64]u8 = undefined;
    const file = sys.testPath(&nb, "commands.toml");
    _ = std.c.unlink(file.ptr);
    defer _ = std.c.unlink(file.ptr);
    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a), .mine = ini.Document.init(a), .user = true };
    defer app.deinit();
    @memcpy(app.path_buf[0..file.len], file);
    app.path_len = file.len;
    app.group = App.commands_group;
    try testing.expectEqual(@as(usize, 1), app.rowCount());
    var buf: [16384]u8 = undefined;
    for ("abcdefghijkl", 0..) |letter, i| {
        app.row = app.rowCount() - 1;
        app.handle(.enter);
        for ("ctrl+alt+") |ch| app.handle(.{ .char = ch });
        app.handle(.{ .char = letter });
        app.handle(.page_down);
        for ("htop") |ch| app.handle(.{ .char = ch });
        app.handle(.enter);
        try testing.expect(!app.editing);
        try testing.expectEqual(i + 2, app.rowCount());
    }
    var w: std.Io.Writer = .fixed(&buf);
    try app.render(&w, 80, 30);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "ctrl+alt+l") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "+ add a command") != null);
    // A key in use is refused and the line kept.
    app.row = app.rowCount() - 1;
    app.handle(.enter);
    for ("ctrl+alt+a") |ch| app.handle(.{ .char = ch });
    app.handle(.page_down);
    app.handle(.{ .char = 'x' });
    app.handle(.enter);
    try testing.expect(app.editing and app.message_bad);
    app.handle(.esc);
    // Editing one moves it; deleting takes it away.
    app.row = 0;
    app.handle(.enter);
    app.handle(.page_up);
    for (0.."ctrl+alt+a".len) |_| app.handle(.delete);
    for ("f9") |ch| app.handle(.{ .char = ch });
    app.handle(.enter);
    try testing.expectEqualStrings("run htop", app.mine.?.get("commands", "f9").?);
    try testing.expect(app.mine.?.get("commands", "ctrl+alt+a") == null);
    try testing.expectEqual(@as(usize, 13), app.rowCount());
    app.row = 0;
    app.handle(.{ .char = 'd' });
    try testing.expectEqual(@as(usize, 12), app.rowCount());
}

fn emptyMeans(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "screenshot-dir")) return "(~/Pictures, or home)";
    if (std.mem.eql(u8, name, "record-dir")) return "(~/Videos, or home)";
    return "(empty)";
}

/// A value on one line: its end when it is too long (of a path, the file's name says most), and
/// nothing the terminal would act on.
fn oneLine(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    var from: usize = 0;
    if (text.len > width) {
        try w.writeAll("..."[0..@min(3, width)]);
        from = text.len - (width -| 3);
        while (from < text.len and text[from] & 0xC0 == 0x80) from += 1;
    }
    for (text[from..]) |c| try w.writeByte(if (c < 32 or c == 127) '?' else c);
}

fn padded(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    const n = @min(text.len, width);
    try w.writeAll(text[0..n]);
    for (n..width) |_| try w.writeByte(' ');
}

fn wrapped(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    var line: usize = 0;
    var lines: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| {
        if (line > 0 and line + 1 + word.len > width) {
            lines += 1;
            if (lines >= 2) return;
            try w.writeAll("\r\n");
            line = 0;
        }
        if (line > 0) {
            try w.writeByte(' ');
            line += 1;
        }
        try w.writeAll(word);
        line += word.len;
    }
}

// ---- the terminal ------------------------------------------------------------

const TIOCGWINSZ = 0x5413;

fn size() struct { cols: usize, rows: usize } {
    var ws: std.posix.winsize = undefined;
    if (sys.ioctl(1, TIOCGWINSZ, &ws) == 0 and ws.col > 0 and ws.row > 0) return .{ .cols = ws.col, .rows = ws.row };
    return .{ .cols = 80, .rows = 24 };
}

/// One screen of output: enough for a terminal of 500 by 200 characters.
var screen_buf: [512 << 10]u8 = undefined;

fn drawNow(app: *App) void {
    var w: std.Io.Writer = .fixed(&screen_buf);
    const sz = size();
    app.render(&w, sz.cols, sz.rows) catch {};
    sys.writeAllFd(1, w.buffered()) catch {};
}

/// Runs the menu; returns the exit status, or null when it should be started again as root.
fn session(allocator: std.mem.Allocator, vt: u32, user: bool) ?u8 {
    if (std.c.isatty(0) == 0 or std.c.isatty(1) == 0) {
        sys.print(2, "dkconsole: the menu needs a terminal; use `dkconsole config list/get/set` in scripts\n", .{});
        return 1;
    }
    var saved: std.c.termios = undefined;
    if (std.c.tcgetattr(0, &saved) != 0) {
        sys.print(2, "dkconsole: cannot read the terminal's settings\n", .{});
        return 1;
    }
    var raw = saved;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.c.V.MIN)] = 1;
    raw.cc[@backingInt(std.c.V.TIME)] = 0;
    _ = std.c.tcsetattr(0, .FLUSH, &raw);
    // The alternate screen keeps the user's own screen intact; the cursor is hidden while browsing.
    sys.print(1, "\x1b[?1049h\x1b[?25l", .{});
    defer {
        sys.print(1, "\x1b[?25h\x1b[?1049l", .{});
        _ = std.c.tcsetattr(0, .FLUSH, &saved);
    }

    var app = App.init(allocator, vt, user);
    defer app.deinit();
    app.redraw = &drawNow;
    var inbuf: [64]u8 = undefined;
    // The start of a key whose end has not arrived yet.
    var held: usize = 0;
    while (!app.quit) {
        var w: std.Io.Writer = .fixed(&screen_buf);
        const sz = size();
        app.render(&w, sz.cols, sz.rows) catch {};
        sys.writeAllFd(1, w.buffered()) catch return 1;
        const n = sys.read(0, inbuf[held..].ptr, inbuf.len - held);
        if (n <= 0) break;
        var rest: []const u8 = inbuf[0 .. held + @as(usize, @intCast(n))];
        while (parseInput(rest)) |p| {
            app.handle(p.input);
            rest = rest[p.len..];
        }
        held = if (rest.len < inbuf.len) rest.len else 0; // a key longer than the buffer is dropped
        std.mem.copyForwards(u8, inbuf[0..held], rest[0..held]);
    }
    return if (app.elevate) null else 0;
}

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub fn run(allocator: std.mem.Allocator, vt: u32, user_flag: bool) u8 {
    // Without root only the user's own file can be changed.
    const user = user_flag or sys.geteuid() != 0;
    if (session(allocator, vt, user)) |status| return status;
    return runAsRoot(allocator, vt);
}

/// `sudo dkconsole config tui`, in place of this process. The settings a test or an unusual
/// install points at (DKCONSOLE_CONFIG and the like) are handed on, as sudo clears them.
fn runAsRoot(allocator: std.mem.Allocator, vt: u32) u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.c.readlink("/proc/self/exe", &exe_buf, exe_buf.len - 1);
    if (n <= 0) {
        sys.print(2, "dkconsole: cannot tell where this program is; run it with sudo yourself\n", .{});
        return 1;
    }
    exe_buf[@intCast(n)] = 0;
    var args: std.ArrayList(?[*:0]const u8) = .empty;
    var keep: std.ArrayList([:0]u8) = .empty;
    args.append(allocator, "sudo") catch return 1;
    args.append(allocator, "env") catch return 1;
    for ([_][:0]const u8{ "DKCONSOLE_CONFIG", "DKCONSOLE_DATA_DIR", "TERM" }) |name| {
        const v = sys.env(name) orelse continue;
        const pair = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ name, v }, 0) catch return 1;
        keep.append(allocator, pair) catch return 1;
        args.append(allocator, pair.ptr) catch return 1;
    }
    args.append(allocator, @ptrCast(&exe_buf)) catch return 1;
    args.append(allocator, "config") catch return 1;
    args.append(allocator, "tui") catch return 1;
    if (vt != 0) {
        const num = std.fmt.allocPrintSentinel(allocator, "{d}", .{vt}, 0) catch return 1;
        args.append(allocator, "--vt") catch return 1;
        args.append(allocator, num.ptr) catch return 1;
    }
    args.append(allocator, null) catch return 1;
    const argv: [*:null]const ?[*:0]const u8 = @ptrCast(args.items.ptr);
    _ = execvp("sudo", argv);
    sys.print(2, "dkconsole: cannot run sudo; run `sudo dkconsole config tui` yourself\n", .{});
    return 1;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "keys are read, with arrows and a lone Escape told apart" {
    try testing.expectEqual(Input.up, parseInput("\x1b[A").?.input);
    try testing.expectEqual(@as(usize, 3), parseInput("\x1b[B").?.len);
    try testing.expectEqual(Input.esc, parseInput("\x1b").?.input);
    try testing.expectEqual(@as(usize, 1), parseInput("\x1b").?.len);
    try testing.expectEqual(Input.enter, parseInput("\r").?.input);
    try testing.expectEqual(Input.backspace, parseInput("\x7f").?.input);
    try testing.expectEqual(Input.page_down, parseInput("\x1b[6~").?.input);
    try testing.expectEqual(@as(u8, 'q'), parseInput("q").?.input.char);
    try testing.expect(parseInput("") == null);
}

test "the menu moves between groups and rows, and draws them" {
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .etc = ini.Document.init(testing.allocator), .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    var buf: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "dkconsole: the system's settings") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "mode") != null);

    app.handle(.down);
    try testing.expectEqual(@as(usize, 1), app.row);
    app.handle(.up);
    app.handle(.up);
    try testing.expectEqual(@as(usize, 0), app.row);
    app.handle(.right);
    try testing.expectEqual(@as(usize, 1), app.group);
    try testing.expectEqualStrings("Fonts", help.groups[app.group]);
    app.handle(.{ .char = 'h' });
    app.handle(.left);
    try testing.expectEqual(help.groups.len - 1, app.group);
    // Every group has at least one setting and every row can be drawn.
    for (0..help.groups.len) |_| {
        app.handle(.right);
        for (0..app.rowCount()) |_| {
            var w2: std.Io.Writer = .fixed(&buf);
            try app.render(&w2, 60, 16);
            app.handle(.down);
        }
    }
    app.handle(.{ .char = 'q' });
    try testing.expect(app.quit);
}

test "a user's menu shows every setting, greys the administrator's, and offers sudo for them" {
    const etc = try ini.Document.parse(testing.allocator, "[console]\nlocked = \"scrollbar\"\n");
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .user = true, .etc = etc, .defaults = ini.Document.init(testing.allocator), .mine = ini.Document.init(testing.allocator) };
    defer app.deinit(); // frees what the document in `app` holds
    // Every setting has a row, and the administrator's are the ones a user may not set.
    var rows: usize = 0;
    var admin: usize = 0;
    for (0..help.groups.len) |g| {
        if (g == App.commands_group) continue;
        app.group = g;
        rows += app.rowCount();
        for (0..app.rowCount()) |r| {
            if (app.adminOnly(app.rowInfo(r).name)) admin += 1;
        }
    }
    try testing.expectEqual(config.keys.len, rows);
    try testing.expect(admin > 0 and admin < rows);

    // An administrator setting refuses Enter, and says how to change it.
    var found = false;
    for (0..help.groups.len) |g| {
        if (g == App.commands_group) continue;
        app.group = g;
        for (0..app.rowCount()) |r| if (std.mem.eql(u8, app.rowInfo(r).name, "login-program")) {
            app.row = r;
            app.handle(.enter);
            try testing.expect(!app.editing and app.message_bad);
            var buf: [16384]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try app.render(&w, 100, 24);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "Press S") != null);
            found = true;
        };
    }
    try testing.expect(found);

    // A setting the administrator locked refuses too.
    found = false;
    for (0..help.groups.len) |g| {
        if (g == App.commands_group) continue;
        app.group = g;
        for (0..app.rowCount()) |r| if (std.mem.eql(u8, app.rowInfo(r).name, "scrollbar")) {
            app.row = r;
            app.handle(.enter);
            try testing.expect(!app.editing and app.message_bad);
            var buf: [16384]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try app.render(&w, 100, 24);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "locked") != null);
            found = true;
        };
    }
    try testing.expect(found);

    // S leaves the menu to be run again as root.
    app.handle(.{ .char = 'S' });
    try testing.expect(app.quit and app.elevate);
}

test "the font chooser narrows by what is typed, and leaving checks the file" {
    const a = testing.allocator;
    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a) };
    defer app.deinit();
    app.fonts = try a.alloc([]u8, 3);
    app.fonts[0] = try a.dupe(u8, "");
    app.fonts[1] = try a.dupe(u8, "spleen-16");
    app.fonts[2] = try a.dupe(u8, "/usr/share/fonts/DejaVuSansMono.ttf");
    app.picker_open = true;
    try testing.expectEqual(@as(usize, 3), app.pickCount());
    for ("dejavu") |c| app.handle(.{ .char = c });
    try testing.expectEqual(@as(usize, 1), app.pickCount());
    try testing.expectEqualStrings("/usr/share/fonts/DejaVuSansMono.ttf", app.pickAt(0).?);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "DejaVuSansMono") != null);
    app.handle(.esc);
    try testing.expect(!app.picker_open);

    // A file with a bad value holds the menu open at q, and says which.
    var f: std.Io.Writer = .fixed(&app.audit_buf);
    try f.writeAll("[console] scale = 9: out of range\n");
    app.audit_len = f.buffered().len;
    app.audit_open = true;
    var w2: std.Io.Writer = .fixed(&buf);
    try app.render(&w2, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "scale = 9") != null);
    app.handle(.enter);
    try testing.expect(!app.audit_open and !app.quit);
    app.audit_open = true;
    app.handle(.{ .char = 'q' });
    try testing.expect(app.quit);
}

test "typing a value is edited in place, and Escape drops it" {
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .etc = ini.Document.init(testing.allocator), .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    app.group = 5; // Terminal: term, a free-text setting
    app.row = 0;
    app.handle(.enter);
    try testing.expect(app.editing);
    for ("1920x1080") |c| app.handle(.{ .char = c });
    app.handle(.backspace);
    try testing.expectEqualStrings("xterm-256color1920x108", app.buf[0..app.len]);
    app.handle(.esc);
    try testing.expect(!app.editing);
    try testing.expect(!app.quit);
    var buf: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "not changed") != null);
}

test "the display lists can be read from sysfs without opening the card" {
    var nb: [64]u8 = undefined;
    const root = sys.testPath(&nb, "drm");
    var b: [6][96]u8 = undefined;
    const on = try std.fmt.bufPrintSentinel(&b[0], "{s}/card1-HDMI-A-1", .{root}, 0);
    const off = try std.fmt.bufPrintSentinel(&b[1], "{s}/card1-DP-1", .{root}, 0);
    const on_status = try std.fmt.bufPrintSentinel(&b[2], "{s}/status", .{on}, 0);
    const on_modes = try std.fmt.bufPrintSentinel(&b[3], "{s}/modes", .{on}, 0);
    const off_status = try std.fmt.bufPrintSentinel(&b[4], "{s}/status", .{off}, 0);
    for ([_][:0]const u8{ root, on, off }) |d| sys.makeDir(d);
    defer {
        for ([_][:0]const u8{ on_status, on_modes, off_status }) |f| _ = sys.unlink(f.ptr);
        for ([_][:0]const u8{ on, off, root }) |d| _ = std.os.linux.rmdir(d.ptr);
    }
    try sys.writeFileAtomic(on_status, "connected\n");
    try sys.writeFileAtomic(on_modes, "1920x1080\n1920x1080i\n1920x1080\n1280x720\n");
    try sys.writeFileAtomic(off_status, "disconnected\n");
    var app: App = undefined;
    app.allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |modes| {
        var list: std.ArrayList([]u8) = .empty;
        defer {
            for (list.items) |t| std.testing.allocator.free(t);
            list.deinit(std.testing.allocator);
        }
        app.listDisplaysUnder(root, modes, &list);
        const want: []const []const u8 = if (modes) &.{ "1920x1080", "1280x720" } else &.{"HDMI-A-1"};
        try std.testing.expectEqual(want.len, list.items.len);
        for (want, list.items) |w, got| try std.testing.expectEqualStrings(w, got);
    }
}

test "the cursor moves through a value being typed, and edits where it is" {
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .etc = ini.Document.init(testing.allocator), .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    app.editing = true;
    for ("a\\ b") |c| app.handle(.{ .char = c });
    app.handle(.left);
    app.handle(.left);
    app.handle(.backspace);
    try testing.expectEqualStrings("a b", app.buf[0..app.len]);
    app.handle(.page_up);
    app.handle(.delete);
    app.handle(.{ .char = 'z' });
    try testing.expectEqualStrings("z b", app.buf[0..app.len]);
    app.handle(.page_down);
    app.handle(.right);
    app.handle(.delete);
    // A two-byte letter is stepped over and erased whole.
    for ("\u{e9}") |c| app.handle(.{ .char = c });
    app.handle(.left);
    app.handle(.right);
    app.handle(.backspace);
    try testing.expectEqualStrings("z b", app.buf[0..app.len]);
    try testing.expectEqual(Input.delete, parseInput("\x1b[3~").?.input);
}

test "a key the menu has no use for is ignored whole, and half a key waits for the rest" {
    for ([_][]const u8{ "\x1bOP", "\x1b[15~", "\x1b[2~", "\x1b[1;5C", "\x1b[Z" }) |seq| {
        const p = parseInput(seq).?;
        try testing.expect(p.input != .esc);
        try testing.expectEqual(seq.len, p.len);
    }
    try testing.expect(parseInput("\x1b[") == null);
    try testing.expect(parseInput("\x1b[1;5") == null);
    try testing.expectEqual(Input.esc, parseInput("\x1b").?.input);
}

test "a long value is edited whole" {
    var etc = ini.Document.init(testing.allocator);
    const long = "/bin/getty " ++ @as([300]u8, @splat('x'));
    _ = try etc.set("console", "fallback", long);
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .etc = etc, .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    for (0..help.groups.len) |g| {
        if (g == App.commands_group) continue;
        app.group = g;
        for (0..app.rowCount()) |r| if (std.mem.eql(u8, app.rowInfo(r).name, "fallback")) {
            app.row = r;
            app.startEditing();
            try testing.expectEqualStrings(long, app.buf[0..app.len]);
            return;
        };
    }
    return error.NoSuchRow;
}

test "the menu fits 80 columns, whichever group is chosen" {
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .user = true, .mine = ini.Document.init(testing.allocator), .etc = ini.Document.init(testing.allocator), .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    var buf: [16384]u8 = undefined;
    for (0..help.groups.len) |g| {
        app.group = g;
        var w: std.Io.Writer = .fixed(&buf);
        try app.render(&w, 80, 24);
        const out = w.buffered();
        try testing.expect(std.mem.indexOf(u8, out, "q: quit") != null);
        try testing.expect(std.mem.indexOf(u8, out, help.groups[g]) != null);
        // The tab line, without its colour codes.
        const start = std.mem.indexOf(u8, out, "\r\n").? + 2;
        const end = std.mem.indexOfPos(u8, out, start, "\r\n").?;
        var columns: usize = 0;
        var escape = false;
        for (out[start..end]) |ch| {
            if (ch == 0x1b) escape = true;
            if (!escape) columns += 1;
            if (escape and std.ascii.isAlphabetic(ch)) escape = false;
        }
        try testing.expect(columns <= 80);
    }
}

test "leaving the menu looks at the file, and stays while a value in it is bad" {
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .etc = ini.Document.init(testing.allocator), .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    var nb: [64]u8 = undefined;
    const path = sys.testPath(&nb, "menu-leave.toml");
    defer _ = sys.unlink(path.ptr);
    @memcpy(app.path_buf[0..path.len], path);
    app.path_len = path.len;
    try sys.writeFileAtomic(path, "[console]\nscale = 9\n");
    app.handle(.{ .char = 'q' });
    try testing.expect(app.audit_open and !app.quit);
    app.audit_open = false;
    try sys.writeFileAtomic(path, "[console]\nscale = 2\n");
    app.handle(.{ .char = 'q' });
    try testing.expect(app.quit);
}

test "the file browser shows folders and pictures, walks them, and saves the one chosen" {
    const a = testing.allocator;
    var nb: [64]u8 = undefined;
    const root = sys.testPath(&nb, "browse");
    var b: [8][128]u8 = undefined;
    const sub = try std.fmt.bufPrintSentinel(&b[0], "{s}/more", .{root}, 0);
    const hidden = try std.fmt.bufPrintSentinel(&b[1], "{s}/.hidden.png", .{root}, 0);
    const picture = try std.fmt.bufPrintSentinel(&b[2], "{s}/a.png", .{root}, 0);
    const text = try std.fmt.bufPrintSentinel(&b[3], "{s}/notes.txt", .{root}, 0);
    const hostile = try std.fmt.bufPrintSentinel(&b[4], "{s}/\x1b]0;x.png", .{root}, 0);
    const deep = try std.fmt.bufPrintSentinel(&b[5], "{s}/more/B.JPG", .{root}, 0);
    const settings = try std.fmt.bufPrintSentinel(&b[6], "{s}/config.toml", .{root}, 0);
    sys.makeDir(root);
    sys.makeDir(sub);
    defer {
        for ([_][:0]const u8{ hidden, picture, text, hostile, deep, settings }) |p| _ = sys.unlink(p.ptr);
        _ = std.os.linux.rmdir(sub.ptr);
        _ = std.os.linux.rmdir(root.ptr);
    }
    for ([_][:0]const u8{ hidden, picture, text, hostile }) |p| try sys.writeFileAtomic(p, "x");
    // The smallest real picture: the setting refuses a file that is none.
    try sys.writeFileAtomic(deep, @import("imgdecode.zig").test_png);

    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a) };
    defer app.deinit();
    @memcpy(app.path_buf[0..settings.len], settings);
    app.path_len = settings.len;
    app.picker_kind = .picture;
    app.picker_open = true;
    app.showDirectory(root);
    try testing.expectEqual(@as(usize, 3), app.pickCount());
    try testing.expectEqualStrings("../", app.pickAt(0).?);
    try testing.expectEqualStrings("more/", app.pickAt(1).?);
    try testing.expectEqualStrings("a.png", app.pickAt(2).?);
    var screen: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&screen);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "Choose a picture") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\x1b]0;") == null);

    app.handle(.{ .char = '.' }); // hidden files, when asked for
    var found = false;
    for (0..app.pickCount()) |i| {
        if (std.mem.eql(u8, app.pickAt(i).?, ".hidden.png")) found = true;
    }
    try testing.expect(found);
    app.handle(.backspace);
    app.pick_row = 1;
    app.handle(.right);
    try testing.expectEqualStrings(sub, app.browseDir());
    app.handle(.left);
    try testing.expectEqualStrings(root, app.browseDir());
    app.pick_row = 1;
    app.handle(.enter);
    try testing.expectEqualStrings(sub, app.browseDir());
    try testing.expectEqualStrings("B.JPG", app.pickAt(app.pick_row).?);
    app.selectName("background-image");
    app.handle(.enter);
    try testing.expect(!app.picker_open);
    var problem: configtool.Problem = .{};
    var doc = try configtool.loadDoc(a, settings, &problem);
    defer doc.deinit();
    try testing.expectEqualStrings(deep, doc.get("console", "background-image").?);
}

test "f browses only for the settings that name a file or a folder" {
    const a = testing.allocator;
    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a) };
    defer app.deinit();
    app.selectName("status-left");
    app.handle(.{ .char = 'f' });
    try testing.expect(!app.picker_open);
    app.selectName("screenshot-dir");
    app.handle(.{ .char = 'f' });
    try testing.expect(app.picker_open);
    try testing.expectEqualStrings("./", app.pickAt(0).?);
    var screen: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&screen);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "use this folder") != null);
    app.handle(.esc);
    try testing.expect(!app.picker_open);
    var w2: std.Io.Writer = .fixed(&screen);
    try app.render(&w2, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "f: browse") != null);
}

test "every setting that names a file or a folder can be browsed" {
    for ([_][]const u8{ "background-image", "screenshot-dir", "record-dir", "font", "fallback-fonts", "login-program", "fallback", "issue-file" }) |name| {
        try testing.expect(config.find(name) != null);
        try testing.expect(App.browses(name) != null);
    }
}

test "a chosen program keeps the command's arguments, and a chosen font joins the others" {
    const a = testing.allocator;
    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a) };
    defer app.deinit();
    var out: [512]u8 = undefined;
    app.selectName("fallback");
    try testing.expectEqualStrings("/usr/sbin/getty --noclear tty%N linux", app.chosenValue(&out, "/usr/sbin/getty").?);
    try testing.expectEqualStrings("/sbin/agetty", App.namedIn("fallback", app.current(app.selected()).text));
    try testing.expect(app.chosenValue(&out, "/opt/my programs/getty") == null);
    _ = try app.etc.set("console", "fallback-fonts", "/f/a.psfu, /f/b.ttf");
    app.selectName("fallback-fonts");
    try testing.expectEqualStrings("/f/a.psfu, /f/b.ttf, /g/c.psf", app.chosenValue(&out, "/g/c.psf").?);
    try testing.expectEqualStrings("/f/a.psfu, /f/b.ttf", app.chosenValue(&out, "/f/b.ttf").?);
    try testing.expectEqualStrings("/f/b.ttf", App.namedIn("fallback-fonts", app.current(app.selected()).text));
    app.selectName("issue-file");
    try testing.expectEqualStrings("/etc/my issue", app.chosenValue(&out, "/etc/my issue").?);
}

test "the browser offers the kind of file the setting wants" {
    const a = testing.allocator;
    var root_buf: [64]u8 = undefined;
    const root = sys.testPath(&root_buf, "browse-kinds");
    sys.makeDir(root);
    var names: [4][96]u8 = undefined;
    const font = try std.fmt.bufPrintSentinel(&names[0], "{s}/a.psfu.gz", .{root}, 0);
    const picture = try std.fmt.bufPrintSentinel(&names[1], "{s}/b.png", .{root}, 0);
    const program = try std.fmt.bufPrintSentinel(&names[2], "{s}/run-me", .{root}, 0);
    const text = try std.fmt.bufPrintSentinel(&names[3], "{s}/notes", .{root}, 0);
    defer {
        for ([_][:0]const u8{ font, picture, program, text }) |p| _ = sys.unlink(p.ptr);
        _ = std.os.linux.rmdir(root.ptr);
    }
    for ([_][:0]const u8{ font, picture, program, text }) |p| try sys.writeFileAtomic(p, "x");
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(program.ptr, 0o755));
    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a) };
    defer app.deinit();
    for ([_]struct { kind: @TypeOf(app.picker_kind), first: []const u8, count: usize }{
        .{ .kind = .font_file, .first = "a.psfu.gz", .count = 2 },
        .{ .kind = .program, .first = "run-me", .count = 2 },
        .{ .kind = .file, .first = "a.psfu.gz", .count = 5 },
    }) |want| {
        app.picker_kind = want.kind;
        app.showDirectory(root);
        try testing.expectEqual(want.count, app.pickCount());
        try testing.expectEqualStrings(want.first, app.pickAt(1).?);
    }
}

test "a long or odd value stays on one line in the list" {
    const a = testing.allocator;
    var app: App = .{ .allocator = a, .vt = 0, .etc = ini.Document.init(a), .defaults = ini.Document.init(a) };
    defer app.deinit();
    _ = try app.etc.set("console", "background-image", "/a" ++ "/x\x1b]0;title\x07/and-a-name-that-goes-on-and-on-and-on-and-on-and-on/last.png");
    app.selectName("background-image");
    var screen: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&screen);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\x1b]0;") == null);
    var lines = std.mem.splitSequence(u8, w.buffered(), "\r\n");
    while (lines.next()) |line| if (std.mem.indexOf(u8, line, "last.png")) |at| {
        const from = std.mem.indexOf(u8, line, "background-image").?;
        try testing.expect(at + "last.png  *".len - from <= 78);
        return;
    };
    return error.NameNotShown;
}
