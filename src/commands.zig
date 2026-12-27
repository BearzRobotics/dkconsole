// SPDX-License-Identifier: GPL-2.0-or-later
//! The `[commands]` table: a key that runs a command in the background, or types one into the
//! current shell, or opens a graphical one full screen (app.zig). Each line is
//! `"ctrl+alt+b" = "background ~/bin/backup.sh"`, `"ctrl+alt+t" = "shell htop"` or
//! `"ctrl+alt+o" = "app obs"`; any number of them. `run` and `type` are the older words for the
//! two. The user's own come before the system's, and `"none"` takes one of the system's away.
//!
//! A command that is run gets the logged-in user's rights and groups, never more, and nothing of
//! the console's. Nothing here waits for it; its error messages are read as they come, and the
//! last of them kept to show if it fails.

const std = @import("std");
const binds = @import("binds.zig");
const ini = @import("tomlcfg.zig");
const sys = @import("sys.zig");

const linux = std.os.linux;

/// The table's name in a settings file, and in a `locked` list.
pub const group = "commands";

pub const Kind = enum { run, type, app };

pub const Command = struct {
    combo: binds.Combo,
    /// The key as the file writes it.
    key: []const u8,
    kind: Kind,
    /// The command line, or what is typed.
    text: []const u8,
    /// `background ...`, `shell ...` or `app ...`, as the file writes it and the help box lists it.
    shown: []const u8,
};

pub const Error = error{ Form, Key, Control, TooLong };

/// One line of the table; null for a key that is turned off.
pub fn parseEntry(key: []const u8, value: []const u8) Error!?Command {
    const combo = binds.parse(key) catch return error.Key;
    const shown = std.mem.trim(u8, value, " \t");
    if (shown.len == 0 or std.mem.eql(u8, shown, "none")) return null;
    if (shown.len > 400) return error.TooLong;
    for (shown) |ch| if (ch < 0x20 and ch != '\t' or ch == 0x7f) return error.Control;
    const space = std.mem.indexOfAny(u8, shown, " \t") orelse return error.Form;
    const word = shown[0..space];
    const kind: Kind = if (std.mem.eql(u8, word, "background"))
        .run
    else if (std.mem.eql(u8, word, "shell"))
        .type
    else
        std.meta.stringToEnum(Kind, word) orelse return error.Form;
    return .{ .combo = combo, .key = key, .kind = kind, .text = std.mem.trim(u8, shown[space..], " \t"), .shown = shown };
}

pub const Line = struct { key: []const u8, value: []const u8 };

/// `KEY: run COMMAND`, as the menu shows and takes a command, in its two parts.
pub fn split(line: []const u8) Error!Line {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Form;
    return .{ .key = std.mem.trim(u8, line[0..colon], " \t"), .value = std.mem.trim(u8, line[colon + 1 ..], " \t") };
}

pub fn parse(line: []const u8) Error!?Command {
    const parts = try split(line);
    return parseEntry(parts.key, parts.value);
}

pub fn explainRefusal(e: Error) []const u8 {
    return switch (e) {
        error.Form => "say where it runs: shell, background or app, such as background ~/bin/backup.sh",
        error.Key => "that key cannot be bound (such as ctrl+alt+b or shift+f5; a key that types needs ctrl, alt or super)",
        error.Control => "control characters cannot be used",
        error.TooLong => "too long (400 bytes at most)",
    };
}

/// Whether two keys are written for the same combination.
pub fn sameKey(a: []const u8, b: []const u8) bool {
    const x = binds.parse(a) catch return std.mem.eql(u8, a, b);
    const y = binds.parse(b) catch return false;
    return std.meta.eql(x, y);
}

/// The commands in force, read from the settings files where they are: no count is kept.
pub const Table = struct {
    /// The user's file, then the system's.
    docs: [2]?*const ini.Document = @splat(null),

    pub fn match(self: *const Table, code: u16, unshifted: u21, ctrl: bool, shift: bool, alt: bool, super: bool) ?Command {
        const wanted = binds.keyOf(code, unshifted);
        for (self.docs) |maybe| {
            const doc = maybe orelse continue;
            for (doc.keyNames(group)) |key| {
                const combo = binds.parse(key) catch continue;
                if (!binds.is(combo, wanted, ctrl, shift, alt, super)) continue;
                // A line that cannot be used leaves the key to the file below.
                return parseEntry(key, doc.get(group, key) orelse continue) catch continue;
            }
        }
        return null;
    }

    pub fn iterator(self: *const Table) Iterator {
        return .{ .table = self };
    }

    /// Each command once, in the order of the files.
    pub const Iterator = struct {
        table: *const Table,
        layer: usize = 0,
        index: usize = 0,

        pub fn next(self: *Iterator) ?Command {
            while (self.layer < self.table.docs.len) {
                const doc = self.table.docs[self.layer] orelse {
                    self.layer += 1;
                    continue;
                };
                const keys = doc.keyNames(group);
                if (self.index >= keys.len) {
                    self.layer += 1;
                    self.index = 0;
                    continue;
                }
                const key = keys[self.index];
                self.index += 1;
                const command = (parseEntry(key, doc.get(group, key) orelse continue) catch continue) orelse continue;
                // Only if it is the one the key would run.
                const found = self.table.lookup(command.combo) orelse continue;
                if (found.shown.ptr == command.shown.ptr) return command;
            }
            return null;
        }
    };

    fn lookup(self: *const Table, combo: binds.Combo) ?Command {
        return self.match(combo.code, 0, combo.ctrl, combo.shift, combo.alt, combo.super);
    }
};

/// Who a command runs as. Made before the fork: looking up groups is not for the child.
pub const User = struct {
    uid: u32,
    gid: u32,
    groups: [64]u32 = undefined,
    group_count: usize = 0,
    home: [:0]const u8,
    name: []const u8,
    shell: []const u8,

    extern fn getgrouplist(user: [*:0]const u8, group: u32, groups: [*]u32, ngroups: *c_int) c_int;

    /// The strings are copied into `buf`.
    pub fn lookup(uid: u32, buf: []u8) ?User {
        const pw = std.c.getpwuid(uid) orelse return null;
        const name = std.mem.span(pw.name orelse return null);
        const home = std.mem.span(pw.dir orelse return null);
        const shell = if (pw.shell) |s| std.mem.span(s) else "/bin/sh";
        const gid: u32 = pw.gid;
        var w: std.Io.Writer = .fixed(buf);
        w.print("{s}\x00{s}\x00{s}", .{ home, name, shell }) catch return null;
        const kept = w.buffered();
        const name_at = home.len + 1;
        const shell_at = name_at + name.len + 1;
        var user: User = .{
            .uid = uid,
            .gid = gid,
            .home = kept[0..home.len :0],
            .name = kept[name_at..][0..name.len],
            .shell = kept[shell_at..],
        };
        var n: c_int = user.groups.len;
        if (getgrouplist(@ptrCast(kept[name_at..].ptr), gid, &user.groups, &n) >= 0) {
            user.group_count = @intCast(@max(0, n));
        } else {
            // More groups than fit: the first ones, which getgrouplist has filled in or not at all.
            user.groups[0] = gid;
            user.group_count = 1;
        }
        return user;
    }
};

/// The exit status of a child that could not become the user.
const cannot_start = 125;

/// How much of what a command says on its error output is kept.
const said_max = 512;

pub const Environment = [*:null]const ?[*:0]const u8;

/// A command that has been started: running, or ended with something still holding its output.
pub const Running = struct {
    /// -1 once it has been reaped.
    pid: i32 = -1,
    /// Its process group, to end what it started at logout.
    group: i32 = -1,
    /// Its error output; -1 once closed.
    fd: i32 = -1,
    said: [said_max]u8 = undefined,
    said_len: usize = 0,
    /// The command line, for the message.
    line: [96]u8 = undefined,
    line_len: usize = 0,
    /// Ended by the console: how it exits is of no interest.
    quiet: bool = false,
    /// What `end` sends the group.
    stop: linux.SIG = .HUP,

    pub fn idle(self: *const Running) bool {
        return self.pid <= 0 and self.fd < 0;
    }

    pub fn command(self: *const Running) []const u8 {
        return self.line[0..self.line_len];
    }

    /// `inherited`, if given, is the environment the command gets instead of a login's: for a
    /// program already running as the user, in their desktop session. It is not used otherwise.
    pub fn start(self: *Running, line: []const u8, user: *const User, term: []const u8, inherited: ?Environment) error{Failed}!void {
        std.debug.assert(self.idle());
        var line_buf: [512]u8 = undefined;
        const line_z = std.fmt.bufPrintSentinel(&line_buf, "{s}", .{line}, 0) catch return error.Failed;

        var env_buf: [4096]u8 = undefined;
        var env_fixed: std.heap.FixedBufferAllocator = .init(&env_buf);
        const a = env_fixed.allocator();
        var envp: [10:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        const put = struct {
            fn one(alloc: std.mem.Allocator, list: *[10:null]?[*:0]const u8, at: *usize, comptime fmt: []const u8, args: anytype) error{Failed}!void {
                list[at.*] = (std.fmt.allocPrintSentinel(alloc, fmt, args, 0) catch return error.Failed).ptr;
                at.* += 1;
            }
        }.one;
        try put(a, &envp, &n, "HOME={s}", .{user.home});
        try put(a, &envp, &n, "USER={s}", .{user.name});
        try put(a, &envp, &n, "LOGNAME={s}", .{user.name});
        try put(a, &envp, &n, "SHELL={s}", .{user.shell});
        try put(a, &envp, &n, "TERM={s}", .{term});
        try put(a, &envp, &n, "PATH={s}/.local/bin:{s}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", .{ user.home, user.home });
        var runtime: [32]u8 = undefined;
        const runtime_dir = std.fmt.bufPrint(&runtime, "/run/user/{d}", .{user.uid}) catch return error.Failed;
        if (sys.exists(runtime_dir)) try put(a, &envp, &n, "XDG_RUNTIME_DIR={s}", .{runtime_dir});

        var ends: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })) != .SUCCESS) return error.Failed;
        errdefer _ = sys.close(ends[0]);
        defer _ = sys.close(ends[1]);
        // Ours does not wait; the command's end stays an ordinary pipe.
        const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
        if (linux.errno(linux.fcntl(ends[0], linux.F.SETFL, nonblock)) != .SUCCESS) return error.Failed;

        const own = if (user.uid == linux.getuid() and user.uid == linux.geteuid()) inherited else null;
        const home = if (own) |list| homeIn(list) orelse user.home else user.home;

        // Closed by the child once it has its own process group, so that `end` can reach it.
        var ready: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.Failed;
        defer _ = sys.close(ready[0]);

        // libc's fork: see sys.zig.
        const forked = std.c.fork();
        if (forked < 0) {
            _ = sys.close(ready[1]);
            return error.Failed;
        }
        if (forked == 0) {
            @import("vt.zig").forgetTaken();
            become(user, home, line_z, ends[1], ready, own orelse &envp);
        }
        _ = sys.close(ready[1]);
        var byte: [1]u8 = undefined;
        while (linux.errno(linux.read(ready[0], &byte, 1)) == .INTR) {}
        self.* = .{ .pid = @intCast(forked), .group = @intCast(forked), .fd = ends[0] };
        self.line_len = @min(line.len, self.line.len);
        @memcpy(self.line[0..self.line_len], line[0..self.line_len]);
    }

    fn homeIn(env: Environment) ?[:0]const u8 {
        var i: usize = 0;
        while (env[i]) |entry| : (i += 1) {
            const text = std.mem.span(entry);
            if (std.mem.startsWith(u8, text, "HOME=") and text.len > 5) return text[5..];
        }
        return null;
    }

    /// The child's side: only system calls, nothing that allocates or locks.
    fn become(user: *const User, home: [:0]const u8, line: [:0]const u8, errors: i32, ready: [2]i32, envp: [*:null]const ?[*:0]const u8) noreturn {
        @import("vt.zig").defaultSignals();
        _ = linux.setsid();
        _ = linux.close(ready[0]);
        _ = linux.close(ready[1]);
        const null_fd = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(null_fd) != .SUCCESS) linux.exit_group(cannot_start);
        if (linux.errno(linux.dup2(@intCast(null_fd), 0)) != .SUCCESS) linux.exit_group(cannot_start);
        if (linux.errno(linux.dup2(@intCast(null_fd), 1)) != .SUCCESS) linux.exit_group(cannot_start);
        if (linux.errno(linux.dup2(errors, 2)) != .SUCCESS) linux.exit_group(cannot_start);
        if (linux.errno(linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0)) != .SUCCESS) linux.exit_group(cannot_start);
        if (linux.geteuid() == 0) {
            if (linux.errno(linux.syscall2(.setgroups, user.group_count, @intFromPtr(&user.groups))) != .SUCCESS) linux.exit_group(cannot_start);
            if (linux.errno(linux.setresgid(user.gid, user.gid, user.gid)) != .SUCCESS) linux.exit_group(cannot_start);
            if (linux.errno(linux.setresuid(user.uid, user.uid, user.uid)) != .SUCCESS) linux.exit_group(cannot_start);
        }
        if (linux.getuid() != user.uid or linux.geteuid() != user.uid) linux.exit_group(cannot_start);
        _ = linux.syscall1(.umask, 0o022);
        if (linux.errno(linux.chdir(home.ptr)) != .SUCCESS) _ = linux.chdir("/");
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", line.ptr };
        _ = linux.execve("/bin/sh", &argv, envp);
        linux.exit_group(cannot_start);
    }

    /// Takes what the command has said, keeping the last of it, and closes its output at the end.
    pub fn drain(self: *Running) void {
        if (self.fd < 0) return;
        var buf: [1024]u8 = undefined;
        // Bounded, so a command that never stops talking cannot hold the console.
        for (0..16) |_| {
            const rc = linux.read(self.fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return self.close();
                    self.keep(buf[0..rc]);
                },
                .INTR => {},
                .AGAIN => return,
                else => return self.close(),
            }
        }
    }

    fn keep(self: *Running, text: []const u8) void {
        if (text.len >= said_max) {
            @memcpy(&self.said, text[text.len - said_max ..]);
            self.said_len = said_max;
            return;
        }
        const over = (self.said_len + text.len) -| said_max;
        std.mem.copyForwards(u8, self.said[0 .. self.said_len - over], self.said[over..self.said_len]);
        self.said_len -= over;
        @memcpy(self.said[self.said_len..][0..text.len], text);
        self.said_len += text.len;
    }

    fn close(self: *Running) void {
        if (self.fd >= 0) _ = sys.close(self.fd);
        self.fd = -1;
    }

    /// The wait status if the command has just ended and did not succeed.
    pub fn reap(self: *Running) ?u32 {
        if (self.pid <= 0) return null;
        var status: i32 = 0;
        const rc = linux.waitpid(self.pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == 0) return null;
        self.pid = -1;
        self.drain();
        if (self.quiet or linux.errno(rc) != .SUCCESS or status == 0) return null;
        return @bitCast(status);
    }

    /// The last line it said, made safe to show.
    pub fn lastLine(self: *Running) []const u8 {
        const all = std.mem.trimEnd(u8, self.said[0..self.said_len], " \t\r\n");
        const from = if (std.mem.lastIndexOfScalar(u8, all, '\n')) |i| i + 1 else 0;
        sys.scrub(self.said[from..all.len], false);
        return self.said[from..all.len];
    }

    /// Logout or the console stopping: what the command started is told to go.
    pub fn end(self: *Running) void {
        if (self.idle()) return;
        if (self.group > 0) _ = linux.kill(-self.group, self.stop);
        self.quiet = true;
        self.close();
        _ = self.reap();
    }
};

/// The commands running at once: a few, so that a key held down cannot fill the machine.
pub const Set = struct {
    slots: [4]Running = @splat(.{}),
    /// Process groups told to go, which `killEnded` makes sure of.
    ending: [8]i32 = @splat(0),

    pub const Failure = struct { command: []const u8, why: []const u8, said: []const u8 };

    /// Starts `line` as `uid`. Null when it started, else why not.
    pub fn run(self: *Set, line: []const u8, uid: u32, term: []const u8, inherited: ?Environment) ?[]const u8 {
        const slot = self.free() orelse return "four commands are still running";
        var buf: [1024]u8 = undefined;
        const user = User.lookup(uid, &buf) orelse return "your user has no passwd entry";
        slot.start(line, &user, term, inherited) catch return "it could not be started";
        return null;
    }

    /// A place for one more.
    pub fn free(self: *Set) ?*Running {
        for (&self.slots) |*r| r.drain();
        for (&self.slots) |*r| if (r.idle()) return r;
        for (&self.slots) |*r| {
            // Ended, but something it started still holds its output.
            if (r.pid <= 0) {
                r.end();
                return r;
            }
        }
        return null;
    }

    /// Whether the process `pid` is one of these and has not been reaped.
    pub fn has(self: *const Set, pid: i32) bool {
        for (&self.slots) |*r| if (r.pid == pid) return true;
        return false;
    }

    /// A command that has just ended and did not succeed; call until null. The strings last until
    /// the next `run`.
    pub fn failure(self: *Set, why: []u8) ?Failure {
        for (&self.slots) |*r| if (r.reap()) |wait_status| {
            return .{ .command = r.command(), .why = explain(why, wait_status), .said = r.lastLine() };
        };
        return null;
    }

    /// Tells every command to go, without waiting for it.
    pub fn end(self: *Set) void {
        for (&self.slots) |*r| {
            if (!r.idle() and r.group > 0) {
                for (&self.ending) |*g| if (g.* == 0) {
                    g.* = r.group;
                    break;
                };
            }
            r.end();
        }
    }

    /// Whether `end` told anything to go that `killEnded` has not yet seen to.
    pub fn leaving(self: *const Set) bool {
        for (self.ending) |g| if (g > 0) return true;
        return false;
    }

    /// Nothing a command started outlives the session: what ignored the signal is killed. For a
    /// little while after `end`.
    pub fn killEnded(self: *Set) void {
        for (&self.ending) |*g| {
            if (g.* > 0) _ = linux.kill(-g.*, .KILL);
            g.* = 0;
        }
        for (&self.slots) |*r| _ = r.reap();
    }

    /// Collects the children that have exited; false while one has yet to. A program that goes on
    /// running after `end` calls this from a timer until true, or the last ones stay as zombies.
    pub fn reaped(self: *Set) bool {
        var all = true;
        for (&self.slots) |*r| {
            if (r.pid > 0 and r.quiet) _ = r.reap();
            if (r.pid > 0) all = false;
        }
        return all;
    }
};

/// What a wait status means, for the message.
pub fn explain(out: []u8, status: u32) []const u8 {
    if (status & 0x7f != 0) return std.fmt.bufPrint(out, "ended by signal {d}", .{status & 0x7f}) catch "";
    return switch ((status >> 8) & 0xff) {
        127 => "not found",
        126 => "not executable (chmod +x), or not a program",
        cannot_start => "could not be started as your user",
        else => |code| std.fmt.bufPrint(out, "failed with exit status {d}", .{code}) catch "",
    };
}

const testing = std.testing;

test "a command that ignores the signal at logout is killed" {
    var set: Set = .{};
    defer set.killEnded();
    try testing.expect(set.run("trap '' HUP TERM; sleep 30", linux.getuid(), "linux", null) == null);
    const started = set.slots[0].group;
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 200_000_000 }, null);
    set.end();
    try testing.expect(set.leaving());
    set.killEnded();
    try testing.expect(!set.leaving());
    for (0..2000) |_| {
        _ = set.slots[0].reap();
        if (linux.errno(linux.kill(-started, @fromBackingInt(@intCast(0)))) == .SRCH) return;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    return error.StillRunning;
}

test "a command is a key, run or type, and the rest" {
    const c = (try parse("ctrl+alt+b: run ~/bin/backup.sh --all: now")).?;
    try testing.expectEqual(Kind.run, c.kind);
    try testing.expectEqualStrings("~/bin/backup.sh --all: now", c.text);
    try testing.expectEqualStrings("run ~/bin/backup.sh --all: now", c.shown);
    try testing.expectEqual(Kind.type, (try parse(" Shift+F5 :  type htop ")).?.kind);
    try testing.expect((try parse("f5: none")) == null);
    try testing.expectError(error.Form, parse("ctrl+alt+b run x"));
    try testing.expectError(error.Form, parse("ctrl+alt+b: x"));
    try testing.expectError(error.Form, parse("ctrl+alt+b: run"));
    try testing.expectError(error.Key, parse("b: run x"));
    try testing.expectError(error.Control, parse("f5: type a\nrm"));
    try testing.expect(sameKey("ctrl+alt+b", "Alt + Ctrl + B"));
    try testing.expect(!sameKey("ctrl+alt+b", "ctrl+b"));
}

test "there is no limit to the commands, and the user's come before the system's" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("[commands]\n");
    var n: usize = 0;
    for ([_][]const u8{ "ctrl", "alt", "ctrl+alt", "ctrl+shift" }) |mods| for ("abcdefghij") |letter| {
        try text.writer.print("\"{s}+{c}\" = \"type {d}\"\n", .{ mods, letter, n });
        n += 1;
    };
    try text.writer.writeAll("\"f5\" = \"type system\"\n\"f6\" = \"type off-for-me\"\n\"f7\" = \"type kept\"\n\"junk\" = \"type x\"\n");
    var etc = try ini.Document.parse(testing.allocator, text.written());
    defer etc.deinit();
    var mine = try ini.Document.parse(testing.allocator, "[commands]\n\"f5\" = \"type mine\"\n\"f6\" = \"none\"\n\"f7\" = \"nonsense\"\n");
    defer mine.deinit();
    const t: Table = .{ .docs = .{ &mine, &etc } };
    try testing.expectEqualStrings("39", t.match(36, 'j', true, true, false, false).?.text);
    try testing.expectEqualStrings("mine", t.match(63, 0, false, false, false, false).?.text);
    try testing.expect(t.match(64, 0, false, false, false, false) == null);
    try testing.expectEqualStrings("kept", t.match(65, 0, false, false, false, false).?.text);
    var it = t.iterator();
    var seen: usize = 0;
    while (it.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 42), seen); // 40, mine on f5, and f7
}

/// Runs `line` to its end as the user running the tests.
fn finish(r: *Running, line: []const u8) !?u32 {
    var buf: [1024]u8 = undefined;
    var user = User.lookup(std.c.getuid(), &buf) orelse return error.SkipZigTest;
    user.gid = std.c.getgid();
    try r.start(line, &user, "xterm", null);
    for (0..2000) |_| {
        r.drain();
        if (r.reap()) |status| return status;
        if (r.pid < 0) return null;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    return error.DidNotEnd;
}

test "a command that is missing, not executable or failing is told apart" {
    var out: [64]u8 = undefined;
    var r: Running = .{};
    try testing.expect((try finish(&r, "true")) == null);
    try testing.expect(r.idle());

    var status = (try finish(&r, "/nonexistent/thing")).?;
    try testing.expectEqualStrings("not found", explain(&out, status));
    try testing.expect(std.mem.indexOf(u8, r.lastLine(), "/nonexistent/thing") != null);
    r.end();

    var path_buf: [64]u8 = undefined;
    const script = sys.testPath(&path_buf, "plain-file");
    try sys.writePrivateFile(script, "#!/bin/sh\n");
    defer _ = std.c.unlink(script.ptr);
    status = (try finish(&r, script)).?;
    try testing.expectEqualStrings("not executable (chmod +x), or not a program", explain(&out, status));
    r.end();

    status = (try finish(&r, "echo first >&2; printf 'last\\033[2J\\n' >&2; exit 3")).?;
    try testing.expectEqualStrings("failed with exit status 3", explain(&out, status));
    try testing.expectEqualStrings("last?[2J", r.lastLine());
}

test "only the end of a talkative command is kept" {
    var r: Running = .{};
    const status = try finish(&r, "i=0; while [ $i -lt 300 ]; do echo line-$i >&2; i=$((i+1)); done; exit 1");
    try testing.expect(status != null);
    try testing.expectEqualStrings("line-299", r.lastLine());
    try testing.expectEqual(@as(usize, said_max), r.said_len);
}

test "as root, a command runs as the user with their groups" {
    if (std.c.geteuid() != 0) return error.SkipZigTest;
    var buf: [1024]u8 = undefined;
    const user = User.lookup(65534, &buf) orelse return error.SkipZigTest;
    var r: Running = .{};
    try r.start("echo $(id -u):$(id -g):$HOME >&2; exit 1", &user, "xterm", null);
    for (0..2000) |_| {
        r.drain();
        if (r.reap() != null) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    var want: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "65534:{d}:{s}", .{ user.gid, user.home }), r.lastLine());
    r.end();
}
