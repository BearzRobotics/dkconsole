// SPDX-License-Identifier: GPL-2.0-or-later
//! `dkconsole config ...` (SPEC.md 5.11, *Configuration tools*): the text
//! front end to /etc/dkconsole/config.toml. It follows 6.1's static-files rule,
//! so setting a value that is already in effect writes nothing.

const std = @import("std");
const builtin = @import("builtin");
const termcore = @import("termcore");
const toml = @import("toml");
const ini = @import("tomlcfg.zig");
const config = @import("config.zig");
const commands = @import("commands.zig");
const binds = @import("binds.zig");
const psf = @import("psf.zig");
const fontscan = @import("fontscan.zig");
const terminfo = @import("terminfo.zig");
const ttf = @import("ttf.zig");
const sys = @import("sys.zig");
const tui = @import("tui.zig");
const userscheme = @import("userscheme.zig");

const out_fd = 1;
const err_fd = 2;

pub fn etcPath() []const u8 {
    // Tests never read this machine's settings.
    return sys.env("DKCONSOLE_CONFIG") orelse if (builtin.is_test) "/nonexistent/dkconsole/config.toml" else "/etc/dkconsole/config.toml";
}

pub fn defaultsPath(buf: []u8) []const u8 {
    const dir = sys.env("DKCONSOLE_DATA_DIR") orelse if (builtin.is_test) "/nonexistent/dkconsole" else "/usr/share/dkconsole";
    return std.fmt.bufPrint(buf, "{s}/config.example.toml", .{dir}) catch "";
}

/// The calling user's own settings file, `~/.config/dkconsole/config.toml`.
pub fn userPath(buf: []u8) ?[]const u8 {
    var home: []const u8 = sys.env("HOME") orelse "";
    if (home.len == 0 or home[0] != '/') {
        const pw = std.c.getpwuid(std.c.getuid()) orelse return null;
        home = std.mem.span(pw.dir orelse return null);
    }
    return std.fmt.bufPrint(buf, "{s}/.config/dkconsole/config.toml", .{home}) catch null;
}

extern fn umask(mask: c_uint) c_uint;

/// Whether `HOME` is a directory of someone other than root.
fn othersHome() bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = sys.pathZ(&b, sys.env("HOME") orelse return false) orelse return false;
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .UID = true }, &st)) != .SUCCESS) return false;
    return st.uid != 0;
}

/// Why a user may not set `name` in their own file, or null when they may.
pub fn userRefusal(etc: *const ini.Document, vt: u32, given: []const u8) ?[]const u8 {
    const name = if (config.find(given)) |k| k.name else given;
    if (!config.userMay(name)) return "users may not set this one; it is for the administrator";
    if (config.isLockedFor(etc, vt, name)) return "the administrator has locked this setting";
    // Looked up as the console does: `[vt.N]` first, then `[console]`.
    if (!config.Settings.resolve(.{ .etc = etc }, vt).user_settings)
        return "the administrator has turned off users' own settings (user-settings = false); this would have no effect";
    return null;
}

/// Why a settings file could not be used, ready to print.
pub const Problem = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Problem) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Problem, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {};
        self.len = w.buffered().len;
    }
};

/// Loads a file as a document. A missing file is an empty document; anything
/// else that goes wrong is an error, described in `problem`. Only a missing
/// file may be treated as empty: writing back over one that merely could not
/// be read would erase it.
pub fn loadDoc(allocator: std.mem.Allocator, path: []const u8, problem: *Problem) error{Unusable}!ini.Document {
    const text = sys.readFile(allocator, path, 1 << 20) catch |e| switch (e) {
        error.NotFound => return ini.Document.init(allocator),
        else => {
            problem.set("cannot read it: {s}", .{@errorName(e)});
            return error.Unusable;
        },
    };
    defer allocator.free(text);
    var diag: toml.Diagnostic = .{};
    return ini.Document.parseDiag(allocator, text, &diag) catch |e| {
        if (diag.line > 0) problem.set("line {d}, column {d}: {s}", .{ diag.line, diag.column, diag.message }) else problem.set("{s}", .{@errorName(e)});
        return error.Unusable;
    };
}

pub const usage =
    \\dkconsole: the login console for the Linux VT (a replacement for agetty)
    \\
    \\usage: dkconsole COMMAND
    \\
    \\  --vt N                   run on virtual terminal N (what the service units do)
    \\  config tui               the settings menu
    \\  config list              every setting, its value and where the value comes from
    \\  config get KEY           one setting
    \\  config set KEY VALUE     change a setting (checked first, saved whole or not at all)
    \\  config reset KEY         remove it from the file; the default applies again
    \\  config check             look for mistakes in the settings file
    \\  config fonts             the fonts that can be used
    \\  report                   what the console sees (display, input, fonts), for a bug report
    \\  recovery status          why a console fell back to the plain getty
    \\  recovery reset --vt N    start using the console again after that
    \\  version
    \\
    \\options for `config`:
    \\  --user     your own settings, ~/.config/dkconsole/config.toml, used while you are logged in
    \\             (look-and-feel only). Without it: the system's, /etc/dkconsole/config.toml (root).
    \\  --vt N     only that console's settings
    \\
    \\examples:
    \\  sudo dkconsole config set status-bar top
    \\  dkconsole config set --user color-scheme solarized-dark
    \\  sudo dkconsole config set --vt 2 font-size 32
    \\  dkconsole config set --user commands.ctrl+alt+b "run ~/bin/backup.sh"
    \\
    \\Saved settings reach running consoles at once. Every setting is described in
    \\/usr/share/dkconsole/config.example.toml. On a console, Shift+F1 or Ctrl+Alt+H lists the keys.
    \\
;

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    if (args.len == 0) {
        sys.print(out_fd, "{s}", .{usage});
        return 0;
    }
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        sys.print(out_fd, "{s}", .{usage});
        return 0;
    }
    var rest = args[1..];
    var vt: u32 = 0;
    var user = false;
    while (rest.len > 0) {
        if (std.mem.eql(u8, rest[0], "--user")) {
            user = true;
            rest = rest[1..];
        } else if (rest.len >= 2 and std.mem.eql(u8, rest[0], "--vt")) {
            vt = std.fmt.parseInt(u32, rest[1], 10) catch {
                sys.print(err_fd, "dkconsole: --vt needs a number\n", .{});
                return 2;
            };
            if (vt == 0 or vt > 63) {
                sys.print(err_fd, "dkconsole: --vt must be 1 to 63\n", .{});
                return 2;
            }
            rest = rest[2..];
        } else break;
    }

    // Under `sudo -E` the home is still the caller's: root would leave files there that they
    // cannot manage, wherever their links point.
    if (user and sys.geteuid() == 0 and othersHome()) {
        sys.print(err_fd, "dkconsole: --user is for your own settings; run it without sudo\n", .{});
        return 1;
    }
    // The system's settings are for everyone to read, whatever root's umask says.
    if (!user) _ = umask(0o022);

    if (std.mem.eql(u8, cmd, "tui") and rest.len == 0) return tui.run(allocator, vt, user);
    var upbuf: [std.fs.max_path_bytes]u8 = undefined;
    const scope_path: []const u8 = if (user) (userPath(&upbuf) orelse {
        sys.print(err_fd, "dkconsole: cannot tell where your home directory is\n", .{});
        return 1;
    }) else etcPath();
    const changes = std.mem.eql(u8, cmd, "set") or std.mem.eql(u8, cmd, "reset");
    // From reading to writing, so that two changes do not undo each other.
    var lock: ?c_int = null;
    defer if (lock) |fd| {
        _ = sys.close(fd);
    };
    if (changes) {
        if (std.mem.lastIndexOfScalar(u8, scope_path, '/')) |i| {
            if (user) {
                // ~/.config and ~/.config/dkconsole, made by the user for themself.
                if (std.mem.lastIndexOfScalar(u8, scope_path[0..i], '/')) |j| sys.makeDir(scope_path[0..j]);
                sys.makeDir(scope_path[0..i]);
            } else if (i > 0 and sys.geteuid() == 0) sys.makeDir(scope_path[0..i]);
        }
        lock = sys.lockDirectoryOf(scope_path);
    }
    var broken = false;
    var etc = loadOrReport(allocator, etcPath(), &broken);
    defer etc.deinit();
    var mine = if (user) loadOrReport(allocator, scope_path, &broken) else ini.Document.init(allocator);
    defer mine.deinit();
    if (broken and changes) {
        sys.print(err_fd, "dkconsole: nothing was changed; repair the file first\n", .{});
        return 1;
    }
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    var defs_broken = false;
    var defs = loadOrReport(allocator, defaultsPath(&dbuf), &defs_broken);
    defer defs.deinit();
    const layers: config.Layers = .{ .user = if (user) &mine else null, .etc = &etc, .defaults = &defs };
    const target: *ini.Document = if (user) &mine else &etc;

    if (user and changes and rest.len >= 1) {
        if (config.find(rest[0])) |_| if (userRefusal(&etc, vt, rest[0])) |why| {
            sys.print(err_fd, "dkconsole: {s}: {s}\n", .{ rest[0], why });
            return 1;
        };
    }

    if (rest.len >= 1 and std.mem.startsWith(u8, rest[0], commands.group ++ ".")) {
        const key = rest[0][commands.group.len + 1 ..];
        if (vt != 0) {
            sys.print(err_fd, "dkconsole: commands are for every console; leave --vt out\n", .{});
            return 2;
        }
        if (user and changes) if (userRefusal(&etc, vt, commands.group)) |why| {
            sys.print(err_fd, "dkconsole: {s}: {s}\n", .{ rest[0], why });
            return 1;
        };
        if (std.mem.eql(u8, cmd, "get") and rest.len == 1) {
            for ([_]?*const ini.Document{ layers.user, layers.etc }) |maybe| {
                const doc = maybe orelse continue;
                for (doc.keyNames(commands.group)) |written| if (commands.sameKey(written, key)) {
                    sys.print(out_fd, "{s}\n", .{doc.get(commands.group, written) orelse ""});
                    return @intFromBool(broken);
                };
            }
            return 1;
        }
        if (std.mem.eql(u8, cmd, "set") and rest.len == 2) {
            const entry = commands.parseEntry(key, rest[1]) catch |e| {
                sys.print(err_fd, "dkconsole: {s}: '{s}' refused: {s}\n", .{ rest[0], rest[1], commands.explainRefusal(e) });
                return 1;
            };
            if (entry) |command| switch (binds.kernel(command.combo)) {
                .taken => {
                    sys.print(err_fd, "dkconsole: {s}: the kernel's key; a command there would never run\n", .{key});
                    return 1;
                },
                .usually => sys.print(err_fd, "dkconsole: note: {s} switches tty on most keyboards\n", .{key}),
                .free => if (config.actionOn(layers, 0, command.combo, null)) |action|
                    sys.print(err_fd, "dkconsole: note: {s} is also {s}; your command takes it\n", .{ key, binds.action_titles[@backingInt(action)] }),
            };
            const changed = assignCommand(target, key, rest[1]) catch {
                sys.print(err_fd, "dkconsole: {s}: [commands] is not a table there; nothing was changed\n", .{scope_path});
                return 1;
            };
            return if (changed) save(allocator, target, scope_path) else 0;
        }
        if (std.mem.eql(u8, cmd, "reset") and rest.len == 1) {
            return if (removeCommand(target, key)) save(allocator, target, scope_path) else 0;
        }
        sys.print(err_fd, "{s}", .{usage});
        return 2;
    }

    // With an unreadable file these show what is left, and fail.
    if (std.mem.eql(u8, cmd, "list") and rest.len == 0) return @max(list(layers, vt, user), @intFromBool(broken));
    if (std.mem.eql(u8, cmd, "get") and rest.len == 1) return @max(get(layers, vt, rest[0]), @intFromBool(broken));
    if (std.mem.eql(u8, cmd, "set") and rest.len == 2) {
        const status = set(allocator, target, scope_path, vt, user, rest[0], rest[1]);
        var why: [240]u8 = undefined;
        if (status == 0) if (bindClash(&why, layers, vt, rest[0])) |text| sys.print(err_fd, "dkconsole: note: {s}\n", .{text});
        return status;
    }
    if (std.mem.eql(u8, cmd, "reset") and rest.len == 1) return reset(allocator, target, scope_path, vt, rest[0]);
    if (std.mem.eql(u8, cmd, "check") and rest.len == 0) return check(allocator, scope_path, user);
    if (std.mem.eql(u8, cmd, "fonts") and rest.len == 0) return fonts(allocator);
    sys.print(err_fd, "{s}", .{usage});
    return 2;
}

fn loadOrReport(allocator: std.mem.Allocator, path: []const u8, broken: *bool) ini.Document {
    var problem: Problem = .{};
    return loadDoc(allocator, path, &problem) catch {
        sys.print(err_fd, "dkconsole: {s}: {s}\n", .{ path, problem.text() });
        broken.* = true;
        return ini.Document.init(allocator);
    };
}

fn sourceName(s: config.Source) []const u8 {
    return switch (s) {
        .default => "default",
        .system_defaults => "config.example.toml",
        .etc => "/etc",
        .vt => "[vt]",
        .user => "user",
    };
}

fn list(layers: config.Layers, vt: u32, only_user: bool) u8 {
    for (&config.keys) |*k| {
        if (only_user and !config.userMay(k.name)) continue;
        const v = config.lookup(layers, vt, k);
        sys.print(out_fd, "{s} = {s}    ({s})\n", .{ k.name, v.text, sourceName(v.source) });
    }
    const table = config.Settings.resolve(layers, vt).commands;
    var it = table.iterator();
    while (it.next()) |c| {
        var mine = false;
        if (layers.user) |u| for (u.keyNames(commands.group)) |key| {
            mine = mine or key.ptr == c.key.ptr;
        };
        sys.print(out_fd, "commands.{s} = {s}    ({s})\n", .{ c.key, c.shown, if (mine) "user" else "/etc" });
    }
    return 0;
}

fn get(layers: config.Layers, vt: u32, name: []const u8) u8 {
    const k = config.find(name) orelse return unknownKey(name);
    sys.print(out_fd, "{s}\n", .{config.lookup(layers, vt, k).text});
    return 0;
}

fn unknownKey(name: []const u8) u8 {
    sys.print(err_fd, "dkconsole: unknown key '{s}'. Keys:", .{name});
    for (&config.keys) |k| sys.print(err_fd, " {s}", .{k.name});
    sys.print(err_fd, "\n", .{});
    return 1;
}

extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;

/// One file name as the console will be able to use it: absolute, because it does not run where the
/// command was typed. A built-in font name stays, and so does "~/" where the console expands it
/// (`keep_home`). A name that leads nowhere is left for the check to refuse.
fn usablePath(buf: []u8, path: []const u8, keep_home: bool) []const u8 {
    if (path.len == 0 or path[0] == '/' or psf.builtinHeight(path) != null) return path;
    var cwd: [std.fs.max_path_bytes]u8 = undefined;
    const home = std.mem.startsWith(u8, path, "~/");
    if (home and keep_home) return path;
    const base: []const u8 = if (home) sys.env("HOME") orelse return path else std.mem.span(getcwd(&cwd, cwd.len) orelse return path);
    const full = std.fmt.bufPrint(buf, "{s}/{s}", .{ base, if (home) path[2..] else path }) catch return path;
    return if (sys.exists(full)) full else path;
}

/// The value to save for a setting that names files: shell escapes undone, names made usable.
/// Other settings are returned as given.
fn savedValue(buf: []u8, name: []const u8, value: []const u8, user: bool) []const u8 {
    const one = std.mem.eql(u8, name, "font") or std.mem.eql(u8, name, "background-image");
    if (one) {
        var plain: [std.fs.max_path_bytes]u8 = undefined;
        const bare = config.unshell(&plain, value);
        const chosen = if (!fileThere(value) and fileThere(bare)) bare else value;
        var full: [std.fs.max_path_bytes]u8 = undefined;
        const used = usablePath(&full, chosen, user and std.mem.eql(u8, name, "background-image"));
        return std.fmt.bufPrint(buf, "{s}", .{used}) catch value;
    }
    if (!std.mem.eql(u8, name, "fallback-fonts")) return value;
    var w: std.Io.Writer = .fixed(buf);
    var it = std.mem.tokenizeAny(u8, value, ", ");
    var first = true;
    while (it.next()) |path| {
        var full: [std.fs.max_path_bytes]u8 = undefined;
        if (!first) w.writeByte(' ') catch return value;
        first = false;
        w.writeAll(usablePath(&full, path, false)) catch return value;
    }
    return w.buffered();
}

/// Why a value is not acceptable, beyond the type check: files must exist and
/// load, as SPEC.md 5.11 requires.
/// Whether `path` names something, "~/" being the caller's home.
fn fileThere(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (!std.mem.startsWith(u8, path, "~/")) return sys.exists(path);
    const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ sys.env("HOME") orelse return false, path[2..] }) catch return false;
    return sys.exists(full);
}

fn deepCheck(allocator: std.mem.Allocator, key: *const config.Key, value: []const u8) ?[]const u8 {
    if (config.check(key, value)) |why| return why;
    if (std.mem.eql(u8, key.name, "term")) {
        if (!terminfo.exists(value)) return "no terminfo entry with that name on this system";
    } else if (std.mem.eql(u8, key.name, "color-scheme")) {
        // The caller's own files count too: a user sets their scheme, and root a system one.
        const home = sys.env("HOME") orelse "";
        const owner: userscheme.Owner = .{ .uid = std.c.geteuid(), .gid = std.c.getegid(), .home = home };
        if (!userscheme.known(allocator, value, owner, &termcore.schemefiles.system_dirs))
            return "no such scheme: not built in, and no NAME.toml in ~/.config/dkterm/schemes, /etc/dkterm/schemes or /usr/share/dkterm/schemes";
    } else if (std.mem.eql(u8, key.name, "background-image")) {
        if (value.len > 0 and !fileThere(value)) return "no such file";
    } else if (std.mem.eql(u8, key.name, "font")) {
        if (value.len > 0 and !fontLoads(allocator, value)) return "font file not found, or not a PSF or TrueType font";
    } else if (std.mem.eql(u8, key.name, "fallback-fonts")) {
        var it = std.mem.tokenizeAny(u8, value, ", ");
        while (it.next()) |f| if (!fontLoads(allocator, f)) return "a listed font file is not found, or not a PSF or TrueType font";
    }
    return null;
}

/// Looks for mistakes in the settings file at `path`, writing one line for each to `w`; returns how
/// many. A file that is not TOML counts as one. Unknown names are not found (the file keeps them).
pub fn audit(allocator: std.mem.Allocator, path: []const u8, user: bool, w: *std.Io.Writer) usize {
    var problem: Problem = .{};
    var doc = loadDoc(allocator, path, &problem) catch {
        w.print("{s}\n", .{problem.text()}) catch {};
        return 1;
    };
    defer doc.deinit();
    var etc_doc: ini.Document = loadDoc(allocator, etcPath(), &problem) catch ini.Document.init(allocator);
    defer etc_doc.deinit();
    var n: usize = 0;
    // Names that are not settings: a misspelled one is kept in the file and does nothing.
    for (doc.rootNames()) |name| {
        if (std.mem.eql(u8, name, commands.group) and doc.hasGroup(name)) continue;
        if (std.mem.eql(u8, name, "console") or std.mem.eql(u8, name, "vt")) {
            if (std.mem.eql(u8, name, "vt") or doc.hasGroup(name)) continue;
        }
        w.print("[{s}]: not a table of settings; they go in [console] or [vt.N]\n", .{name}) catch {};
        n += 1;
    }
    const keys = doc.keyNames(commands.group);
    for (keys, 0..) |key, i| {
        const value = doc.get(commands.group, key) orelse "";
        if (commands.parseEntry(key, value)) |_| {
            for (keys[0..i]) |earlier| if (commands.sameKey(earlier, key)) {
                w.print("[commands] {s}: the same key as {s}, which is used\n", .{ key, earlier }) catch {};
                n += 1;
                break;
            };
        } else |e| {
            w.print("[commands] {s} = {s}: {s}\n", .{ key, value, commands.explainRefusal(e) }) catch {};
            n += 1;
        }
    }
    if (user and keys.len > 0) if (userRefusal(&etc_doc, 0, commands.group)) |why| {
        w.print("[commands]: ignored, {s}\n", .{why}) catch {};
        n += 1;
    };
    for (doc.vtNames()) |name| {
        const num = std.fmt.parseInt(u32, name, 10) catch 0;
        // The console reads [vt.2], so [vt.02] is never seen.
        var digits: [12]u8 = undefined;
        if (num >= 1 and num <= 63 and std.mem.eql(u8, name, std.fmt.bufPrint(&digits, "{d}", .{num}) catch "")) continue;
        w.print("[vt.{s}]: not a console number (1 to 63)\n", .{name}) catch {};
        n += 1;
    }
    var gbuf0: [24]u8 = undefined;
    var vt0: u32 = 0;
    while (vt0 <= 63) : (vt0 += 1) {
        const g = groupFor(&gbuf0, vt0);
        for (doc.keyNames(g)) |name| {
            if (config.find(name) != null) continue;
            if (nearestSetting(name)) |near|
                w.print("[{s}] {s}: not a setting (did you mean {s}?)\n", .{ g, name, near }) catch {}
            else
                w.print("[{s}] {s}: not a setting\n", .{ g, name }) catch {};
            n += 1;
        }
    }
    var gbuf: [24]u8 = undefined;
    var vt: u32 = 0;
    while (vt <= 63) : (vt += 1) {
        const g = groupFor(&gbuf, vt);
        if (!doc.hasGroup(g)) continue;
        for (&config.keys) |*k| for ([_]?[]const u8{ k.name, k.alias }) |maybe| {
            const written = maybe orelse continue;
            if (!doc.has(g, written)) continue;
            const text = doc.get(g, written) orelse {
                w.print("[{s}] {s}: not a text, number or on/off value\n", .{ g, written }) catch {};
                n += 1;
                continue;
            };
            if (deepCheck(allocator, k, text)) |why| {
                w.print("[{s}] {s} = {s}: {s}\n", .{ g, written, text, why }) catch {};
                n += 1;
            }
            if (user) if (userRefusal(&etc_doc, vt, k.name)) |why| {
                w.print("[{s}] {s}: ignored, {s}\n", .{ g, written, why }) catch {};
                n += 1;
            };
        };
    }
    return n;
}

/// The setting whose name is closest to `name`, if one is a couple of typing mistakes away.
fn nearestSetting(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = 3;
    for (&config.keys) |*k| {
        const d = editDistance(name, k.name);
        if (d < best_d) {
            best_d = d;
            best = k.name;
        }
    }
    return best;
}

fn editDistance(a: []const u8, b: []const u8) usize {
    if (a.len > 40 or b.len > 40) return 99;
    var prev: [41]usize = undefined;
    var cur: [41]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const sub_cost: usize = if (ca == cb) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + sub_cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

fn check(allocator: std.mem.Allocator, path: []const u8, user: bool) u8 {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const n = audit(allocator, path, user, &w);
    if (n == 0) {
        sys.print(out_fd, "{s}: no mistakes found\n", .{path});
        return 0;
    }
    sys.print(err_fd, "{s}: {d} mistake(s)\n{s}", .{ path, n, w.buffered() });
    return 1;
}

fn fontLoads(allocator: std.mem.Allocator, name: []const u8) bool {
    if (psf.builtinHeight(name) != null) return true;
    const data = sys.readFontFile(allocator, name, 32 << 20) catch return false;
    defer allocator.free(data);
    if (ttf.looksLikeTrueType(data)) {
        var face = ttf.Face.init(allocator, data, 16) catch return false;
        face.deinit();
        return true;
    }
    var f = psf.Font.parse(allocator, data) catch return false;
    f.deinit(allocator);
    return true;
}

fn groupFor(buf: []u8, vt: u32) []const u8 {
    if (vt == 0) return config.group;
    return std.fmt.bufPrint(buf, "vt:{d}", .{vt}) catch config.group;
}

fn save(allocator: std.mem.Allocator, doc: *ini.Document, path: []const u8) u8 {
    var problem: Problem = .{};
    if (saveDoc(allocator, doc, path, &problem)) return 0;
    sys.print(err_fd, "dkconsole: {s}\n", .{problem.text()});
    return 1;
}

fn saveDoc(allocator: std.mem.Allocator, doc: *ini.Document, path: []const u8, problem: *Problem) bool {
    const text = doc.toOwnedString(allocator) catch |e| {
        switch (e) {
            error.OutOfMemory => problem.set("out of memory", .{}),
            error.InvalidValue => problem.set("not changed: a value cannot be written as TOML (is it valid UTF-8?)", .{}),
            else => problem.set("not changed: the settings cannot be written ({s})", .{@errorName(e)}),
        }
        return false;
    };
    defer allocator.free(text);
    sys.writeFileAtomic(path, text) catch |e| {
        if (e == error.AccessDenied or sys.geteuid() != 0) {
            problem.set("cannot write {s}: the system's settings need root (use sudo), your own need --user", .{path});
        } else problem.set("cannot write {s}", .{path});
        return false;
    };
    return true;
}

/// One change to the settings file, start to finish, for the menu: sets `name`
/// to `value`, or removes it when `value` is null. Reads the file afresh under
/// the lock, so it never undoes a change made meanwhile. False, with the
/// reason in `problem`, when nothing was changed.
pub fn change(allocator: std.mem.Allocator, path: []const u8, user: bool, vt: u32, name: []const u8, given: ?[]const u8, problem: *Problem) bool {
    const k = config.find(name) orelse {
        problem.set("unknown key '{s}'", .{name});
        return false;
    };
    var kept: [std.fs.max_path_bytes * 2]u8 = undefined;
    const value: ?[]const u8 = if (given) |v| savedValue(&kept, k.name, v, user) else null;
    if (value) |v| if (deepCheck(allocator, k, v)) |why| {
        problem.set("'{s}' refused: {s}", .{ v, why });
        return false;
    };
    if (user and !userAllowed(allocator, vt, name, problem)) return false;
    const lock = lockForChange(path, user);
    defer if (lock) |fd| {
        _ = sys.close(fd);
    };
    var etc = loadDoc(allocator, path, problem) catch return false;
    defer etc.deinit();
    var gbuf: [24]u8 = undefined;
    const changed = if (value) |v|
        assign(&etc, groupFor(&gbuf, vt), k, v) catch {
            problem.set("[{s}] is not a table of settings in {s}; nothing was changed", .{ groupFor(&gbuf, vt), path });
            return false;
        }
    else
        unassign(&etc, groupFor(&gbuf, vt), k);
    if (!changed) return true;
    return saveDoc(allocator, &etc, path, problem);
}

/// Whether a user may change `name` in their own file just now.
fn userAllowed(allocator: std.mem.Allocator, vt: u32, name: []const u8, problem: *Problem) bool {
    var etc_doc = loadDoc(allocator, etcPath(), problem) catch {
        var keep: [200]u8 = undefined;
        const why = std.fmt.bufPrint(&keep, "{s}", .{problem.text()}) catch "";
        problem.set("the system's settings, {s}, are broken ({s}); an administrator must repair it", .{ etcPath(), why });
        return false;
    };
    defer etc_doc.deinit();
    if (userRefusal(&etc_doc, vt, name)) |why| {
        problem.set("{s}", .{why});
        return false;
    }
    return true;
}

/// Makes the file's directory if need be, and locks it.
fn lockForChange(path: []const u8, user: bool) ?c_int {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| {
        if (user) {
            if (std.mem.lastIndexOfScalar(u8, path[0..i], '/')) |j| sys.makeDir(path[0..j]);
            sys.makeDir(path[0..i]);
        } else if (i > 0 and sys.geteuid() == 0) sys.makeDir(path[0..i]);
    }
    return sys.lockDirectoryOf(path);
}

/// Removes the command on `key`, however the key is spelled there.
fn removeCommand(doc: *ini.Document, key: []const u8) bool {
    var removed = false;
    again: while (true) {
        for (doc.keyNames(commands.group)) |written| if (commands.sameKey(written, key)) {
            removed = doc.remove(commands.group, written) or removed;
            continue :again;
        };
        return removed;
    }
}

/// Puts `value` on `key`. A line already spelled that way keeps its place.
fn assignCommand(doc: *ini.Document, key: []const u8, value: []const u8) !bool {
    var buf: [64]u8 = undefined;
    const lower = if (key.len <= buf.len) std.ascii.lowerString(&buf, key) else key;
    var other = false;
    for (doc.keyNames(commands.group)) |written| other = other or (commands.sameKey(written, lower) and !std.mem.eql(u8, written, lower));
    const removed = other and removeCommand(doc, lower);
    return try doc.set(commands.group, lower, value) or removed;
}

/// One change to the commands, for the menu: the command on `old` goes, and `new` is written. As
/// `change`, it reads the file afresh under the lock.
pub fn changeCommand(allocator: std.mem.Allocator, path: []const u8, user: bool, old: ?[]const u8, new: ?commands.Line, problem: *Problem) bool {
    if (new) |line| _ = commands.parseEntry(line.key, line.value) catch |e| {
        problem.set("{s}", .{commands.explainRefusal(e)});
        return false;
    };
    if (user and !userAllowed(allocator, 0, commands.group, problem)) return false;
    const lock = lockForChange(path, user);
    defer if (lock) |fd| {
        _ = sys.close(fd);
    };
    var doc = loadDoc(allocator, path, problem) catch return false;
    defer doc.deinit();
    var changed = false;
    if (old) |key| if (new == null or !commands.sameKey(key, new.?.key)) {
        changed = removeCommand(&doc, key);
    };
    if (new) |line| changed = (assignCommand(&doc, line.key, line.value) catch {
        problem.set("[commands] is not a table in {s}; nothing was changed", .{path});
        return false;
    }) or changed;
    if (!changed) return true;
    return saveDoc(allocator, &doc, path, problem);
}

/// What else has one of the keys a `bind-*` setting names; null for any other setting.
pub fn bindClash(out: []u8, layers: config.Layers, vt: u32, name: []const u8) ?[]const u8 {
    const mine: binds.Action = for (binds.setting_names, 0..) |setting, i| {
        if (std.mem.eql(u8, setting, name)) break @fromBackingInt(@intCast(i));
    } else return null;
    const table = config.Settings.resolve(layers, vt).commands;
    var it = std.mem.splitScalar(u8, config.lookup(layers, vt, config.find(name).?).text, ',');
    while (it.next()) |one| {
        const written = std.mem.trim(u8, one, " \t");
        const combo = binds.parse(written) catch continue;
        switch (binds.kernel(combo)) {
            .taken => return std.fmt.bufPrint(out, "{s} belongs to the kernel and will never reach the console", .{written}) catch null,
            .usually => return std.fmt.bufPrint(out, "{s} switches tty on most keyboards", .{written}) catch null,
            .free => {},
        }
        if (table.match(combo.code, 0, combo.ctrl, combo.shift, combo.alt, combo.super) != null)
            return std.fmt.bufPrint(out, "{s} also runs one of your commands, which takes it", .{written}) catch null;
        if (config.actionOn(layers, vt, combo, mine)) |other|
            return std.fmt.bufPrint(out, "{s} is also {s}", .{ written, binds.action_titles[@backingInt(other)] }) catch null;
    }
    return null;
}

/// Sets `key` under its present name, in place of its older one. False when
/// the file already says so, under either name.
fn assign(doc: *ini.Document, group: []const u8, key: *const config.Key, value: []const u8) !bool {
    if (key.alias) |old| {
        if (doc.get(group, key.name) == null) {
            if (doc.get(group, old)) |v| if (std.mem.eql(u8, v, value)) return false;
        }
        const removed = doc.remove(group, old);
        return try doc.set(group, key.name, value) or removed;
    }
    return doc.set(group, key.name, value);
}

fn unassign(doc: *ini.Document, group: []const u8, key: *const config.Key) bool {
    const removed = doc.remove(group, key.name);
    const old_removed = if (key.alias) |old| doc.remove(group, old) else false;
    return removed or old_removed;
}

fn set(allocator: std.mem.Allocator, etc: *ini.Document, path: []const u8, vt: u32, user: bool, name: []const u8, given: []const u8) u8 {
    const k = config.find(name) orelse return unknownKey(name);
    var kept: [std.fs.max_path_bytes * 2]u8 = undefined;
    const value = savedValue(&kept, k.name, given, user);
    if (deepCheck(allocator, k, value)) |why| {
        sys.print(err_fd, "dkconsole: {s}: '{s}' refused: {s}\n", .{ name, value, why });
        return 1;
    }
    var gbuf: [24]u8 = undefined;
    const changed = assign(etc, groupFor(&gbuf, vt), k, value) catch |e| {
        switch (e) {
            error.InvalidDocument => sys.print(err_fd, "dkconsole: {s}: [{s}] is not a table of settings there; nothing was changed\n", .{ path, groupFor(&gbuf, vt) }),
            else => sys.print(err_fd, "dkconsole: out of memory\n", .{}),
        }
        return 1;
    };
    if (!changed) return 0; // already in effect: write nothing
    return save(allocator, etc, path);
}

fn reset(allocator: std.mem.Allocator, etc: *ini.Document, path: []const u8, vt: u32, name: []const u8) u8 {
    const k = config.find(name) orelse return unknownKey(name);
    var gbuf: [24]u8 = undefined;
    if (!unassign(etc, groupFor(&gbuf, vt), k)) return 0;
    return save(allocator, etc, path);
}

fn fonts(allocator: std.mem.Allocator) u8 {
    sys.print(out_fd, "Built in:\n", .{});
    for (psf.builtin_data) |b| {
        var f = psf.Font.parse(allocator, b.data) catch continue;
        defer f.deinit(allocator);
        sys.print(out_fd, "  {s}  ({d}x{d})\n", .{ b.name, f.width, f.height });
    }
    const found = fontscan.scan(allocator) catch &.{};
    if (found.len > 0) sys.print(out_fd, "On this system (PSF, and monospace TrueType):\n", .{});
    for (found) |p| sys.print(out_fd, "  {s}\n", .{p});
    return 0;
}

test "change sets, replaces and removes a value, and says why it refuses" {
    const a = std.testing.allocator;
    var problem: Problem = .{};
    try std.testing.expect(!change(a, "/nonexistent/x.toml", false, 0, "nonsense", "1", &problem));
    try std.testing.expect(!change(a, "/nonexistent/x.toml", false, 0, "scale", "9", &problem));
    try std.testing.expect(std.mem.indexOf(u8, problem.text(), "refused") != null);

    var nb: [64]u8 = undefined;
    const path = sys.testPath(&nb, "change.toml");
    defer _ = sys.unlink(path.ptr);
    for ([_]?[]const u8{ "2", "1", null }) |value| {
        try std.testing.expect(change(a, path, false, 0, "scale", value, &problem));
        var doc = try loadDoc(a, path, &problem);
        defer doc.deinit();
        if (value) |v| try std.testing.expectEqualStrings(v, doc.get("console", "scale").?) else try std.testing.expect(doc.get("console", "scale") == null);
    }
}

test "the audit finds a bad value and a file that is not TOML, and passes a good one" {
    const a = std.testing.allocator;
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "audit-test.toml");
    defer {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&pb, path)) |z| _ = sys.unlink(z.ptr);
    }
    var buf: [1024]u8 = undefined;
    {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&pb, path)) |z| _ = sys.unlink(z.ptr);
    }
    try sys.writePrivateFile(path, "[console]\nscale = 9\nstatus-bar = \"top\"\n[vt.3]\ncolor-scheme = \"no such\"\n");
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 2), audit(a, path, false, &w));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "[console] scale = 9") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "[vt:3] color-scheme") != null);
    var w2: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 0), audit(a, "/nonexistent/none.toml", false, &w2));
    var w3: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 1), audit(a, "/proc/version", false, &w3));
}

test "the audit names misspelled settings and tables, and suggests the setting meant" {
    const a = std.testing.allocator;
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "audit-names-test.toml");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const z = sys.pathZ(&pb, path).?;
    _ = sys.unlink(z.ptr);
    defer _ = sys.unlink(z.ptr);
    try sys.writePrivateFile(path, "[console]\nstaus-bar = \"top\"\nzzzzzzzz = 1\nscale = 2\n[consol]\nscale = 3\n[vt.99]\nscale = 1\n");
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 4), audit(a, path, false, &w));
    const text = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "staus-bar: not a setting (did you mean status-bar?)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zzzzzzzz: not a setting\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[consol]: not a table of settings") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[vt.99]: not a console number") != null);
}

test "only a missing settings file counts as an empty one" {
    const a = std.testing.allocator;
    var problem: Problem = .{};
    var missing = try loadDoc(a, "/nonexistent/dkconsole.toml", &problem);
    missing.deinit();
    // A directory exists and cannot be read as a file.
    try std.testing.expectError(error.Unusable, loadDoc(a, "/proc", &problem));
    try std.testing.expect(problem.len > 0);
    // Not TOML: the reason names the line.
    try std.testing.expectError(error.Unusable, loadDoc(a, "/proc/version", &problem));
    try std.testing.expect(std.mem.startsWith(u8, problem.text(), "line 1, column "));
}

test "a file name is saved as one the console can use" {
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    // The tests run in the package's directory, where build.zig is.
    const font = savedValue(&buf, "font", "build.zig", false);
    try std.testing.expect(font[0] == '/' and std.mem.endsWith(u8, font, "/build.zig"));
    try std.testing.expectEqualStrings("spleen-32", savedValue(&buf, "fallback-fonts", "spleen-32", false));
    try std.testing.expectEqualStrings("~/a.png", savedValue(&buf, "background-image", "~/a.png", true));
    try std.testing.expectEqualStrings("no-such-file", savedValue(&buf, "font", "no-such-file", false));
    try std.testing.expectEqualStrings("a b", savedValue(&buf, "status-left", "a b", false));
}

test "a file broken in these ways is not passed, and an older name is a user's to set" {
    const a = std.testing.allocator;
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "test-audit-more.toml");
    var buf: [1024]u8 = undefined;
    for ([_][]const u8{ "console = 5\n", "[console]\ncolors = \"ne on\"\n", "[vt.02]\nfont-size = 16\n" }) |text| {
        _ = sys.unlink(path);
        try sys.writePrivateFile(path, text);
        var w: std.Io.Writer = .fixed(&buf);
        try std.testing.expect(audit(a, path, false, &w) > 0);
    }
    _ = sys.unlink(path);
    var etc = ini.Document.init(a);
    defer etc.deinit();
    try std.testing.expect(userRefusal(&etc, 0, "colors") == null);
}

test "user-settings off for one VT refuses a user's write there and only there" {
    const a = std.testing.allocator;
    var etc = ini.Document.init(a);
    defer etc.deinit();
    _ = try etc.set("vt:3", "user-settings", "false");
    try std.testing.expect(userRefusal(&etc, 3, "color-scheme") != null);
    try std.testing.expect(userRefusal(&etc, 2, "color-scheme") == null);
}
