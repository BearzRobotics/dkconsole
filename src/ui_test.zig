// SPDX-License-Identifier: GPL-2.0-or-later
//! Uses `dkconsole-ui` as another program would, by its module name only.

const std = @import("std");
const ui = @import("dkconsole-ui");
const vt = @import("ghostty-vt");
const termcore = @import("termcore");

test "a program draws a terminal into its own memory with the console's renderer and settings" {
    const a = std.testing.allocator;
    var doc = try ui.settings.Document.parse(a, "[console]\nstatus-bar = \"bottom\"\n[commands]\nf5 = \"type htop\"\n");
    defer doc.deinit();
    const settings = ui.config.Settings.resolve(.{ .etc = &doc }, 0);
    try std.testing.expectEqualStrings("bottom", settings.status_bar);
    try std.testing.expectEqualStrings("htop", settings.commands.match(63, 0, false, false, false, false).?.text);

    var font = try ui.psf.Font.parse(a, ui.psf.builtin_data[0].data);
    defer font.deinit(a);
    const fonts = [_]*const ui.psf.Font{&font};
    // Twice the size, as on a dense screen: the caller chooses the scale.
    const renderer = ui.render.Renderer.init(&fonts, 2);

    var io: vt.TinyIo = .init;
    var term = try vt.Terminal.init(io.io(), a, .{ .cols = 4, .rows = 1, .colors = try termcore.glue.terminalColors(a, termcore.schemes.scheme("campbell")) });
    defer term.deinit(a);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("hi");
    var state: vt.RenderState = .empty;
    defer state.deinit(a);
    try state.update(a, &term);

    // A surface with padding at the end of each row, as a toolkit may give.
    const width = 4 * renderer.cell_w;
    const pitch = (width + 3) * 4;
    const memory = try a.alignedAlloc(u8, .@"4", pitch * renderer.cell_h);
    defer a.free(memory);
    @memset(memory, 0);
    const canvas: ui.canvas.Canvas = .{ .pitch = pitch, .width = width, .height = renderer.cell_h, .pixels = memory };
    renderer.drawRow(&canvas, 0, 0, &state, 0, null);
    const text = ui.render.pack(state.colors.foreground);
    var lit: usize = 0;
    for (0..canvas.height) |y| {
        for (canvas.row(@intCast(y))) |pixel| lit += @intFromBool(pixel == text);
        // Nothing is written past the picture.
        for (memory[y * pitch + width * 4 .. (y + 1) * pitch]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expect(lit > 0);

    // The status bar, placed and drawn as the console does it.
    const placed = ui.view.layout(640, 200, renderer.cell_w, renderer.cell_h, &settings);
    try std.testing.expect(placed.bar_y != null);
    const screen = try a.alignedAlloc(u8, .@"4", 640 * 200 * 4);
    defer a.free(screen);
    @memset(screen, 0);
    const whole: ui.canvas.Canvas = .{ .pitch = 640 * 4, .width = 640, .height = 200, .pixels = screen };
    ui.view.drawStatusBar(.{ .renderer = &renderer, .settings = &settings, .colors = &state.colors, .layout = placed }, &whole);
    try std.testing.expectEqual(text, whole.row(placed.bar_y.?)[0]);

    // Selecting by mouse, then by copy mode.
    var sel: ui.select.Selector = .{};
    try std.testing.expect(sel.press(&term, 0, 0));
    sel.drag(&term, 1, 0, false);
    try std.testing.expect(sel.release(&term));
    const dragged = ui.select.text(a, &term).?;
    defer a.free(dragged);
    try std.testing.expectEqualStrings("hi", dragged);
    sel.start(&term, .{ .x = 1, .y = 0 });
    try std.testing.expectEqual(ui.select.Outcome.stay, sel.key(&term, ui.select.usCode(47, 'v'), false));
    try std.testing.expectEqual(ui.select.Outcome.copy, sel.key(&term, ui.select.usCode(21, 'y'), false));
    const marked = ui.select.text(a, &term).?;
    defer a.free(marked);
    try std.testing.expectEqualStrings("i", marked);
    sel.end(&term);

    // The boxes, and a command run as the program's own user with its own environment.
    var popup: ui.boxes.Popup = .make("Command failed", "x", "not found", "");
    const frame: ui.view.Frame = .{ .renderer = &renderer, .settings = &settings, .colors = &state.colors, .layout = placed };
    popup.draw(frame, &whole, 1000);
    ui.boxes.drawHelp(frame, &whole, .{ .tty = false }, true);
    var running: ui.commands.Set = .{};
    defer running.end();
    const env = [_:null]?[*:0]const u8{"DKUI_SEEN=yes"};
    try std.testing.expect(running.run("test \"$DKUI_SEEN\" = yes || exit 3; exit 4", std.os.linux.getuid(), "linux", &env) == null);
    var why: [64]u8 = undefined;
    const failed = for (0..2000) |_| {
        if (running.failure(&why)) |failed| break failed;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    } else return error.NeverEnded;
    try std.testing.expect(std.mem.indexOfScalar(u8, failed.why, '4') != null);

    // It starts in the home its environment names, and nothing is left behind after `end`.
    const elsewhere = [_:null]?[*:0]const u8{"HOME=/tmp"};
    try std.testing.expect(running.run("test \"$(pwd)\" = /tmp && exit 5; exit 6", std.os.linux.getuid(), "linux", &elsewhere) == null);
    const where = for (0..2000) |_| {
        if (running.failure(&why)) |f| break f;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    } else return error.NeverEnded;
    try std.testing.expect(std.mem.indexOfScalar(u8, where.why, '5') != null);
    try std.testing.expect(running.run("sleep 30", std.os.linux.getuid(), "linux", null) == null);
    running.end();
    for (0..2000) |_| {
        if (running.reaped()) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    try std.testing.expect(running.reaped());

    // One call draws a row with the picture behind it.
    const picture = try a.alloc(u32, 640 * 200);
    defer a.free(picture);
    @memset(picture, 0x123456);
    var over = renderer;
    over.backdrop = picture;
    over.drawRow(&whole, 0, 0, &state, 0, null);
    try std.testing.expectEqual(@as(u32, 0x123456), whole.row(0)[3 * renderer.cell_w]);
}
