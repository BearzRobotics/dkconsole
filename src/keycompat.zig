// SPDX-License-Identifier: GPL-2.0-or-later
//! Keys for the TERM the login was given. The key encoder is xterm's; a program
//! started with another TERM reads its keys from that terminfo entry, and a few
//! entries differ from xterm for common keys. This rewrites those sequences, so
//! that `TERM=linux` and `TERM=screen`/`tmux` programs get the codes they expect.
//!
//! Only plain keys are rewritten. A key with modifiers (`ESC [ 1 ; 5 C`) is
//! xterm's own form, which no entry for these names asks for, so it passes
//! unchanged. Sources: terminfo entries `linux` (kf1..kf5, khome, kend),
//! `screen` and `tmux` (khome, kend), as shipped with ncurses 6.

const std = @import("std");

pub const Profile = enum {
    /// xterm and everything that is not one of the others: sequences pass unchanged.
    xterm,
    /// The kernel console: F1 to F5 are `ESC [ [ A` to `E`, Home and End are `ESC [ 1 ~` and `ESC [ 4 ~`.
    linux,
    /// screen and tmux: Home and End are `ESC [ 1 ~` and `ESC [ 4 ~`; F keys are xterm's.
    screen,
};

pub fn profileFor(term: []const u8) Profile {
    if (std.mem.startsWith(u8, term, "linux")) return .linux;
    if (std.mem.startsWith(u8, term, "screen") or std.mem.startsWith(u8, term, "tmux")) return .screen;
    return .xterm;
}

const Rule = struct { from: []const u8, to: []const u8 };

const home_end = [_]Rule{
    .{ .from = "\x1b[H", .to = "\x1b[1~" },
    .{ .from = "\x1bOH", .to = "\x1b[1~" },
    .{ .from = "\x1b[F", .to = "\x1b[4~" },
    .{ .from = "\x1bOF", .to = "\x1b[4~" },
};

const linux_f = [_]Rule{
    .{ .from = "\x1bOP", .to = "\x1b[[A" },
    .{ .from = "\x1bOQ", .to = "\x1b[[B" },
    .{ .from = "\x1bOR", .to = "\x1b[[C" },
    .{ .from = "\x1bOS", .to = "\x1b[[D" },
    .{ .from = "\x1b[15~", .to = "\x1b[[E" },
};

/// `seq` as the profile's terminfo entry spells it: `seq` itself, or one of the
/// replacements, which are constants.
pub fn translate(profile: Profile, seq: []const u8) []const u8 {
    if (profile == .xterm or seq.len < 3 or seq[0] != 0x1b) return seq;
    for (home_end) |r| if (std.mem.eql(u8, seq, r.from)) return r.to;
    if (profile == .linux) for (linux_f) |r| if (std.mem.eql(u8, seq, r.from)) return r.to;
    return seq;
}

const testing = std.testing;

test "profile by TERM name" {
    try testing.expectEqual(Profile.xterm, profileFor("xterm-256color"));
    try testing.expectEqual(Profile.xterm, profileFor("vt100"));
    try testing.expectEqual(Profile.linux, profileFor("linux"));
    try testing.expectEqual(Profile.linux, profileFor("linux-16color"));
    try testing.expectEqual(Profile.screen, profileFor("screen-256color"));
    try testing.expectEqual(Profile.screen, profileFor("tmux-256color"));
}

test "linux keys" {
    try testing.expectEqualStrings("\x1b[[A", translate(.linux, "\x1bOP"));
    try testing.expectEqualStrings("\x1b[[E", translate(.linux, "\x1b[15~"));
    try testing.expectEqualStrings("\x1b[1~", translate(.linux, "\x1b[H"));
    try testing.expectEqualStrings("\x1b[4~", translate(.linux, "\x1bOF"));
    // F6 and up are the same in both, and so are the arrows and modified keys.
    try testing.expectEqualStrings("\x1b[17~", translate(.linux, "\x1b[17~"));
    try testing.expectEqualStrings("\x1b[A", translate(.linux, "\x1b[A"));
    try testing.expectEqualStrings("\x1b[1;5C", translate(.linux, "\x1b[1;5C"));
    try testing.expectEqualStrings("a", translate(.linux, "a"));
}

test "screen changes Home and End only, xterm changes nothing" {
    try testing.expectEqualStrings("\x1b[1~", translate(.screen, "\x1b[H"));
    try testing.expectEqualStrings("\x1bOP", translate(.screen, "\x1bOP"));
    try testing.expectEqualStrings("\x1b[H", translate(.xterm, "\x1b[H"));
}
