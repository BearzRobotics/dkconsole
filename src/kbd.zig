// SPDX-License-Identifier: GPL-2.0-or-later
//! The kernel's own keymap (SPEC.md 5.11, *Input*): the table `loadkeys`
//! loaded, read back with `KDGKBENT` and `KDGKBDIACRUC`, and the small state
//! machine the kernel's keyboard driver runs (shift state, Caps Lock, Num Lock,
//! dead keys), so the console types what `loadkeys` says it should. No xkbcommon.
//!
//! The decoder produces the text of a key press; the program sees it through
//! libghostty-vt's key encoder, which also gets the physical key and the
//! modifiers. Function, cursor and keypad keys are sent as physical keys.

const std = @import("std");
const sys = @import("sys.zig");
const log = std.log.scoped(.kbd);

// linux/keyboard.h
const KT_LATIN = 0;
const KT_SPEC = 2;
const KT_PAD = 3;
const KT_DEAD = 4;
const KT_CONS = 5;
const KT_SHIFT = 7;
const KT_LOCK = 10;
const KT_SLOCK = 12;
const KT_META = 8;
const KT_LETTER = 11;
const KT_DEAD2 = 13;
const NR_TYPES = 15;

const KG_SHIFT = 0;
const KG_ALTGR = 1;
const KG_CTRL = 2;
const KG_ALT = 3;
const KG_SHIFTL = 4;
const KG_SHIFTR = 5;
const KG_CTRLL = 6;
const KG_CTRLR = 7;
const NR_SHIFT = 9;

const K_HOLE: u16 = 0x0200;
const K_NOSUCHMAP: u16 = 0x027F;
const K_CAPS: u16 = 0x0207;
const K_NUM: u16 = 0x0208;
const K_BARENUMLOCK: u16 = 0x0213;
const K_BOOT: u16 = 0x020C;
const K_HOLD: u16 = 0x0209;
const K_DECRCONSOLE: u16 = 0x0210;
const K_INCRCONSOLE: u16 = 0x0211;

const KDGKBENT: c_ulong = 0x4B46;
const KDGKBDIACRUC: c_ulong = 0x4BFA;
const KDGKBLED: c_ulong = 0x4B64;
const KDSKBLED: c_ulong = 0x4B65;
const LED_SCR = 0x01;
const LED_NUM = 0x02;
const LED_CAP = 0x04;

pub const Diacr = extern struct { diacr: u32, base: u32, result: u32 };
const DiacrTable = extern struct { count: c_uint, entries: [256]Diacr };
const KbEntry = extern struct { table: u8, index: u8, value: u16 };

/// Light or clear the Scroll Lock lamp of the console on `fd`.
pub fn setScrollLockLed(fd: c_int, on: bool) void {
    var flags: u8 = 0;
    if (sys.ioctl(fd, KDGKBLED, &flags) != 0) return;
    const wanted: u8 = if (on) flags | LED_SCR else flags & ~@as(u8, LED_SCR);
    _ = sys.ioctl(fd, KDSKBLED, @as(c_ulong, wanted));
}

/// Tell the console on `fd` which lock keys are on. Its lamps follow; with the keyboard switched
/// off the kernel does not work this out for itself.
pub fn setLockLeds(fd: c_int, caps: bool, num: bool) void {
    var flags: u8 = 0;
    if (sys.ioctl(fd, KDGKBLED, &flags) != 0) return;
    var wanted = flags & ~@as(u8, LED_CAP | LED_NUM);
    if (caps) wanted |= LED_CAP;
    if (num) wanted |= LED_NUM;
    if (wanted != flags) _ = sys.ioctl(fd, KDSKBLED, @as(c_ulong, wanted));
}

/// A key the kernel's console acts on itself.
pub const ConsoleKey = union(enum) { vt: u32, previous_vt, next_vt, hold, boot };

/// evdev codes the decoder needs to know.
const KEY_LEFTMETA = 125;
const KEY_RIGHTMETA = 126;

/// Entries are stored as the ioctl returns them, in `loadkeys` form: the high
/// byte is the type (0-14), or the value is `0xF000 ^ code point` for a
/// Unicode character outside that range.
pub const Keymap = struct {
    allocator: std.mem.Allocator,
    tables: [256]?*[256]u16 = @splat(null),
    diacr: []Diacr = &.{},

    pub fn init(allocator: std.mem.Allocator) Keymap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Keymap) void {
        for (self.tables) |t| if (t) |p| self.allocator.destroy(p);
        self.allocator.free(self.diacr);
        self.* = init(self.allocator);
    }

    /// Read the keymap the kernel holds for the console on `fd`. A table that
    /// cannot be read is left out; an empty keymap still types nothing
    /// harmful, so this never fails except for memory.
    pub fn load(allocator: std.mem.Allocator, fd: c_int) !Keymap {
        var km = init(allocator);
        errdefer km.deinit();
        for (0..256) |t| {
            var first = KbEntry{ .table = @intCast(t), .index = 0, .value = 0 };
            if (sys.ioctl(fd, KDGKBENT, &first) != 0) continue;
            if (first.value == K_NOSUCHMAP) continue;
            const table = try allocator.create([256]u16);
            errdefer allocator.destroy(table);
            for (0..256) |i| {
                var e = KbEntry{ .table = @intCast(t), .index = @intCast(i), .value = 0 };
                table[i] = if (sys.ioctl(fd, KDGKBENT, &e) == 0) e.value else K_HOLE;
            }
            km.tables[t] = table;
        }
        var dt: DiacrTable = undefined;
        if (sys.ioctl(fd, KDGKBDIACRUC, &dt) == 0 and dt.count <= 256) {
            km.diacr = try allocator.dupe(Diacr, dt.entries[0..dt.count]);
        }
        var n: usize = 0;
        for (km.tables) |t| {
            if (t != null) n += 1;
        }
        log.debug("keymap: {d} table(s) read from the kernel", .{n});
        return km;
    }

    pub fn get(self: *const Keymap, table: usize, code: u32) u16 {
        if (table >= 256 or code >= 256) return K_HOLE;
        const t = self.tables[table] orelse return K_HOLE;
        return t[code];
    }

    fn compose(self: *const Keymap, diacr: u32, base: u32) ?u32 {
        for (self.diacr) |d| if (d.diacr == diacr and d.base == base) return d.result;
        return null;
    }
};

pub const Action = enum { press, repeat, release };

/// What a key event came to. `text` is what the key types (empty for keys that
/// type nothing, and for releases).
pub const Event = struct {
    code: u16,
    action: Action,
    text: [16]u8 = undefined,
    text_len: u8 = 0,
    /// The character the key types with no shift held; 0 if none.
    unshifted: u21 = 0,
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,

    pub fn textSlice(self: *const Event) []const u8 {
        return self.text[0..self.text_len];
    }
};

pub const Decoder = struct {
    km: *const Keymap,
    held: [NR_SHIFT]u8 = @splat(0),
    meta_left: bool = false,
    meta_right: bool = false,
    caps: bool = false,
    num: bool = false,
    /// Modifiers locked on (`..._Lock` keys), and locked for the next key only (sticky).
    lock: u8 = 0,
    slock: u8 = 0,
    /// The pending dead key's diacritic, as a code point.
    dead: ?u32 = null,

    pub fn init(km: *const Keymap) Decoder {
        return .{ .km = km };
    }

    /// Release everything: used when the VT is left, so a key still held then
    /// does not stay stuck.
    pub fn reset(self: *Decoder) void {
        self.held = @splat(0);
        self.meta_left = false;
        self.meta_right = false;
        self.dead = null;
        self.slock = 0;
    }

    /// The keymap table in force: the modifiers of `mask` that are held, with the locks, as the
    /// kernel combines them.
    pub fn state(self: *const Decoder, mask: u8) u8 {
        var held: u8 = 0;
        inline for (0..8) |bit| {
            if (self.held[bit] > 0) held |= @as(u8, 1) << bit;
        }
        return ((held & mask) | self.slock) ^ self.lock;
    }

    /// The modifiers that choose what is typed. Ctrl and Alt are the program's business, except
    /// where the keymap puts another printable character on the combination.
    const text_mask: u8 = (1 << KG_SHIFT) | (1 << KG_ALTGR) | (1 << KG_SHIFTL) | (1 << KG_SHIFTR);

    pub fn ctrlHeld(self: *const Decoder) bool {
        return self.held[KG_CTRL] > 0 or self.held[KG_CTRLL] > 0 or self.held[KG_CTRLR] > 0;
    }

    pub fn altHeld(self: *const Decoder) bool {
        return self.held[KG_ALT] > 0;
    }

    /// What the keymap makes of this key with the modifiers now held, if it is one the kernel's
    /// console handles itself: by default Alt+F1 to F12, Alt+Left and Right, Scroll Lock and
    /// Ctrl+Alt+Del, and whatever `loadkeys` puts there instead.
    pub fn consoleKey(self: *const Decoder, code: u16) ?ConsoleKey {
        const value = self.km.get(self.state(0xff), code);
        if (value >> 8 == KT_CONS) return .{ .vt = (value & 0xff) + 1 };
        return switch (value) {
            K_DECRCONSOLE => .previous_vt,
            K_INCRCONSOLE => .next_vt,
            K_HOLD => .hold,
            K_BOOT => .boot,
            else => null,
        };
    }

    /// A key that was already down when the keyboard was opened: remember it if it is a modifier.
    pub fn noteHeld(self: *Decoder, code: u16) void {
        if (code == KEY_LEFTMETA) self.meta_left = true;
        if (code == KEY_RIGHTMETA) self.meta_right = true;
        const plain = self.km.get(0, code);
        if (plain >> 8 == KT_SHIFT and (plain & 0xff) < NR_SHIFT) self.held[plain & 0xff] +|= 1;
    }

    /// Takes over the kernel's lock keys, as `KDGKBLED` reports them.
    pub fn setLocks(self: *Decoder, flags: u8) void {
        self.num = flags & LED_NUM != 0;
        self.caps = flags & LED_CAP != 0;
    }

    /// Reads the lock keys of the console on `fd`.
    pub fn readLocks(self: *Decoder, fd: c_int) void {
        var flags: u8 = 0;
        if (sys.ioctl(fd, KDGKBLED, &flags) == 0) self.setLocks(flags);
    }

    pub fn shiftHeld(self: *const Decoder) bool {
        return self.held[KG_SHIFT] > 0 or self.held[KG_SHIFTL] > 0 or self.held[KG_SHIFTR] > 0;
    }

    /// Feed one `EV_KEY` event (`value` 0 release, 1 press, 2 repeat).
    pub fn feed(self: *Decoder, code: u16, value: i32) Event {
        const action: Action = switch (value) {
            0 => .release,
            2 => .repeat,
            else => .press,
        };
        const plain = self.km.get(0, code);

        // Modifier bookkeeping happens on press and release only.
        if (code == KEY_LEFTMETA) self.meta_left = action != .release;
        if (code == KEY_RIGHTMETA) self.meta_right = action != .release;
        // What the key is under the modifiers in force, which is where lock keys can live.
        const active = self.km.get(self.state(0xff), code);
        if ((plain >> 8 == KT_SHIFT or plain >> 8 == KT_SLOCK) and action != .repeat) {
            var bit = plain & 0xff;
            // CapsShift is a Shift that also ends Caps Lock.
            if (plain >> 8 == KT_SHIFT and bit == NR_SHIFT) {
                bit = KG_SHIFT;
                if (action == .press) self.caps = false;
            }
            if (bit < NR_SHIFT) {
                if (action == .press) {
                    self.held[bit] +|= 1;
                } else if (self.held[bit] > 0) self.held[bit] -= 1;
            }
        }
        if (action == .press) {
            const mod = @as(u8, 1) << @intCast(active & 7);
            if (active >> 8 == KT_LOCK) self.lock ^= mod;
            if (active >> 8 == KT_SLOCK) {
                self.slock ^= mod;
                // As the kernel: a combination with no table starts over from this key.
                if (self.km.tables[self.lock ^ self.slock] == null) self.slock = mod;
            }
        }
        // A sticky modifier lasts for one key.
        defer if (action == .press and active >> 8 != KT_SLOCK) {
            self.slock = 0;
        };
        if (action == .press) {
            if (plain == K_CAPS) self.caps = !self.caps;
            if (plain == K_NUM or plain == K_BARENUMLOCK) self.num = !self.num;
        }

        var ev: Event = .{
            .code = code,
            .action = action,
            .shift = self.shiftHeld(),
            .ctrl = self.ctrlHeld(),
            .alt = self.altHeld(),
            .super = self.meta_left or self.meta_right,
            .caps_lock = self.caps,
            .num_lock = self.num,
        };
        if (action == .release) return ev;

        ev.unshifted = self.charOf(plain) orelse 0;
        var index = self.state(text_mask);
        if (ev.ctrl or ev.alt) {
            const full = self.state(0xff);
            if (self.charOf(self.km.get(full, code))) |cp| {
                if (cp >= 0x20 and cp != 0x7f) index = full;
            }
        }
        var shifted = self.km.get(index, code);
        // Caps Lock gives a letter key the other Shift level of the keymap, whatever is there.
        if (shifted >> 8 == KT_LETTER and self.caps and self.km.tables[index ^ 1] != null) shifted = self.km.get(index ^ 1, code);
        if (self.charOf(shifted)) |cp| {
            self.emit(&ev, cp);
        } else if (self.deadOf(shifted)) |diacr| {
            if (action == .press) self.startDead(&ev, diacr);
        }
        return ev;
    }

    /// The character an entry types, or null if it types none (modifier, function key, dead key,
    /// hole...).
    fn charOf(self: *const Decoder, value: u16) ?u21 {
        const t = value >> 8;
        if (t >= NR_TYPES) return unicode(value ^ 0xF000);
        switch (t) {
            KT_LATIN, KT_LETTER => return if (value & 0xff == 0) null else @intCast(value & 0xff),
            KT_PAD => {
                if (!self.num) return null;
                const pad = "0123456789+-*/\r,.?()#";
                const i = value & 0xff;
                return if (i < pad.len) pad[i] else null;
            },
            else => return null,
        }
    }

    fn unicode(v: u16) ?u21 {
        return if (v < 0x20 or v == 0x7f) null else @intCast(v);
    }

    fn deadOf(self: *const Decoder, value: u16) ?u32 {
        _ = self;
        const t = value >> 8;
        if (t == KT_DEAD) {
            // The kernel's `ret_diacr`: grave, acute, circumflex, tilde, diaeresis, cedilla, macron...
            const ret = "`'^~\",_U.*=cki#o!?+-)(:n;$@";
            const i = value & 0xff;
            return if (i < ret.len) ret[i] else null;
        }
        if (t == KT_DEAD2) return value & 0xff;
        return null;
    }

    fn startDead(self: *Decoder, ev: *Event, diacr: u32) void {
        if (self.dead) |pending| {
            self.dead = null;
            // The same one twice types the accent itself.
            if (pending == diacr) return self.emit(ev, @intCast(pending));
            // Another either combines with it, or the first is typed and the second waits.
            if (self.km.compose(pending, diacr)) |both| {
                self.dead = both;
                return;
            }
            self.emit(ev, @intCast(pending));
        }
        self.dead = diacr;
    }

    fn emit(self: *Decoder, ev: *Event, cp: u21) void {
        var n: usize = 0;
        if (self.dead) |diacr| {
            self.dead = null;
            if (cp == ' ') {
                n += encode(ev.text[n..], @intCast(diacr));
            } else if (self.km.compose(diacr, cp)) |res| {
                n += encode(ev.text[n..], @intCast(res));
            } else {
                n += encode(ev.text[n..], @intCast(diacr));
                n += encode(ev.text[n..], cp);
            }
        } else n += encode(ev.text[n..], cp);
        ev.text_len = @intCast(n);
    }

    fn encode(buf: []u8, cp: u21) usize {
        return std.unicode.utf8Encode(cp, buf) catch 0;
    }
};

/// Whether the key switches to another VT (Ctrl+Alt+F1..F12): returns the VT.
pub fn vtSwitch(ev: *const Event) ?u32 {
    if (ev.action != .press or !ev.ctrl or !ev.alt) return null;
    return switch (ev.code) {
        59...68 => ev.code - 59 + 1, // KEY_F1..KEY_F10
        87 => 11, // KEY_F11
        88 => 12, // KEY_F12
        else => null,
    };
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn K(t: u16, v: u16) u16 {
    return (t << 8) | v;
}

/// A tiny US-like keymap: Esc is 1, 'a' is 30, left Shift 42, left Ctrl 29,
/// left Alt 56, Caps 58, '1' is 2, numpad 7 is 71, Num 69, 'e' 18, dead acute
/// on 40 (apostrophe key), dead tilde on 41, space 57, AltGr 100.
fn testKeymap(a: std.mem.Allocator) !Keymap {
    var km = Keymap.init(a);
    errdefer km.deinit();
    for ([_]usize{ 0, 1, 2, 3 }) |t| {
        const tab = try a.create([256]u16);
        tab.* = @splat(K(KT_SPEC, 0));
        km.tables[t] = tab;
    }
    const t0 = km.tables[0].?;
    const t1 = km.tables[1].?; // shift
    const t2 = km.tables[2].?; // altgr
    t0[30] = K(KT_LETTER, 'a');
    t1[30] = K(KT_LETTER, 'A');
    t0[18] = K(KT_LETTER, 'e');
    t1[18] = K(KT_LETTER, 'E');
    t0[2] = K(KT_LATIN, '1');
    t1[2] = K(KT_LATIN, '!');
    t2[2] = 0xF000 ^ 0x00B9; // U+00B9 superscript one, as a Unicode entry
    t0[57] = K(KT_LATIN, ' ');
    t1[57] = K(KT_LATIN, ' ');
    t0[42] = K(KT_SHIFT, KG_SHIFT);
    t0[29] = K(KT_SHIFT, KG_CTRL);
    t0[56] = K(KT_SHIFT, KG_ALT);
    t0[100] = K(KT_SHIFT, KG_ALTGR);
    t0[58] = K_CAPS;
    t0[69] = K_NUM;
    t0[71] = K(KT_PAD, 7);
    t0[40] = K(KT_DEAD, 1); // acute
    t1[40] = K(KT_DEAD, 4); // diaeresis on Shift
    t0[41] = K(KT_DEAD, 3); // tilde
    km.diacr = try a.dupe(Diacr, &.{
        .{ .diacr = '\'', .base = 'e', .result = 0xE9 },
        .{ .diacr = '"', .base = 'e', .result = 0xEB },
    });
    return km;
}

fn typed(d: *Decoder, code: u16) []const u8 {
    const ev = d.feed(code, 1);
    _ = d.feed(code, 0);
    // The text is copied out of the stack event before it goes away.
    const S = struct {
        var buf: [16]u8 = undefined;
    };
    @memcpy(S.buf[0..ev.text_len], ev.textSlice());
    return S.buf[0..ev.text_len];
}

test "plain, shifted and caps-lock letters" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    try testing.expectEqualStrings("a", typed(&d, 30));
    _ = d.feed(42, 1);
    try testing.expectEqualStrings("A", typed(&d, 30));
    try testing.expectEqualStrings("!", typed(&d, 2));
    _ = d.feed(42, 0);
    try testing.expectEqualStrings("a", typed(&d, 30));
    _ = d.feed(58, 1);
    _ = d.feed(58, 0);
    try testing.expectEqualStrings("A", typed(&d, 30));
    try testing.expectEqualStrings("1", typed(&d, 2)); // caps does not shift digits
    _ = d.feed(42, 1);
    try testing.expectEqualStrings("a", typed(&d, 30)); // shift + caps cancel on letters
}

test "AltGr reaches the unicode entry" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    _ = d.feed(100, 1);
    try testing.expectEqualStrings("\u{B9}", typed(&d, 2));
}

test "modifiers are reported and releases type nothing" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    _ = d.feed(29, 1);
    const ev = d.feed(30, 1);
    try testing.expect(ev.ctrl and !ev.shift and !ev.alt);
    try testing.expectEqual(@as(u21, 'a'), ev.unshifted);
    const rel = d.feed(30, 0);
    try testing.expectEqual(@as(u8, 0), rel.text_len);
    _ = d.feed(29, 0);
    try testing.expect(!d.feed(30, 1).ctrl);
}

test "dead keys compose, and fall back to the accent" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    try testing.expectEqualStrings("", typed(&d, 40));
    try testing.expectEqualStrings("\u{E9}", typed(&d, 18)); // ' + e
    try testing.expectEqualStrings("", typed(&d, 40));
    try testing.expectEqualStrings("'", typed(&d, 57)); // ' + space
    try testing.expectEqualStrings("", typed(&d, 40));
    try testing.expectEqualStrings("'", typed(&d, 40)); // ' ' types an accent
    try testing.expectEqualStrings("", typed(&d, 41));
    try testing.expectEqualStrings("~a", typed(&d, 30)); // no composition: both
}

test "numpad types digits only with Num Lock" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    try testing.expectEqualStrings("", typed(&d, 71));
    _ = d.feed(69, 1);
    _ = d.feed(69, 0);
    try testing.expectEqualStrings("7", typed(&d, 71));
}

test "ctrl+alt+function switches vt" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    _ = d.feed(29, 1);
    _ = d.feed(56, 1);
    const ev = d.feed(60, 1); // F2
    try testing.expectEqual(@as(?u32, 2), vtSwitch(&ev));
    const f12 = d.feed(88, 1);
    try testing.expectEqual(@as(?u32, 12), vtSwitch(&f12));
    _ = d.feed(56, 0);
    try testing.expect(vtSwitch(&d.feed(60, 1)) == null);
}

test "every one of the kernel's dead keys works, and a second does not lose the first" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    km.tables[0].?[39] = K(KT_DEAD, 11); // caron, 'c' to the kernel
    testing.allocator.free(km.diacr);
    km.diacr = try testing.allocator.dupe(Diacr, &.{.{ .diacr = 'c', .base = 'e', .result = 0x11B }});
    var d = Decoder.init(&km);
    try testing.expectEqualStrings("", typed(&d, 39));
    try testing.expectEqualStrings("\u{11B}", typed(&d, 18));
    try testing.expectEqualStrings("", typed(&d, 40)); // acute
    try testing.expectEqualStrings("'", typed(&d, 41)); // then tilde: the acute is typed
    try testing.expectEqualStrings("~", typed(&d, 57)); // and the tilde was waiting
}

test "lock, sticky and CapsShift keys, and characters on Ctrl combinations" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    km.tables[0].?[70] = K(KT_LOCK, KG_ALTGR);
    km.tables[2].?[70] = K(KT_LOCK, KG_ALTGR);
    km.tables[0].?[54] = K(KT_SLOCK, KG_SHIFT);
    km.tables[0].?[97] = K(KT_SHIFT, 9); // CapsShift
    const ctrl = try testing.allocator.create([256]u16);
    ctrl.* = @splat(K(KT_SPEC, 0));
    ctrl[30] = K(KT_LATIN, 1); // Ctrl+a, a control code: the program is sent 'a' with Ctrl as before
    ctrl[2] = 0xF000 ^ 0x20AC; // Ctrl+1 types a euro
    km.tables[4] = ctrl;
    var d = Decoder.init(&km);
    try testing.expectEqualStrings("", typed(&d, 70));
    try testing.expectEqualStrings("\u{B9}", typed(&d, 2));
    try testing.expectEqualStrings("", typed(&d, 70));
    try testing.expectEqualStrings("1", typed(&d, 2));
    _ = typed(&d, 54);
    try testing.expectEqualStrings("A", typed(&d, 30));
    try testing.expectEqualStrings("a", typed(&d, 30));
    _ = typed(&d, 58); // Caps Lock on
    _ = d.feed(97, 1);
    try testing.expect(!d.caps and d.shiftHeld());
    _ = d.feed(97, 0);
    _ = d.feed(29, 1);
    try testing.expectEqualStrings("a", typed(&d, 30));
    try testing.expectEqualStrings("\u{20AC}", typed(&d, 2));
}

test "Caps Lock takes a letter from the keymap's other Shift level" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    km.tables[0].?[23] = K(KT_LETTER, 'i');
    km.tables[1].?[23] = K(KT_LETTER, 0xDD); // not the ASCII capital, as in Turkish maps
    var d = Decoder.init(&km);
    _ = typed(&d, 58);
    try testing.expectEqualStrings("\u{DD}", typed(&d, 23));
}

test "modifiers already down when the VT is shown are known, and end when let go" {
    var km = try testKeymap(testing.allocator);
    defer km.deinit();
    var d = Decoder.init(&km);
    d.noteHeld(29);
    d.noteHeld(56);
    d.noteHeld(30); // a letter is not a modifier
    try testing.expect(d.ctrlHeld() and d.altHeld() and !d.shiftHeld());
    _ = d.feed(29, 0);
    _ = d.feed(56, 0);
    try testing.expect(!d.ctrlHeld() and !d.altHeld());
}
