// SPDX-License-Identifier: GPL-2.0-or-later
//! The group and one-line description of every setting, for the menu
//! (`dkconsole config tui`). The long documentation stays in
//! data/config.example.toml; a test fails if a setting in `config.keys` has no
//! entry here, or an entry names no setting.

const std = @import("std");
const config = @import("config.zig");

pub const Info = struct {
    name: []const u8,
    group: []const u8,
    help: []const u8,
};

/// The order the menu shows its groups in.
pub const groups = [_][]const u8{ "Display", "Fonts", "Colors", "Layout", "Status bar", "Terminal", "Capture", "Input", "Keys", "Commands", "Power and bell", "Login", "Logging", "Users" };

pub const table = [_]Info{
    .{ .name = "bind-copy", .group = "Keys", .help = "Copy the selection. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-paste", .group = "Keys", .help = "Paste what was copied. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-copy-mode", .group = "Keys", .help = "Select with the keyboard. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-help", .group = "Keys", .help = "List the keys. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-blank", .group = "Keys", .help = "Blank the screen at once. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-screenshot", .group = "Keys", .help = "Save a screenshot. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-drop-down", .group = "Keys", .help = "Show or hide a second terminal over the top of the screen, as who is logged in. Such as f12, or none." },
    .{ .name = "bind-webcam", .group = "Keys", .help = "Turn the webcam (the screen as a camera, needs v4l2loopback) on or off. Such as shift+f5, or none." },
    .{ .name = "bind-record", .group = "Keys", .help = "Start or stop recording (needs ffmpeg). Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-scroll-up", .group = "Keys", .help = "Scroll back a screen. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-scroll-down", .group = "Keys", .help = "Scroll forward a screen. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-scroll-top", .group = "Keys", .help = "Go to the oldest line. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-scroll-bottom", .group = "Keys", .help = "Go to the newest line. Such as ctrl+shift+c or shift+f1, commas between several, or none." },
    .{ .name = "bind-next-screen", .group = "Keys", .help = "Move the keyboard to the next monitor (monitors = separate). Such as super+tab, or none." },
    .{ .name = "monitors", .group = "Display", .help = "mirror: every monitor shows the same. separate: each has its own login; super+tab moves between them." },
    .{ .name = "mode", .group = "Display", .help = "Display mode, e.g. 1920x1080 or 1920x1080@60. Empty: the display's preferred mode." },
    .{ .name = "display", .group = "Display", .help = "Empty: every monitor, mirrored. Or the one to use, e.g. HDMI-A-1 (see `dkconsole report`)." },
    .{ .name = "scale", .group = "Display", .help = "1, or 2 to double every pixel on very dense screens." },
    .{ .name = "font", .group = "Fonts", .help = "Font file (PSF or TrueType), or spleen-16/-24/-32/-64. Empty: the built-in font." },
    .{ .name = "fallback-fonts", .group = "Fonts", .help = "Font files for characters the main font lacks, separated by commas." },
    .{ .name = "font-size", .group = "Fonts", .help = "Cell height in pixels: built-in 16/24/32/64, TrueType any. A PSF font has its own fixed size and ignores this. 0: from the screen, at least 24 where 80x24 fits." },
    .{ .name = "color-scheme", .group = "Colors", .help = "A built-in scheme (linux, the default; campbell, nord, dracula, ... press Enter to cycle) or the name of your own: NAME.toml in ~/.config/dkterm/schemes, /etc/dkterm/schemes or /usr/share/dkterm/schemes." },
    .{ .name = "foreground", .group = "Colors", .help = "Text color as #rrggbb, replacing the scheme's. Empty: the scheme's own." },
    .{ .name = "background", .group = "Colors", .help = "Background color as #rrggbb, replacing the scheme's. Empty: the scheme's own." },
    .{ .name = "background-image", .group = "Colors", .help = "A PNG or JPEG file shown behind the text, scaled to fill the screen. Empty: none." },
    .{ .name = "background-opacity", .group = "Colors", .help = "How strongly the picture shows through the background color, 0 to 100 percent." },
    .{ .name = "cursor-color", .group = "Colors", .help = "Cursor color as #rrggbb. Empty: the text color." },
    .{ .name = "palette", .group = "Colors", .help = "The 16 ANSI colors as #rrggbb, separated by commas; fewer set the first ones." },
    .{ .name = "bold-bright", .group = "Colors", .help = "Draw bold text in colors 0-7 in the bright colors 8-15, as the Linux console does." },
    .{ .name = "padding", .group = "Layout", .help = "Pixels kept clear around the text (useful where a TV crops the edges)." },
    .{ .name = "max-columns", .group = "Layout", .help = "Largest grid width in characters; 0 as wide as fits, otherwise at least 20." },
    .{ .name = "max-rows", .group = "Layout", .help = "Largest grid height in characters; 0 as tall as fits, otherwise at least 5." },
    .{ .name = "status-bar", .group = "Status bar", .help = "A row of text at the top or bottom of the screen: off, top or bottom." },
    .{ .name = "status-left", .group = "Status bar", .help = "Left end of the bar. {host} {vt} {title} {date} {time} {battery} {net} {help} are filled in." },
    .{ .name = "status-right", .group = "Status bar", .help = "Right end of the bar. {host} {vt} {title} {date} {time} {battery} {net} {help} are filled in." },
    .{ .name = "clock-24h", .group = "Status bar", .help = "24-hour clock; off for 12-hour with AM/PM." },
    .{ .name = "clock-seconds", .group = "Status bar", .help = "Show seconds. The bar then wakes once a second instead of once a minute." },
    .{ .name = "date-format", .group = "Status bar", .help = "iso 2026-12-05, us 12/05/2026, eu 05/12/2026 or long Sat 5 Dec 2026." },
    .{ .name = "status-foreground", .group = "Status bar", .help = "Bar text color as #rrggbb. Empty: the terminal's background color." },
    .{ .name = "status-background", .group = "Status bar", .help = "Bar background as #rrggbb. Empty: the terminal's text color." },
    .{ .name = "clock-overlay", .group = "Status bar", .help = "A clock in a corner, with or without the bar: off, top-left, top-right, bottom-left or bottom-right." },
    .{ .name = "clock-overlay-text", .group = "Status bar", .help = "What the corner clock says. {host} {vt} {date} {time} {battery} {net} are filled in." },
    .{ .name = "term", .group = "Terminal", .help = "TERM for the login. xterm-256color suits the emulator; linux and screen/tmux adjust key codes." },
    .{ .name = "colorterm", .group = "Terminal", .help = "COLORTERM for the login: truecolor, 24bit, or empty to leave it unset." },
    .{ .name = "cursor-style", .group = "Terminal", .help = "Cursor shape unless a program chooses one: block, bar or underline." },
    .{ .name = "cursor-blink", .group = "Terminal", .help = "Blink the cursor. Off lets an idle machine sleep." },
    .{ .name = "scrollback-lines", .group = "Terminal", .help = "Lines kept for Shift+PageUp; 0 keeps none." },
    .{ .name = "scrollbar", .group = "Terminal", .help = "Strip showing where the screen is in the history: off, auto (while scrolled back) or always." },
    .{ .name = "osc52", .group = "Terminal", .help = "Let programs set the paste buffer. Off: only what you select can be pasted." },
    .{ .name = "image-max-megapixels", .group = "Terminal", .help = "Largest picture (millions of pixels) the terminal will decode; larger ones are refused. 8K is 33; a phone photo 12-50." },
    .{ .name = "image-shared-memory", .group = "Terminal", .help = "Let programs send pictures by shared memory (kitty graphics t=s). Off: direct data only." },
    .{ .name = "image-memory", .group = "Terminal", .help = "Megabytes of image data (kitty graphics) the terminal stores; 0 turns it off." },
    .{ .name = "screenshot-dir", .group = "Capture", .help = "Directory for the PNG that Print Screen or Shift+F3 saves. Empty: your ~/Pictures or home. It must exist. f: browse." },
    .{ .name = "record-dir", .group = "Capture", .help = "Directory for the video that Shift+F4 records with ffmpeg. Empty: your ~/Videos or home. It must exist. f: browse." },
    .{ .name = "record-max-minutes", .group = "Capture", .help = "A recording stops by itself after this many minutes. 0: never (it then runs until you stop it or the disk is full)." },
    .{ .name = "webcam-device", .group = "Capture", .help = "The v4l2loopback device the webcam writes to, such as /dev/video2. Empty: the first one." },
    .{ .name = "webcam-load-module", .group = "Capture", .help = "When the webcam finds no v4l2loopback module loaded, run modprobe for it (4 devices, exclusive_caps=1). Only the system file can set this: it loads a kernel module." },
    .{ .name = "webcam-autostart", .group = "Capture", .help = "Start the webcam at login. Others who may open the device then see your screen." },
    .{ .name = "record-audio", .group = "Capture", .help = "Record a microphone with the video: default, or a source's name. Empty: no sound." },
    .{ .name = "key-repeat-delay", .group = "Input", .help = "Milliseconds before a held key repeats; 0 keeps the keyboard's own." },
    .{ .name = "key-repeat-rate", .group = "Input", .help = "Repeats per second of a held key; 0 keeps the keyboard's own." },
    .{ .name = "mouse", .group = "Input", .help = "Use the mouse or touchpad: pointer, selecting, scrolling. Off ignores them." },
    .{ .name = "shared-clipboard", .group = "Input", .help = "Text copied on one of your consoles can be pasted on the others you are logged in on." },
    .{ .name = "drop-down-height", .group = "Input", .help = "How much of the screen the drop-down terminal covers, in percent." },
    .{ .name = "blank-power-off", .group = "Power and bell", .help = "A blanked screen also puts the monitor to sleep. Takes a few seconds to wake." },
    .{ .name = "blank-timeout", .group = "Power and bell", .help = "Seconds without input before the screen goes black; 0 never. Any key or click wakes it (Shift+F2 blanks at once)." },
    .{ .name = "visual-bell", .group = "Power and bell", .help = "Flash a frame around the screen when a program rings the bell." },
    .{ .name = "minimal", .group = "Login", .help = "true (the default): until someone has logged in, use only the built-in font and colour schemes and show no picture (no file is parsed before login). The issue file is still shown." },
    .{ .name = "user-settings", .group = "Users", .help = "false: nothing of a user's is read (their settings file, colour schemes, fonts, pictures, commands). Only the administrator may set it." },
    .{ .name = "locked", .group = "Users", .help = "Settings users may not change in their own ~/.config/dkconsole/config.toml, separated by commas." },
    .{ .name = "login-program", .group = "Login", .help = "Program that asks for the name and password. Empty: the first login found." },
    .{ .name = "login-preserve-env", .group = "Login", .help = "Start login with -p so TERM and COLORTERM reach the shell. Off for a login that rejects -p." },
    .{ .name = "issue-file", .group = "Login", .help = "Banner shown before each login (\\n \\l \\s ... expand). Empty: no banner." },
    .{ .name = "fallback", .group = "Login", .help = "Command to run when the console cannot start or crashed 3 times; %N is the VT. Read at start." },
    .{ .name = "log-level", .group = "Logging", .help = "How much is logged: error, warn, info or debug." },
};

pub fn info(name: []const u8) ?*const Info {
    for (&table) |*i| if (std.mem.eql(u8, i.name, name)) return i;
    return null;
}

const testing = std.testing;

test "every setting has help and a known group, and every entry is a setting" {
    for (&config.keys) |*k| {
        const i = info(k.name) orelse {
            std.debug.print("no entry in settings_help.table for '{s}'\n", .{k.name});
            return error.MissingHelp;
        };
        try testing.expect(i.help.len > 0);
        var known = false;
        for (groups) |g| known = known or std.mem.eql(u8, g, i.group);
        try testing.expect(known);
    }
    for (&table) |*i| try testing.expect(config.find(i.name) != null);
    try testing.expectEqual(config.keys.len, table.len);
}

test "the manual page describes every setting" {
    const sys = @import("sys.zig");
    const page = try sys.readFile(testing.allocator, "man/dkconsole.toml.5", 1 << 20);
    defer testing.allocator.free(page);
    for (&config.keys) |*k| {
        // roff writes the hyphen of a name as \-: the page has ".B font\-size" on a line of its own
        const name = try std.mem.replaceOwned(u8, testing.allocator, k.name, "-", "\\-");
        defer testing.allocator.free(name);
        const line = try std.fmt.allocPrint(testing.allocator, "\n.B {s}\n", .{name});
        defer testing.allocator.free(line);
        if (std.mem.indexOf(u8, page, line) == null) {
            std.debug.print("man/dkconsole.toml.5 does not describe '{s}'\n", .{k.name});
            return error.MissingInManPage;
        }
    }
}
