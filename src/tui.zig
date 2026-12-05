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
const config = @import("config.zig");
const configtool = @import("configtool.zig");
const help = @import("settings_help.zig");
const ini = @import("tomlcfg.zig");
const sys = @import("sys.zig");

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
    tab,
    char: u8,
};

/// The first key in `bytes` and how many bytes it took; null when `bytes` is empty.
pub fn parseInput(bytes: []const u8) ?struct { input: Input, len: usize } {
    if (bytes.len == 0) return null;
    const c = bytes[0];
    if (c == 0x1b) {
        if (bytes.len >= 3 and (bytes[1] == '[' or bytes[1] == 'O')) {
            const i: ?Input = switch (bytes[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .page_up, // Home
                'F' => .page_down, // End
                else => null,
            };
            if (i) |input| return .{ .input = input, .len = 3 };
            // ESC [ 5 ~ and 6 ~; anything else of that shape is dropped whole.
            if (bytes.len >= 4 and bytes[3] == '~') {
                return .{ .input = switch (bytes[2]) {
                    '5', '1' => .page_up,
                    '6', '4' => .page_down,
                    else => .esc,
                }, .len = 4 };
            }
            return .{ .input = .esc, .len = 3 };
        }
        return .{ .input = .esc, .len = 1 };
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
    etc: ini.Document,
    defaults: ini.Document,
    group: usize = 0,
    row: usize = 0,
    editing: bool = false,
    buf: [256]u8 = undefined,
    len: usize = 0,
    message: [320]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,
    quit: bool = false,

    pub fn init(allocator: std.mem.Allocator, vt: u32) App {
        var app: App = .{ .allocator = allocator, .vt = vt, .etc = ini.Document.init(allocator), .defaults = ini.Document.init(allocator) };
        app.reload();
        return app;
    }

    pub fn deinit(self: *App) void {
        self.etc.deinit();
        self.defaults.deinit();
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
        return .{ .etc = &self.etc, .defaults = &self.defaults };
    }

    /// The settings of the group on show, in menu order.
    fn rowCount(self: *const App) usize {
        var n: usize = 0;
        for (&help.table) |*i| if (std.mem.eql(u8, i.group, help.groups[self.group])) {
            n += 1;
        };
        return n;
    }

    pub fn rowInfo(self: *const App, index: usize) *const help.Info {
        var n: usize = 0;
        for (&help.table) |*i| if (std.mem.eql(u8, i.group, help.groups[self.group])) {
            if (n == index) return i;
            n += 1;
        };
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
        var problem: configtool.Problem = .{};
        if (configtool.change(self.allocator, self.vt, key.name, value, &problem)) {
            self.reload();
            if (value) |v| self.say(false, "{s} = {s}", .{ key.name, if (v.len == 0) "(empty)" else v }) else self.say(false, "{s} back to its default", .{key.name});
        } else self.say(true, "{s}: {s}", .{ key.name, problem.text() });
    }

    fn startEditing(self: *App) void {
        const v = self.current(self.selected()).text;
        self.len = @min(v.len, self.buf.len);
        @memcpy(self.buf[0..self.len], v[0..self.len]);
        self.editing = true;
        self.message_len = 0;
    }

    /// Enter on a setting: a switch flips, a choice moves to the next one, and
    /// anything else is typed.
    fn activate(self: *App) void {
        const key = self.selected();
        const now = self.current(key).text;
        if (key.kind == .boolean) {
            self.apply(if (std.mem.eql(u8, now, "true")) "false" else "true");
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
        if (self.editing) {
            switch (input) {
                .enter => {
                    self.editing = false;
                    self.apply(self.buf[0..self.len]);
                },
                .esc => {
                    self.editing = false;
                    self.say(false, "not changed", .{});
                },
                .backspace => {
                    // A UTF-8 character goes whole.
                    while (self.len > 0) {
                        self.len -= 1;
                        if (self.buf[self.len] & 0xC0 != 0x80) break;
                    }
                },
                .char => |c| if ((c >= 32 and c != 127) and self.len < self.buf.len) {
                    self.buf[self.len] = c;
                    self.len += 1;
                },
                else => {},
            }
            return;
        }
        switch (input) {
            .up => self.row -|= 1,
            .down => self.row = @min(self.row + 1, self.rowCount() - 1),
            .page_up => self.row = 0,
            .page_down => self.row = self.rowCount() - 1,
            .left => self.moveGroup(false),
            .right, .tab => self.moveGroup(true),
            .enter => self.activate(),
            .esc => self.quit = true,
            .backspace => {},
            .char => |c| switch (c) {
                'q', 'Q' => self.quit = true,
                'k' => self.handle(.up),
                'j' => self.handle(.down),
                'h' => self.handle(.left),
                'l' => self.handle(.right),
                ' ' => self.activate(),
                'e' => if (self.selected().kind != .boolean and self.selected().choices.len == 0) self.startEditing() else self.activate(),
                'r', 'd' => self.apply(null),
                else => {},
            },
        }
    }

    fn moveGroup(self: *App, forward: bool) void {
        const n = help.groups.len;
        self.group = if (forward) (self.group + 1) % n else (self.group + n - 1) % n;
        self.row = 0;
        self.message_len = 0;
    }

    /// Draws the whole screen: `cols` by `rows` characters, ANSI.
    pub fn render(self: *const App, w: *std.Io.Writer, cols: usize, rows: usize) !void {
        const width = @max(cols, 40);
        const height = @max(rows, 12);
        try w.writeAll("\x1b[H\x1b[2J");
        // Title.
        try w.writeAll("\x1b[7m");
        var title: [96]u8 = undefined;
        const t = if (self.vt == 0)
            std.fmt.bufPrint(&title, " dkconsole settings   {s}", .{configtool.etcPath()}) catch ""
        else
            std.fmt.bufPrint(&title, " dkconsole settings for tty{d}   {s}", .{ self.vt, configtool.etcPath() }) catch "";
        try padded(w, t, width);
        try w.writeAll("\x1b[0m\r\n");
        // Groups.
        for (help.groups, 0..) |g, i| {
            if (i == self.group) try w.print("\x1b[7m {s} \x1b[0m", .{g}) else try w.print(" {s} ", .{g});
        }
        try w.writeAll("\r\n\r\n");

        // Settings: leave the title, groups, blank, help (2), message and keys (2) lines.
        const list_h = height - 8;
        const count = self.rowCount();
        const top = if (self.row < list_h) 0 else self.row - list_h + 1;
        const name_w: usize = 20;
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
            if (sel) try w.writeAll("\x1b[7m");
            try w.writeAll(if (sel) "> " else "  ");
            try padded(w, info.name, name_w);
            if (sel and self.editing) {
                try w.print("[{s}_]", .{self.buf[0..self.len]});
            } else {
                const shown_value = if (v.text.len == 0) "(empty)" else v.text;
                try w.print("{s}", .{shown_value});
                if (v.source == .etc or v.source == .vt) try w.writeAll("  *");
            }
            if (sel) try w.writeAll("\x1b[0m");
            try w.writeAll("\x1b[K\r\n");
        }
        // Help for the setting, wrapped to two lines.
        try w.print("\x1b[{d};1H", .{height - 4});
        const sel_info = self.rowInfo(self.row);
        try w.writeAll("\x1b[2m");
        try wrapped(w, sel_info.help, width - 2);
        try w.writeAll("\x1b[0m");
        // Message.
        try w.print("\x1b[{d};1H", .{height - 1});
        if (self.message_len > 0) {
            if (self.message_bad) try w.writeAll("\x1b[31;1m") else try w.writeAll("\x1b[32m");
            try w.writeAll(self.message[0..@min(self.message_len, width)]);
            try w.writeAll("\x1b[0m");
        }
        // Keys.
        try w.print("\x1b[{d};1H\x1b[7m", .{height});
        try padded(w, if (self.editing)
            " type the value   Enter: save   Esc: cancel   Backspace: delete"
        else
            " Up/Down: move   Left/Right: group   Enter: change   r: default   q: quit   * set in the file", width);
        try w.writeAll("\x1b[0m");
    }
};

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

pub fn run(allocator: std.mem.Allocator, vt: u32) u8 {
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

    var app = App.init(allocator, vt);
    defer app.deinit();
    var out: [16384]u8 = undefined;
    var inbuf: [64]u8 = undefined;
    while (!app.quit) {
        var w: std.Io.Writer = .fixed(&out);
        const sz = size();
        app.render(&w, sz.cols, sz.rows) catch {};
        sys.writeAllFd(1, w.buffered()) catch return 1;
        const n = sys.read(0, &inbuf, inbuf.len);
        if (n <= 0) break;
        var rest: []const u8 = inbuf[0..@intCast(n)];
        while (parseInput(rest)) |p| {
            app.handle(p.input);
            rest = rest[p.len..];
        }
    }
    return 0;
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
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "dkconsole settings") != null);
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

test "typing a value is edited in place, and Escape drops it" {
    var app: App = .{ .allocator = testing.allocator, .vt = 0, .etc = ini.Document.init(testing.allocator), .defaults = ini.Document.init(testing.allocator) };
    defer app.deinit();
    app.group = 0; // Display: mode, a free-text setting
    app.row = 0;
    app.handle(.enter);
    try testing.expect(app.editing);
    for ("1920x1080") |c| app.handle(.{ .char = c });
    app.handle(.backspace);
    try testing.expectEqualStrings("1920x108", app.buf[0..app.len]);
    app.handle(.esc);
    try testing.expect(!app.editing);
    try testing.expect(!app.quit);
    var buf: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try app.render(&w, 80, 24);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "not changed") != null);
}
