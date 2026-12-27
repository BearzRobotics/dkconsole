// SPDX-License-Identifier: GPL-2.0-or-later
//! dkconsole: the Linux text console, rebuilt (SPEC.md 5.11).
//!
//!     dkconsole --vt N          run on virtual terminal N (what init starts)
//!     dkconsole config ...      read and change /etc/dkconsole/config.toml

const std = @import("std");
const configtool = @import("configtool.zig");
const console = @import("console.zig");
const report = @import("report.zig");
const sys = @import("sys.zig");
const vt = @import("vt.zig");

// The compiled-in level lets everything through; `sys.log_level` filters while
// running, so `[console] log-level=debug` needs no rebuild.
/// A failed safety check anywhere, the terminal parser included, gives the VT
/// back before the process ends.
pub const panic = std.debug.FullPanic(panicked);

fn panicked(message: []const u8, first_address: ?usize) noreturn {
    vt.restoreAfterPanic();
    std.debug.defaultPanic(message, first_address);
}

pub const std_options: std.Options = .{ .log_level = .debug, .logFn = sys.logFn };

const usage_text = configtool.usage;

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var args: std.ArrayList([]const u8) = .empty;
    for (init.args.vector[1..]) |a| try args.append(arena, std.mem.span(a));

    if (args.items.len >= 1 and std.mem.eql(u8, args.items[0], "config")) {
        std.process.exit(configtool.run(arena, args.items[1..]));
    }
    if (args.items.len == 0 or args.items.len == 1 and (std.mem.eql(u8, args.items[0], "--help") or std.mem.eql(u8, args.items[0], "-h") or std.mem.eql(u8, args.items[0], "help"))) {
        _ = std.c.write(1, usage_text.ptr, usage_text.len);
        std.process.exit(0);
    }
    if (args.items.len == 1 and std.mem.eql(u8, args.items[0], "report")) std.process.exit(report.report(arena));
    if (args.items.len >= 1 and std.mem.eql(u8, args.items[0], "recovery")) std.process.exit(report.recovery(arena, args.items[1..]));
    if (args.items.len == 1 and (std.mem.eql(u8, args.items[0], "--version") or std.mem.eql(u8, args.items[0], "version"))) {
        sys.print(1, "dkconsole {s}\n", .{@import("build_options").version});
        std.process.exit(0);
    }
    // `--screen` is the console's own, for the second monitor and on.
    const screen = args.items.len == 3 and std.mem.eql(u8, args.items[2], "--screen");
    if ((args.items.len == 2 or screen) and std.mem.eql(u8, args.items[0], "--vt")) {
        const n = std.fmt.parseInt(u32, args.items[1], 10) catch 0;
        // The console runs for months, reloading fonts and keymaps as it goes:
        // it needs an allocator that takes memory back. The arena above suits
        // the commands that run once and exit. Zig's own allocator, not libc's malloc: on a libc whose
        // malloc_usable_size faults on a valid pointer (the FenrirOS ISO's musl with mimalloc), growing
        // a buffer through c_allocator crashed the console at start.
        if (n >= 1 and n <= 63) std.process.exit(console.run(std.heap.smp_allocator, .{ .vt = n, .screen = screen }));
    }
    // Not understood: the same text, on stderr.
    _ = std.c.write(2, usage_text.ptr, usage_text.len);
    std.process.exit(2);
}

test {
    // Only the files named here run their tests. `truetype.zig` is its own
    // module (see build.zig).
    _ = @import("binds.zig");
    _ = @import("canvas.zig");
    _ = @import("view.zig");
    _ = @import("boxes.zig");
    _ = @import("select.zig");
    _ = @import("commands.zig");
    _ = @import("screens.zig");
    _ = @import("config.zig");
    _ = @import("userscheme.zig");
    _ = @import("terminfo.zig");
    _ = @import("status.zig");
    _ = @import("symbols.zig");
    _ = @import("wallpaper.zig");
    _ = @import("clipboard.zig");
    _ = @import("sensors.zig");
    _ = @import("webcam.zig");
    _ = @import("app.zig");
    _ = @import("keycompat.zig");
    _ = @import("tomlcfg.zig");
    _ = @import("sample.zig");
    _ = @import("fontscan.zig");
    _ = @import("psf.zig");
    _ = @import("ttf.zig");
    _ = @import("sys.zig");
    _ = @import("issue.zig");
    _ = @import("report.zig");
    _ = @import("configtool.zig");
    _ = @import("tui.zig");
    _ = @import("imgdecode.zig");
    _ = @import("png.zig");
    _ = @import("settings_help.zig");
    _ = @import("kbd.zig");
    _ = @import("drm.zig");
    _ = @import("evdev.zig");
    _ = @import("vt.zig");
    _ = @import("fallback.zig");
    _ = @import("render.zig");
    _ = @import("record.zig");
    _ = @import("console.zig");
}

test "every file with tests is named above" {
    const a = std.testing.allocator;
    const root = try sys.readFile(a, "src/main.zig", 1 << 20);
    defer a.free(root);
    const dir = std.c.opendir("src") orelse return error.NoSource;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        // `truetype.zig` is a module of its own (build.zig), and this file is the root.
        if (!std.mem.endsWith(u8, name, ".zig") or std.mem.eql(u8, name, "truetype.zig") or std.mem.eql(u8, name, "ui_test.zig") or std.mem.eql(u8, name, "main.zig")) continue;
        var pb: [128]u8 = undefined;
        const text = try sys.readFile(a, try std.fmt.bufPrint(&pb, "src/{s}", .{name}), 4 << 20);
        defer a.free(text);
        if (std.mem.indexOf(u8, text, "\ntest ") == null) continue;
        var ib: [128]u8 = undefined;
        if (std.mem.indexOf(u8, root, try std.fmt.bufPrint(&ib, "_ = @import(\"{s}\");", .{name})) == null) {
            std.debug.print("src/{s} has tests, but src/main.zig does not name it\n", .{name});
            return error.TestsNeverRun;
        }
    }
}
