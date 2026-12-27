// SPDX-License-Identifier: GPL-2.0-or-later
//! One console on one VT (SPEC.md 5.11): libghostty-vt for the terminal, a pty
//! with `login` in it, the kernel's VT layer, DRM for the screen, evdev for the
//! keyboard and mouse. A single `poll` loop drives all of it, so an idle console
//! sleeps until something happens.

const std = @import("std");
const builtin = @import("builtin");
const vt = @import("ghostty-vt");
const termcore = @import("termcore");
const Pty = termcore.pty.Pty;
const config = @import("config.zig");
const configtool = @import("configtool.zig");
const drm = @import("drm.zig");
const evdev = @import("evdev.zig");
const fallback = @import("fallback.zig");
const issue = @import("issue.zig");
const build_options = @import("build_options");
const kbd = @import("kbd.zig");
const psf = @import("psf.zig");
const ttf = @import("ttf.zig");
const render = @import("render.zig");
const sys = @import("sys.zig");
const imgdecode = @import("imgdecode.zig");
const wallpaper = @import("wallpaper.zig");
const clipboard = @import("clipboard.zig");
const png_mod = @import("png.zig");
const terminfo = @import("terminfo.zig");
const keycompat = @import("keycompat.zig");
const binds = @import("binds.zig");
const commands = @import("commands.zig");
const screens = @import("screens.zig");
const userscheme = @import("userscheme.zig");
const record = @import("record.zig");
const status = @import("status.zig");
const sensors = @import("sensors.zig");
const app = @import("app.zig");
const webcam = @import("webcam.zig");
const view = @import("view.zig");
const boxes = @import("boxes.zig");
const select = @import("select.zig");
const Popup = boxes.Popup;
const isModifierKey = boxes.isModifierKey;
const vtmod = @import("vt.zig");

const log = std.log.scoped(.console);

extern fn poll(fds: [*]evdev.PollFd, n: c_ulong, timeout: c_int) c_int;
extern fn clock_gettime(clock: c_int, ts: *Timespec) c_int;
extern fn inotify_init1(flags: c_int) c_int;
extern fn inotify_add_watch(fd: c_int, path: [*:0]const u8, mask: u32) c_int;
extern fn inotify_rm_watch(fd: c_int, wd: c_int) c_int;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;

// IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_DELETE: a settings file changing or going.
const in_file_changes: u32 = 0x8 | 0x40 | 0x80 | 0x200;
// IN_CREATE | IN_MOVED_TO: a directory appearing.
const in_appears: u32 = 0x100 | 0x80;
// IN_MASK_ADD: two watches of one directory must not replace each other's events.
const in_mask_add: u32 = 0x20000000;
const Timespec = extern struct { sec: c_long, nsec: c_long };

fn nowSeconds() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(1, &ts); // CLOCK_MONOTONIC
    return ts.sec;
}

/// `fmt` printed into `buf` as a null-terminated environment string, or null if it does not fit.
fn envLine(buf: []u8, comptime fmt: []const u8, args: anytype) ?[:0]const u8 {
    const text = std.fmt.bufPrint(buf, fmt ++ "\x00", args) catch return null;
    return text[0 .. text.len - 1 :0];
}

/// Wall-clock milliseconds since the epoch (what the bar's clock follows).
fn wallMs() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(0, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn nowMs() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(1, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

/// How long to wait before each further try at taking the display. Another
/// process, our own on another VT included, may still hold it for a moment.
const display_retry_ms = [_]i64{ 100, 200, 400, 800, 1600 };

/// A login that cannot be started, or ends this soon, has failed. After this
/// many failures in a row the VT goes to the fallback getty; between tries the
/// console waits, without blocking.
const quick_login_ms = 2000;
const max_login_failures = 5;
const login_retry_ms = 1000;

/// The longest a program may hold the screen for synchronized output. The
/// terminal has no clock, so ending a hold that is never released is the
/// console's job. Ghostty uses the same second.
const render_hold_ms = 1000;

/// While nothing has the terminal open, its master is always ready to read.
/// It is left out of `poll` this long, then looked at again: a running program
/// can open the terminal again.
const hangup_wait_ms = 100;

/// A main font must leave at least this many cells on the screen.
const min_cols = view.min_cols;
const min_rows = view.min_rows;

/// The terminal's PNG hook: programs such as icat send the file as it is. The picture is decoded in a
/// child process (see imgdecode.zig), so a damaged one cannot end the console.
fn decodePng(gpa: std.mem.Allocator, data: []const u8) vt.sys.DecodeError!vt.sys.Image {
    const began = nowMs();
    const img = imgdecode.decode(gpa, data) catch |e| {
        // Say why: the program only gets "invalid data".
        log.warn("picture of {d} bytes not accepted: {s} (after {d} ms)", .{ data.len, @errorName(e), nowMs() - began });
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            // Too soon after a slow one, too big, or not a picture: the program is told it is not accepted.
            else => error.InvalidData,
        };
    };
    return .{
        .width = std.math.cast(u32, img.width) orelse {
            img.deinit(gpa);
            return error.InvalidData;
        },
        .height = std.math.cast(u32, img.height) orelse {
            img.deinit(gpa);
            return error.InvalidData;
        },
        .data = img.rgba,
    };
}

extern "c" fn tcgetpgrp(fd: c_int) c_int;

/// Where a screenshot or a video goes. `configured` is the setting: a path, `~` or `~/...` (the
/// user's home), or empty (the directory `usual` in their home if there is one, else their home; with
/// nobody logged in, /var/tmp).
fn saveDir(buf: []u8, configured: []const u8, home: ?[]const u8, usual: []const u8) ?[]const u8 {
    if (configured.len == 0) {
        const h = home orelse return "/var/tmp";
        const wanted = std.fmt.bufPrint(buf, "{s}/{s}", .{ h, usual }) catch return null;
        return if (sys.exists(wanted)) wanted else wanted[0..h.len];
    }
    if (configured[0] == '~') {
        const h = home orelse return "/var/tmp";
        return std.fmt.bufPrint(buf, "{s}{s}", .{ h, configured[1..] }) catch null;
    }
    return configured;
}

/// How long a few words about recording stay on the screen.
const notice_ms = 3000;

/// How long a command has to go at logout before it is killed.
const command_grace_ms = 3000;
/// How long after output what is running is looked up, for the status bar.
const title_check_ms = 250;
/// The shortest time between two screenshots.
const screenshot_gap_ms = 1000;

/// A user's settings file is read up to this size.
const user_config_max = 64 * 1024;
/// How long a frame waits for `background-image`. One that is ready by then is there from the
/// start; a slower one (a disk still being mounted) comes when it comes.
const wallpaper_wait_ms = 200;
/// How long the console waits for a screen to say it has stopped drawing on a monitor it is taking back,
/// on the way to a VT switch. A screen that is slower has the lease revoked under it.
const hide_wait_ms = 300;
/// How long a modprobe of the webcam module may run before it is given up on.
const modprobe_limit_ms = 5000;
/// How long after the login prints something to look at who it belongs to.
const session_check_ms = 300;
/// How long the next key is read for the settings menu before it counts as usual again.
const capture_ms = 15_000;

/// The most pictures drawn in one frame.
const max_images = 64;
const MouseCell = std.meta.Child(std.meta.Child(@FieldType(vt.input.MouseEncodeOptions, "last_cell")));
/// The most files `fallback-fonts` may name.
const max_fallback_fonts = 8;
/// The largest font file read, packed or unpacked.
const font_file_max = 32 << 20;

const helpHint = view.helpHint;

/// The most a program may put in the paste buffer.
const max_osc52_bytes = 1 << 20;

const login_paths = [_][:0]const u8{ "/bin/login", "/usr/bin/login", "/sbin/login", "/usr/sbin/login" };

pub const Options = struct {
    vt: u32,
    /// Started by the console on the VT for another monitor (screens.zig).
    screen: bool = false,
};

pub fn run(allocator: std.mem.Allocator, opts: Options) u8 {
    sys.dropGroups();
    var c: Console = .{ .allocator = allocator, .vt_num = opts.vt };
    if (!opts.screen) return c.main();
    c.link = screens.link();
    return c.screenMain();
}

const Damage = struct {
    full: bool = true,
    rows: std.ArrayList(bool) = .empty,
    /// Only the status bar changed (the clock): it is drawn on every frame, so no cell needs drawing again.
    bar: bool = false,
};

const FontSet = struct {
    /// Owned file data for fonts read from disk (the built-in ones borrow).
    data: std.ArrayList([]u8) = .empty,
    fonts: std.ArrayList(*psf.Font) = .empty,
    ptrs: std.ArrayList(*const psf.Font) = .empty,
    faces: std.ArrayList(*ttf.Face) = .empty,

    fn deinit(self: *FontSet, a: std.mem.Allocator) void {
        for (self.fonts.items) |f| {
            f.deinit(a);
            a.destroy(f);
        }
        for (self.faces.items) |f| {
            f.deinit();
            a.destroy(f);
        }
        self.faces.deinit(a);
        for (self.data.items) |d| a.free(d);
        self.data.deinit(a);
        self.fonts.deinit(a);
        self.ptrs.deinit(a);
    }

    fn add(self: *FontSet, a: std.mem.Allocator, bytes: []const u8, owned: ?[]u8) !void {
        const f = try a.create(psf.Font);
        errdefer a.destroy(f);
        f.* = try psf.Font.parse(a, bytes);
        errdefer f.deinit(a);
        try self.fonts.append(a, f);
        errdefer _ = self.fonts.pop();
        try self.ptrs.append(a, f);
        errdefer _ = self.ptrs.pop();
        if (owned) |o| try self.data.append(a, o);
    }

    /// A TrueType file: a face `cell_h` pixels tall. The file data is kept
    /// by the font set.
    fn addTrueType(self: *FontSet, a: std.mem.Allocator, bytes: []u8, cell_h: u32) bool {
        const f = a.create(ttf.Face) catch return false;
        f.* = ttf.Face.init(a, bytes, cell_h) catch {
            a.destroy(f);
            return false;
        };
        self.faces.append(a, f) catch {
            f.deinit();
            a.destroy(f);
            return false;
        };
        self.data.append(a, bytes) catch {
            _ = self.faces.pop();
            f.deinit();
            a.destroy(f);
            return false;
        };
        return true;
    }

    /// A PSF or TrueType font file. TrueType gets `cell_h` pixels of height.
    fn addFile(self: *FontSet, a: std.mem.Allocator, path: []const u8, cell_h: u32) bool {
        // The path is the administrator's, and may be on a drive that hangs: read it in a child.
        const bytes = sys.readFontFileGuarded(a, path, font_file_max) catch |e| {
            log.warn("font {s}: cannot read ({s}); using another", .{ path, @errorName(e) });
            return false;
        };
        return self.addBytes(a, path, bytes, cell_h);
    }

    /// Takes over `bytes`, a font file read from `path`.
    fn addBytes(self: *FontSet, a: std.mem.Allocator, path: []const u8, bytes: []u8, cell_h: u32) bool {
        if (ttf.looksLikeTrueType(bytes)) {
            if (self.addTrueType(a, bytes, cell_h)) return true;
            log.warn("font {s}: not a usable TrueType font (CFF outlines and damaged files are refused); using another", .{path});
            a.free(bytes);
            return false;
        }
        self.add(a, bytes, bytes) catch |e| {
            log.warn("font {s}: not a PSF or TrueType font ({s}); using another", .{ path, @errorName(e) });
            a.free(bytes);
            return false;
        };
        log.debug("font {s}: loaded as PSF", .{path});
        return true;
    }

    fn addBuiltin(self: *FontSet, a: std.mem.Allocator, height: u32) !void {
        try self.add(a, psf.builtin_data[psf.builtinIndexFor(height)].data, null);
    }
};

/// The drop-down terminal: a second terminal and login. It holds these fields of `Console`, and
/// `swapDrop` exchanges them with the console's own, so that everything that types at, scrolls,
/// selects in or paints "the terminal" does the same for this one. While it is swapped in,
/// `in_drop` says so; the console's own terminal is here meanwhile.
const Pane = struct {
    term: vt.Terminal = undefined,
    stream: vt.TerminalStream = undefined,
    state: vt.RenderState = .empty,
    pty: Pty = .{ .master = -1, .pid = 0 },
    pty_resume_at: ?i64 = null,
    outbox: termcore.pty.Outbox = .{},
    login_running: bool = false,
    rows: u16 = 1,
    cols: u16 = 2,
    sel: select.Selector = .{},
    selecting: bool = false,
    sb_dragging: bool = false,
    held_button: vt.input.MouseButton = .left,
    mouse_cell: MouseCell = null,
    output_held: bool = false,
    last_cursor: ?render.Cursor = null,
    image_gen: u64 = 0,
    images_shown: bool = false,
    hold_until: ?i64 = null,
    title_check_at: ?i64 = null,
    title_pgrp: c_int = 0,
    session_known: bool = true,
    session_check_at: ?i64 = null,
};

pub const Console = struct {
    allocator: std.mem.Allocator,
    vt_num: u32,

    // settings
    etc: ?*anyopaque = null,
    etc_doc: @import("tomlcfg.zig").Document = undefined,
    defs_doc: @import("tomlcfg.zig").Document = undefined,
    docs_loaded: bool = false,
    /// The logged-in user's own settings, and who that is: the real user id of the login's process
    /// once it is not root's. Null at the login prompt.
    user_doc: @import("tomlcfg.zig").Document = undefined,
    user_loaded: bool = false,
    /// Whose settings `user_doc` holds; a reload keeps them when the file cannot be read or parsed.
    user_doc_uid: ?u32 = null,
    session_uid: ?u32 = null,
    session_gid: u32 = 65534,
    recorder: record.Recorder = .{},
    camera: webcam.Camera = .{},
    camera_frame_at: i64 = 0,
    camera_changed: bool = false,
    /// Earlier recordings whose ffmpeg is still finishing.
    endings: [4]record.Ending = @splat(.{}),
    /// When commands told to go at logout are killed if still there.
    commands_kill_at: ?i64 = null,
    record_began: i64 = 0,
    record_frame_at: i64 = 0,
    /// The screen changed since the last frame recorded.
    record_changed: bool = false,
    ffmpeg: ?[:0]const u8 = null,
    running: commands.Set = .{},
    popup: ?Popup = null,
    /// A few words about recording at the top right, until `notice_until`.
    notice: []const u8 = "",
    notice_until: ?i64 = null,
    /// Who logged in has been seen (it may be root, with no settings of its own): nobody who comes
    /// along later in the session, through `su` for one, changes it.
    session_known: bool = false,
    /// When to look at who the login's process belongs to: after it has printed something.
    session_check_at: ?i64 = null,
    settings: config.Settings = undefined,
    conf_watch: c_int = -1,
    /// The watch is on the parent: the settings directory does not exist yet.
    conf_watch_parent: bool = false,
    conf_wd: c_int = -1,
    /// Watches for the session's user, removed when they leave: their directory (or the nearest
    /// one there is), and where a linked `config.toml` really is.
    user_wds: [3]c_int = @splat(-1),
    user_link_name: [256]u8 = undefined,
    user_link_len: usize = 0,

    // kernel interfaces
    vtdev: vtmod.Vt = undefined,
    sig_fd: c_int = -1,
    dev: ?drm.Device = null,
    out: drm.Screens = undefined,
    bufs: [2]?drm.Buffer = .{ null, null },
    /// The buffer to draw into next; the other one is on screen.
    back: u1 = 1,
    /// Frames drawn since `frames_since_ms`, logged (at debug) about once a second while any are drawn.
    frames_drawn: u32 = 0,
    frames_since_ms: i64 = 0,
    flip_pending: bool = false,
    /// The screens yet to report the flip.
    flips_waiting: u32 = 0,
    /// For a screen of another monitor, its socket to the console on the VT; -1 for that console.
    link: i32 = -1,
    /// The screens started for the other monitors, and those monitors.
    followers: [drm.max_screens - 1]screens.Follower = @splat(.{}),
    extra: [drm.max_screens - 1]drm.Output = undefined,
    extra_len: usize = 0,
    /// Where the keyboard is: 0 here, else the follower before that number.
    focus: usize = 0,
    /// Our monitor is lent to a screen that has none of its own.
    lent: bool = false,
    /// This screen has the keyboard.
    focused: bool = true,
    /// The key that moved the keyboard, until it is let go.
    switch_code: ?u16 = null,
    /// A screen's: the modifiers held, as of the last mouse event.
    sent_mods: struct { shift: bool = false, ctrl: bool = false, alt: bool = false } = .{},
    /// How far the mouse has been pushed past the side of the screen.
    push: i32 = 0,
    hotplug_fd: i32 = -1,
    hotplug_at: ?i64 = null,
    /// When to start again a screen that died.
    screens_at: ?i64 = null,
    /// `modprobe v4l2loopback` that `openCamera` started, and when it is given up on.
    modprobe_pid: i32 = 0,
    modprobe_until: i64 = 0,
    modprobe_check_at: ?i64 = null,
    /// The administrator's keys, which are the ones that move the keyboard.
    seat_binds: @import("binds.zig").Table = .{ .lists = @splat(.{}) },
    /// The screen being typed at ended: nothing is typed anywhere until the user says where.
    parked: bool = false,
    /// This console's own monitor, so that unplugging another does not move anyone.
    home_port: u32 = 0,
    /// Mouse buttons down, as bits: a drag does not cross to another screen.
    buttons_down: u8 = 0,
    activity_sent_ms: i64 = 0,
    /// Until when the next key is named to the program, and the key that was, until it is let go.
    capture_until: ?i64 = null,
    captured_code: ?u16 = null,
    /// The number of the last flip queued, and when to try again after one was refused.
    flip_number: u64 = 0,
    flip_retry_at: ?i64 = null,
    flip_refusals: u32 = 0,
    damage: [2]Damage = .{ .{}, .{} },
    have_display: bool = false,
    /// The VT is shown and the keyboard read, but taking the display failed:
    /// how often, and when to try again.
    display_failures: u32 = 0,
    display_retry_at: ?i64 = null,
    /// Hand the VT to the fallback getty once everything is released.
    use_fallback: bool = false,
    /// The keyboard is open: whenever this VT is shown, display or not.
    have_input: bool = false,
    input: evdev.Input = undefined,
    keymap: kbd.Keymap = undefined,
    decoder: kbd.Decoder = undefined,

    // text
    fonts: FontSet = .{},
    renderer: render.Renderer = undefined,
    cols: u16 = 80,
    rows: u16 = 24,
    origin_x: u32 = 0,
    origin_y: u32 = 0,
    /// Pixel row of the status bar, when there is one: it is outside the `rows` of the terminal.
    bar_y: ?u32 = null,
    /// The wall-clock minute (or second, with clock-seconds) the bar was last redrawn for.
    bar_minute: i64 = -1,
    /// The lowest battery level already warned of.
    battery_warned: u8 = 0,
    /// The graphical program on a VT of its own: its `su`, and the VT.
    app_pid: i32 = -1,
    app_vt: u32 = 0,
    /// The scroll bar was drawn the last time; when this changes the rows under it are redrawn.
    sb_visible: bool = false,
    /// The left button is held on the scroll bar: the pointer drags the viewport.
    sb_dragging: bool = false,
    /// Which TERM's key codes the login expects.
    key_profile: keycompat.Profile = .xterm,
    scheme: termcore.schemes.Scheme = undefined,

    // terminal
    tiny_io: vt.TinyIo = .init,
    term: vt.Terminal = undefined,
    stream: vt.TerminalStream = undefined,
    /// What `{title}` shows.
    title_buf: [192]u8 = undefined,
    title_len: usize = 0,
    /// The process group that was in front when the terminal's title was set: the title is its own.
    title_pgrp: c_int = 0,
    title_check_at: ?i64 = null,
    state: vt.RenderState = .empty,
    /// While set, the program has asked for the screen to stay as it is.
    hold_until: ?i64 = null,
    pty: Pty = .{ .master = -1, .pid = 0 },
    pty_resume_at: ?i64 = null,
    /// Input the program has not taken yet.
    outbox: termcore.pty.Outbox = .{},
    login_running: bool = false,
    /// The drop-down terminal, from its first showing until it or the session ends.
    drop: ?Pane = null,
    drop_shown: bool = false,
    in_drop: bool = false,
    /// Asked for while a key was being handled, done once that is over.
    drop_toggle: bool = false,
    drop_ended: bool = false,
    /// The key-help box (Shift+F1) is on screen.
    help_open: bool = false,
    /// Pictures were drawn last time, so the rows under them must be drawn again when they go.
    images_shown: bool = false,
    /// The picture behind the text, and what it was made from (see `updateBackdrop`).
    backdrop: view.Backdrop = .{},
    backdrop_made: u64 = 0,
    /// The pointer was over a margin, which only a full redraw repaints.
    pointer_in_margin: bool = false,
    image_gen: u64 = 0,
    /// The file the last screenshot went to.
    last_shot: [std.fs.max_path_bytes]u8 = undefined,
    last_shot_at: i64 = 0,
    last_shot_len: usize = 0,
    /// The screen is black for want of input (blank-timeout, or Shift+F2).
    blanked: bool = false,
    /// The monitors have been told to sleep (blank-power-off).
    powered_off: bool = false,
    /// A monitor came or went while they slept: looked at on waking.
    hotplug_missed: bool = false,
    /// Makes `background-image` ready, out of the loop's way.
    wallpaper: wallpaper.Loader = .{},
    /// The logged-in user's clipboard, shared with their other consoles.
    shared: clipboard.Clipboard = .{},
    wallpaper_began: i64 = 0,
    wallpaper_wait: i64 = wallpaper_wait_ms,
    /// Scroll Lock: the program's output is left unread, so it waits, until pressed again or
    /// something is typed.
    output_held: bool = false,
    /// What the reboot key does; tests put their own here.
    boot_key: *const fn (*Console) void = ctrlAltDel,
    last_input_ms: i64 = 0,
    /// A visual bell frame is on screen until then.
    bell_until: ?i64 = null,
    last_cursor: ?render.Cursor = null,
    /// Where the pointer was when its rows were last marked (null: not shown).
    pointer_marked: ?[2]i64 = null,
    cursor_on: bool = true,
    next_blink: i64 = 0,

    // pointer and selection
    pointer_visible: bool = false,
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    pointer_shown_rows: ?[2]u32 = null,
    selecting: bool = false,
    /// The button a program was last told is down, for its drag reports.
    /// The cell of the last mouse report, so that movement inside it says nothing.
    mouse_cell: MouseCell = null,
    held_button: vt.input.MouseButton = .left,
    /// The selection and keyboard copy mode.
    sel: select.Selector = .{},
    primary: std.ArrayList(u8) = .empty,

    /// The fonts changed while this VT was in the background.
    layout_stale: bool = false,
    /// When the running login was started, in ms; 0 before the first.
    login_started_at: i64 = 0,
    login_failures: u32 = 0,
    login_retry_at: ?i64 = null,
    /// The loop ended because something went wrong.
    failed: bool = false,
    quit: bool = false,

    // ---- start-up ----------------------------------------------------------------

    fn main(self: *Console) u8 {
        const a = self.allocator;
        sys.log_vt = self.vt_num;
        sys.openLogFile(fallback.state_dir, self.vt_num);
        self.vtdev = vtmod.Vt.open(self.vt_num) orelse {
            log.err("cannot open /dev/tty{d}: errno {d}", .{ self.vt_num, sys.errno() });
            return 1;
        };
        // A crash cannot restore the VT, so every start does (SPEC.md 5.11).
        self.vtdev.restoreText();

        // The start is counted before anything else is done, so that a crash while reading the
        // settings still ends at the getty. Fixed memory: this must not depend on the heap.
        var early_buf: [4096]u8 = undefined;
        var early: std.heap.FixedBufferAllocator = .init(&early_buf);
        const early_mem = early.allocator();
        var history = fallback.load(early_mem, self.vt_num);
        const use_getty = history.start(fallback.bootSeconds());
        // The configured fallback command is in the settings, unless reading them is what crashes.
        if (use_getty and history.reading_settings) {
            log.err("reading the settings crashed; using the plain getty until `dkconsole recovery reset` or reboot", .{});
            fallback.save(early_mem, self.vt_num, history) catch {};
            fallback.execFallback(early_mem, config.find("fallback").?.default, &self.vtdev);
            return 1;
        }
        history.reading_settings = true;
        fallback.save(early_mem, self.vt_num, history) catch |err| log.warn("cannot record this start: {s}", .{@errorName(err)});
        self.loadSettings();
        history.reading_settings = false;
        var uts: issue.Uts = .{};
        const sysinfo = uts.system("");
        log.info("dkconsole {s} on {s} {s} {s}", .{ build_options.version, sysinfo.sysname, sysinfo.release, sysinfo.machine });
        log.info("starting on tty{d}: {d} failure(s) on record, euid {d}", .{ self.vt_num, history.count, std.c.geteuid() });
        self.saveHistory(history);
        if (use_getty) {
            log.err("too many recent crashes; using the plain getty until `dkconsole recovery reset` or reboot: {s}", .{self.settings.fallback});
            fallback.execFallback(a, self.settings.fallback, &self.vtdev);
            return 1;
        }

        self.sig_fd = vtmod.installSignals() orelse blk: {
            log.err("cannot set up signal handling; VT switching and shutdown will not work", .{});
            break :blk -1;
        };

        if (!self.openDisplay()) {
            log.err("no usable display (see the drm lines above); using the plain getty: {s}", .{self.settings.fallback});
            self.recordEnd(true);
            fallback.execFallback(a, self.settings.fallback, &self.vtdev);
            return 1;
        }

        self.input = evdev.Input.init(a);
        self.keymap = kbd.Keymap.init(a);
        self.decoder = kbd.Decoder.init(&self.keymap);
        // The lock keys start as the kernel has them; after that they are
        // ours, and survive VT switches and new keymaps.
        self.decoder.readLocks(self.vtdev.fd);

        self.setupTerminal() catch |e| {
            log.err("terminal setup failed ({s}); using the plain getty: {s}", .{ @errorName(e), self.settings.fallback });
            self.recordEnd(true);
            self.closeDisplay();
            fallback.execFallback(a, self.settings.fallback, &self.vtdev);
            return 1;
        };
        self.startLogin();
        self.ffmpeg = record.find();

        if (!self.vtdev.take()) log.err("could not take the VT; running anyway", .{});
        if (self.vtdev.isActive()) {
            self.acquire();
        } else if (self.dev) |*d| {
            // Another VT is on screen. Opening the card made us its master if
            // nobody else was, and a compositor over there must be able to take
            // it, so let go until this VT is shown.
            d.dropMaster();
        }

        self.watchConfig();
        self.hotplug_fd = screens.watchHotplug();
        if (self.hotplug_fd < 0) log.warn("a monitor plugged in will only be seen on the next switch to this VT", .{});
        log.info("running: {d}x{d} cells, login {s}", .{ self.cols, self.rows, if (self.login_running) "started" else "NOT running" });
        self.loop();
        log.info("stopping", .{});
        self.shutdown();
        self.recordEnd(self.failed or self.use_fallback);
        if (self.use_fallback) {
            log.err("using the plain getty: {s}", .{self.settings.fallback});
            fallback.execFallback(a, self.settings.fallback, &self.vtdev);
            return 1;
        }
        self.vtdev.close();
        return 0;
    }

    /// A console for one of the other monitors. It has a terminal and login of its own; the VT,
    /// the keyboard and the choice of monitor are the other console's.
    fn screenMain(self: *Console) u8 {
        const a = self.allocator;
        sys.log_vt = self.vt_num;
        sys.joinLogFile(fallback.state_dir, self.vt_num);
        self.vtdev = .{ .fd = -1, .num = self.vt_num };
        self.focused = false;
        self.loadSettings();
        self.sig_fd = vtmod.installSignals() orelse return 1;
        self.input = evdev.Input.init(a);
        self.keymap = kbd.Keymap.init(a);
        self.decoder = kbd.Decoder.init(&self.keymap);

        // Nothing can be laid out before there is a monitor.
        const lent_fd = while (true) {
            if (!screens.wait(self.link, -1)) return 1;
            switch (screens.receive(self.link)) {
                .closed => return 0,
                .nothing => {},
                .message => |m| switch (m.message) {
                    .show => if (m.fd) |fd| break fd,
                    .focus => |f| self.focused = f.on,
                    // The monitor asked back before it was ever used.
                    .hide => _ = screens.send(self.link, .hidden, null),
                    else => {},
                },
            }
        };
        self.dev = .{ .fd = lent_fd };
        self.dev.?.want = self.settings.mode;
        self.out = self.dev.?.probe(a) catch |e| {
            log.err("screen: no display in what was lent: {s}", .{@errorName(e)});
            return 1;
        };
        self.buildLayout() catch return 1;
        self.setupTerminal() catch return 1;
        self.startLogin();
        self.ffmpeg = record.find();
        self.last_input_ms = nowMs();
        self.takeDisplay();
        self.watchConfig();
        self.loop();
        self.shutdown();
        return @intFromBool(self.failed or self.use_fallback);
    }

    /// Notes how this start ended. Only unclean ends count against the VT.
    fn recordEnd(self: *Console, failure: bool) void {
        // Read again: `recovery reset` may have run meanwhile.
        var history = fallback.load(self.allocator, self.vt_num);
        if (failure) history.fail(fallback.bootSeconds()) else history.stop();
        self.saveHistory(history);
    }

    fn saveHistory(self: *Console, history: fallback.State) void {
        fallback.save(self.allocator, self.vt_num, history) catch |e|
            log.warn("cannot write the crash record ({s}): repeated crashes will not be noticed", .{@errorName(e)});
    }

    fn shutdown(self: *Console) void {
        self.stopRecording("recording saved");
        self.stopWebcam("webcam off");
        self.endCommands();
        self.wallpaper.cancel();
        self.closeDrop();
        self.shared.leave();
        if (self.running.leaving()) {
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 500_000_000 }, null);
            self.running.killEnded();
        }
        self.stopScreens();
        self.releaseDisplayResources();
        self.input.deinit();
        self.keymap.deinit();
        if (self.dev) |*d| d.close();
        // Back to a text console for whoever comes next, and first: ending the
        // login can take a while, and nothing may hold the VT meanwhile.
        if (self.link < 0) self.vtdev.restoreText();
        self.pty.deinit();
        self.outbox.deinit(self.allocator);
    }

    fn loadSettings(self: *Console) void {
        self.reloadDoc(&self.etc_doc, configtool.etcPath());
        var dbuf: [std.fs.max_path_bytes]u8 = undefined;
        self.reloadDoc(&self.defs_doc, configtool.defaultsPath(&dbuf));
        self.docs_loaded = true;
        // `user-settings = false` (the administrator's, so read without the user's file) keeps every
        // file of a user's unread: their settings, their colour schemes, and what those name.
        const users_on = config.Settings.resolve(.{ .etc = &self.etc_doc, .defaults = &self.defs_doc }, self.vt_num).user_settings;
        if (users_on) self.reloadUserDoc();
        self.settings = config.Settings.resolve(.{ .user = if (users_on and self.session_uid != null) &self.user_doc else null, .etc = &self.etc_doc, .defaults = &self.defs_doc }, self.vt_num);
        self.keepSeatSettings();
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const owner = if (users_on) self.schemeOwner(&home_buf) else null;
        // `minimal`: until someone has logged in, no file the administrator named is parsed by this
        // root process (the issue file stays: it is text). Logging in reads them as usual.
        const bare = self.settings.minimal and !self.session_known;
        if (bare) {
            withoutFiles(&self.settings);
            log.debug("minimal: until a login, only the built-in font and schemes are used and no picture is shown", .{});
        }
        const scheme_dirs: []const []const u8 = if (bare) &.{} else &termcore.schemefiles.system_dirs;
        self.scheme = userscheme.resolve(self.allocator, self.settings.color_scheme, owner, scheme_dirs);
        if (!bare and !userscheme.known(self.allocator, self.settings.color_scheme, owner, scheme_dirs))
            log.warn("color-scheme {s}: not built in and no such file; using {s}", .{ self.settings.color_scheme, termcore.schemes.default_scheme });
        self.watchSchemes(owner);
        config.applyColors(&self.scheme, self.settings);
        sys.log_level = sys.parseLevel(self.settings.log_level);
        self.warnInvalidSettings();
        log.info("settings: font='{s}' size={d} scale={d} color-scheme={s} scrollback={d} log-level={s} mode='{s}' display='{s}' issue-file='{s}' login-program='{s}'", .{
            self.settings.font,          self.settings.font_size,        self.settings.scale,
            self.settings.color_scheme,  self.settings.scrollback_lines, self.settings.log_level,
            self.settings.mode_text,     self.settings.display,          self.settings.issue_file,
            self.settings.login_program,
        });
    }

    /// With separate screens, two people may be at one keyboard and one graphics card: what moves the
    /// keyboard and shares out the monitors is not for either of them to set.
    fn keepSeatSettings(self: *Console) void {
        const admin = config.Settings.resolve(.{ .user = null, .etc = &self.etc_doc, .defaults = &self.defs_doc }, self.vt_num);
        self.seat_binds = admin.binds;
        if (!self.settings.separate_screens) return;
        self.settings.display = admin.display;
        self.settings.mode = admin.mode;
        self.settings.mode_text = admin.mode_text;
        self.settings.mouse = admin.mouse;
    }

    /// `minimal` before a login: the settings that would make the console parse a file, undone.
    fn withoutFiles(s: *config.Settings) void {
        s.font = "";
        s.fallback_fonts = "";
        s.background_image = "";
    }

    /// Watches the directories colour schemes are read from, so that a changed file applies at once.
    /// A directory that is not there is not watched: a scheme made after that is seen at the next
    /// settings change. The user's directory is dropped with the rest of the user's watches.
    fn watchSchemes(self: *Console, owner: ?userscheme.Owner) void {
        if (self.conf_watch < 0) return;
        for (termcore.schemefiles.system_dirs) |d| _ = self.watchDir(d);
        const o = owner orelse return;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const dir = termcore.schemefiles.userDir(&b, o.home, null) orelse return;
        // Watching walks the path as root, and the user chose it: ask first, with their rights and a
        // deadline, so that a directory that never answers (a hung mount) is not walked here.
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const probe = std.fmt.bufPrint(&pb, "{s}/.watch-probe", .{dir}) catch return;
        if (sys.readFileAs(self.allocator, o.uid, o.gid, probe, 1)) |bytes| {
            self.allocator.free(bytes);
        } else |e| if (e != error.NotFound) return;
        const wd = self.watchDir(dir);
        if (wd >= 0) self.user_wds[2] = wd;
    }

    fn watchDir(self: *Console, path: []const u8) c_int {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const z = sys.pathZ(&b, path) orelse return -1;
        return inotify_add_watch(self.conf_watch, z.ptr, in_file_changes | in_mask_add);
    }

    /// The logged-in user, whose scheme files come first; null before a login and for root, whose
    /// own files are the system's. `home` holds the path the owner points at.
    fn schemeOwner(self: *Console, home: *[std.fs.max_path_bytes]u8) ?userscheme.Owner {
        const uid = self.session_uid orelse return null;
        if (uid == 0) return null; // root's own files are the system's: nothing in /root shadows them
        const pw = std.c.getpwuid(uid) orelse return null;
        const dir = std.mem.span(pw.dir orelse return null);
        if (dir.len > home.len) return null;
        @memcpy(home[0..dir.len], dir);
        return .{ .uid = uid, .gid = pw.gid, .home = home[0..dir.len] };
    }

    /// Reads the logged-in user's own settings, if there is a user: `~/.config/dkconsole/config.toml`,
    /// opened with that user's rights (see `sys.readFileAs`).
    fn reloadUserDoc(self: *Console) void {
        // Someone else's settings (or nobody's) go; the same user's stay if their file is now broken.
        if (!self.user_loaded or self.user_doc_uid != self.session_uid) {
            if (self.user_loaded) self.user_doc.deinit();
            self.user_doc = @import("tomlcfg.zig").Document.init(self.allocator);
            self.user_loaded = true;
            self.user_doc_uid = self.session_uid;
        }
        const uid = self.session_uid orelse return;
        const pw = std.c.getpwuid(uid) orelse return;
        const home = std.mem.span(pw.dir orelse return);
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "{s}/.config/dkconsole/config.toml", .{home}) catch return;
        // Watching walks the path as root: not one that has just failed to answer.
        if (self.loadUserDocFrom(path, uid, pw.gid)) self.watchUserFile(path);
    }

    fn loadUserDocFrom(self: *Console, path: []const u8, uid: u32, gid: u32) bool {
        const text = sys.readFileAs(self.allocator, uid, gid, path, user_config_max) catch |e| {
            if (e == error.NotFound) {
                // The file is gone: so are the settings in it.
                self.user_doc.deinit();
                self.user_doc = @import("tomlcfg.zig").Document.init(self.allocator);
            } else log.warn("{s}: cannot read it ({s}); the user's settings stay as they were", .{ path, @errorName(e) });
            return e != error.Failed;
        };
        defer self.allocator.free(text);
        const doc = @import("tomlcfg.zig").Document.parse(self.allocator, text) catch {
            log.warn("{s}: not valid TOML; the user's settings stay as they were", .{path});
            return true;
        };
        self.user_doc.deinit();
        self.user_doc = doc;
        return true;
    }

    /// Reload when the user's file changes: watch its directory, or the nearest one there is while
    /// that is missing, and where a link leads.
    fn watchUserFile(self: *Console, path: []const u8) void {
        if (self.conf_watch < 0) return;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        var dir = parentDir(path);
        var mask = in_file_changes;
        for (0..3) |_| {
            const z = sys.pathZ(&b, dir) orelse break;
            const wd = inotify_add_watch(self.conf_watch, z.ptr, mask | in_mask_add);
            if (wd >= 0) {
                self.replaceUserWatch(0, wd);
                break;
            }
            dir = parentDir(dir);
            mask = in_appears;
        }
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const z = sys.pathZ(&pb, path) orelse return;
        var target: [std.fs.max_path_bytes]u8 = undefined;
        const n = readlink(z.ptr, &target, target.len);
        if (n <= 0) return;
        const to = target[0..@intCast(n)];
        var jb: [std.fs.max_path_bytes]u8 = undefined;
        const full = if (to[0] == '/') to else std.fmt.bufPrint(&jb, "{s}/{s}", .{ parentDir(path), to }) catch return;
        const name = std.fs.path.basename(full);
        if (name.len > self.user_link_name.len) return;
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const dz = sys.pathZ(&db, parentDir(full)) orelse return;
        self.replaceUserWatch(1, inotify_add_watch(self.conf_watch, dz.ptr, in_file_changes | in_mask_add));
        @memcpy(self.user_link_name[0..name.len], name);
        self.user_link_len = name.len;
    }

    /// Takes `wd` as user watch `i`, and drops the one it replaces unless something else uses it.
    fn replaceUserWatch(self: *Console, i: usize, wd: c_int) void {
        const old = self.user_wds[i];
        self.user_wds[i] = wd;
        if (old < 0 or old == self.conf_wd or old == self.user_wds[0] or old == self.user_wds[1]) return;
        _ = inotify_rm_watch(self.conf_watch, old);
    }

    fn unwatchUser(self: *Console) void {
        for (&self.user_wds) |*wd| {
            if (wd.* >= 0 and wd.* != self.conf_wd) _ = inotify_rm_watch(self.conf_watch, wd.*);
            wd.* = -1;
        }
        self.user_link_len = 0;
    }

    /// Takes the watch events and says whether any is about a settings file or its directory. A
    /// watched directory can be anything a user links to, and busy.
    fn settingsFilesChanged(self: *Console) bool {
        var buf: [4096]u8 align(4) = undefined;
        var changed = false;
        const etc = configtool.etcPath();
        const names = [_][]const u8{ std.fs.path.basename(etc), std.fs.path.basename(parentDir(etc)), "config.toml", "dkconsole", ".config" };
        // The file of the colour scheme in use, in whichever scheme directory it changes.
        var scheme_buf: [64]u8 = undefined;
        const scheme_file = std.fmt.bufPrint(&scheme_buf, "{s}.toml", .{self.settings.color_scheme}) catch "";
        while (true) {
            const n = sys.read(self.conf_watch, &buf, buf.len);
            if (n <= 0) return changed;
            var at: usize = 0;
            while (at + 16 <= @as(usize, @intCast(n))) {
                const mask = std.mem.readInt(u32, buf[at + 4 ..][0..4], .little);
                const len = std.mem.readInt(u32, buf[at + 12 ..][0..4], .little);
                const name = std.mem.sliceTo(buf[at + 16 ..][0..len], 0);
                at += 16 + len;
                if (mask & 0x4000 != 0) changed = true; // IN_Q_OVERFLOW: events were lost
                // IN_IGNORED: the system's settings directory was removed, and its watch with it.
                if (mask & 0x8000 != 0 and std.mem.readInt(i32, buf[at - 16 - len ..][0..4], .little) == self.conf_wd) {
                    self.addConfigWatch(etc);
                    changed = true;
                }
                for (names) |wanted| if (std.mem.eql(u8, name, wanted)) {
                    changed = true;
                };
                if (self.user_link_len > 0 and std.mem.eql(u8, name, self.user_link_name[0..self.user_link_len])) changed = true;
                if (scheme_file.len > 0 and std.mem.eql(u8, name, scheme_file)) changed = true;
            }
        }
    }

    /// Who logged in, or null while nobody has. login(1) stays root and runs the shell in a child; a
    /// login that runs the shell in its own place (busybox) becomes the user, or for root a shell.
    fn loginUser(login_uid: ?u32, login_is_shell: bool, child_uid: ?u32) ?u32 {
        const own = login_uid orelse return null;
        if (own != 0) return own;
        return if (login_is_shell) 0 else child_uid;
    }

    /// The login's process becomes the user's once the login succeeds: apply that user's settings, and
    /// take them off again at logout.
    fn sessionCheck(self: *Console, now: i64, dirty: *bool) void {
        const at = self.session_check_at orelse return;
        if (now < at) return;
        self.session_check_at = null;
        if (!self.login_running or self.pty.pid <= 0) return;
        const uid = loginUser(
            sys.processUid(self.allocator, self.pty.pid),
            sys.isLoginShell(self.allocator, self.pty.pid),
            sys.shellChildUid(self.allocator, self.pty.pid),
        ) orelse return;
        self.session_known = true;
        self.session_uid = uid;
        self.session_gid = if (std.c.getpwuid(uid)) |pw| pw.gid else 65534;
        log.info("session of user {d} began; reading their settings", .{uid});
        self.reloadConfig(dirty);
        if (self.settings.webcam_autostart and self.link < 0 and !self.camera.active()) self.startWebcam();
    }

    /// Reads `path` into `doc`. A file that cannot be used changes nothing: the
    /// console keeps the settings it had (at start-up, none).
    fn reloadDoc(self: *Console, doc: *@import("tomlcfg.zig").Document, path: []const u8) void {
        var problem: configtool.Problem = .{};
        if (configtool.loadDoc(self.allocator, path, &problem)) |fresh| {
            if (self.docs_loaded) doc.deinit();
            doc.* = fresh;
        } else |_| {
            log.warn("{s}: {s}; {s}", .{ path, problem.text(), if (self.docs_loaded) "keeping the settings in use" else "ignoring the file" });
            if (!self.docs_loaded) doc.* = .init(self.allocator);
        }
    }

    /// A value that fails its check is skipped (a typo must never break the
    /// console), so say which one and why, where the administrator will see it.
    fn warnInvalidSettings(self: *Console) void {
        var gbuf: [24]u8 = undefined;
        const vt_group = std.fmt.bufPrint(&gbuf, "vt:{d}", .{self.vt_num}) catch "";
        for ([_][]const u8{ config.group, vt_group }) |g| {
            for (&config.keys) |*k| {
                for ([_]?[]const u8{ k.name, k.alias }) |spelling| {
                    const name = spelling orelse continue;
                    const v = self.etc_doc.get(g, name) orelse {
                        if (self.etc_doc.has(g, name)) log.warn("{s}: [{s}] {s} is ignored: it must be text, a number or true or false", .{ configtool.etcPath(), g, name });
                        continue;
                    };
                    if (config.check(k, v)) |why| log.warn("{s}: [{s}] {s}={s} is ignored: {s}", .{ configtool.etcPath(), g, name, v, why });
                }
            }
            for (config.unused_shared_keys) |name| {
                const v = self.etc_doc.get(g, name) orelse continue;
                if (v.len > 0) log.warn("{s}: [{s}] {s} is not used: the console runs login (see login-program)", .{ configtool.etcPath(), g, name });
            }
        }
    }

    fn watchConfig(self: *Console) void {
        self.conf_watch = inotify_init1(sys.O_CLOEXEC | sys.O_NONBLOCK);
        if (self.conf_watch < 0) return;
        self.addConfigWatch(configtool.etcPath());
    }

    /// Watches the directory of the settings file at `path`. On a new install
    /// it may not exist yet: then its parent is watched until it does.
    fn addConfigWatch(self: *Console, path: []const u8) void {
        const dir = parentDir(path);
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const z = sys.pathZ(&b, dir) orelse return;
        self.conf_wd = inotify_add_watch(self.conf_watch, z.ptr, in_file_changes | in_mask_add);
        if (self.conf_wd >= 0) {
            self.conf_watch_parent = false;
            return;
        }
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const pz = sys.pathZ(&pb, parentDir(dir)) orelse return;
        self.conf_wd = inotify_add_watch(self.conf_watch, pz.ptr, in_appears | in_mask_add);
        self.conf_watch_parent = self.conf_wd >= 0;
        if (!self.conf_watch_parent) log.warn("{s}: cannot watch for changes", .{dir});
    }

    fn parentDir(path: []const u8) []const u8 {
        const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
        return if (i == 0) "/" else path[0..i];
    }

    // ---- display -------------------------------------------------------------------

    fn openDisplay(self: *Console) bool {
        var d = drm.Device.openFirst(self.allocator, self.settings.display) catch |e| {
            log.err("no DRM device usable: {s}", .{@errorName(e)});
            return false;
        };
        d.want = self.settings.mode;
        d.separate = self.settings.separate_screens;
        d.setDisplay(self.settings.display);
        self.logDisplays(&d);
        const out = d.probe(self.allocator) catch |e| {
            log.err("no connected display: {s}", .{@errorName(e)});
            d.close();
            return false;
        };
        self.dev = d;
        self.out = self.divide(out);
        self.logScreens();
        self.buildLayout() catch {
            d.close();
            self.dev = null;
            return false;
        };
        return true;
    }

    fn logScreens(self: *Console) void {
        for (self.out.slice()) |screen| {
            const o = screen.out;
            var nb: [32]u8 = undefined;
            log.info("display: connector {d} ({s}), {d}x{d}@{d}, {d}x{d} mm", .{
                o.connector_id, drm.connectorName(&nb, o.connector_type, o.connector_type_id), o.width(), o.height(), o.mode.vrefresh,
                o.mm_width,     o.mm_height,
            });
        }
        if (self.out.len > 1) log.info("display: {d} screens mirrored, the picture is {d}x{d}", .{ self.out.len, self.out.width(), self.out.height() });
    }

    /// The part of frame buffer `i` that is drawn in.
    fn picture(self: *const Console, i: usize) drm.Buffer {
        return self.out.picture(self.bufs[i].?);
    }

    /// Everything the driver reports, one log line each, so a report from a
    /// machine says what the display could do and not only what was chosen.
    fn logDisplays(self: *Console, d: *drm.Device) void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        d.describe(self.allocator, &aw.writer) catch return;
        var it = std.mem.splitScalar(u8, aw.written(), '\n');
        while (it.next()) |l| if (l.len > 0) log.info("drm: {s}", .{l});
    }

    fn closeDisplay(self: *Console) void {
        if (self.dev) |*d| d.close();
        self.dev = null;
    }

    /// A font file the user chose is read with that user's rights, not root's; the system's with root's.
    fn addFontFile(self: *Console, set: *FontSet, path: []const u8, h: u32, from_user: bool) bool {
        const uid = self.session_uid orelse return set.addFile(self.allocator, path, h);
        if (!from_user) return set.addFile(self.allocator, path, h);
        const pw = std.c.getpwuid(uid) orelse return false;
        const a = self.allocator;
        const raw = sys.readFileAs(a, uid, pw.gid, path, font_file_max);
        const bytes = sys.unpackFont(a, raw catch |e| {
            log.warn("font {s}: cannot read ({s}); using another", .{ path, @errorName(e) });
            return false;
        }, font_file_max) catch |e| {
            log.warn("font {s}: cannot unpack ({s}); using another", .{ path, @errorName(e) });
            return false;
        };
        return set.addBytes(a, path, bytes, h);
    }

    /// Fonts, then the grid that fits the screen.
    fn buildLayout(self: *Console) !void {
        return self.buildLayoutWith(self.settings.font);
    }

    fn buildLayoutWith(self: *Console, font: []const u8) !void {
        const a = self.allocator;
        var set: FontSet = .{};
        errdefer set.deinit(a);

        var h = self.settings.font_size * self.settings.scale;
        if (h == 0) h = drm.chooseFontHeight(self.out.width(), self.out.height(), self.out.mm_height) * self.settings.scale;
        var main_ok = false;
        // `config fonts` lists the built-in fonts by name: spleen-16, -24, -32 and -64.
        const builtin_height = psf.builtinHeight(font);
        if (builtin_height == null and font.len > 0) main_ok = self.addFontFile(&set, font, h, self.settings.font_from_user);
        // A TrueType cell is not half as wide as it is tall: shrink until 80 columns fit.
        const main_face = main_ok and set.faces.items.len > 0;
        if (main_face) {
            const face = set.faces.items[0];
            const wanted = h;
            while (face.cell_h > 8 and self.out.width() / face.cell_w < 80) face.resize(face.cell_h - 1);
            h = face.cell_h;
            if (h != wanted) log.info("font size {d} is too large for 80 columns on this screen; using {d}", .{ wanted, h });
        }
        if (!main_ok) try set.addBuiltin(a, builtin_height orelse if (self.settings.font_size == 0) h / self.settings.scale else self.settings.font_size);
        var it = std.mem.tokenizeAny(u8, self.settings.fallback_fonts, ", ");
        // A user names these, and the memory is the root console's: a few, each once.
        var taken: usize = 0;
        while (it.next()) |path| {
            var earlier = std.mem.tokenizeAny(u8, self.settings.fallback_fonts[0 .. @intFromPtr(path.ptr) - @intFromPtr(self.settings.fallback_fonts.ptr)], ", ");
            const again = while (earlier.next()) |e| {
                if (std.mem.eql(u8, e, path)) break true;
            } else false;
            if (again) continue;
            if (taken == max_fallback_fonts) {
                log.warn("fallback-fonts: only the first {d} are used", .{max_fallback_fonts});
                break;
            }
            taken += 1;
            // The built-in names work here as they do for `font`.
            if (psf.builtinHeight(path)) |tall| try set.addBuiltin(a, tall) else _ = self.addFontFile(&set, path, h, self.settings.fallback_from_user);
        }
        // The built-in fonts of the same size back up a font from disk.
        if (main_ok and set.fonts.items.len > 0) try set.addBuiltin(a, set.fonts.items[0].height);
        if (main_ok and set.fonts.items.len == 0) try set.addBuiltin(a, 16);

        // A font with huge cells (damaged, or just too big for this screen)
        // is not used: the built-in one is.
        if (main_ok) {
            const cell_w = if (main_face) set.faces.items[0].cell_w else set.fonts.items[0].width * self.settings.scale;
            const cell_h = if (main_face) set.faces.items[0].cell_h else set.fonts.items[0].height * self.settings.scale;
            if (self.out.width() / cell_w < min_cols or self.out.height() / cell_h < min_rows) {
                log.warn("font {s}: its {d}x{d} cells do not fit this screen; using the built-in font", .{ font, cell_w, cell_h });
                set.deinit(a);
                set = .{};
                return self.buildLayoutWith("");
            }
        }

        self.fonts.deinit(a);
        self.fonts = set;
        self.renderer = render.Renderer.initMixed(self.fonts.ptrs.items, self.fonts.faces.items, main_face, self.settings.scale);
        self.renderer.bold_bright = self.settings.bold_bright;
        // A fallback face beside a PSF main font draws into its cell, which
        // `scale` may have made taller than the height asked of the face.
        if (!main_face) for (self.fonts.faces.items) |face| {
            if (face.cell_h != self.renderer.cell_h) face.resize(self.renderer.cell_h);
        };

        const placed = view.layout(self.out.width(), self.out.height(), self.renderer.cell_w, self.renderer.cell_h, &self.settings);
        self.cols = placed.cols;
        self.rows = placed.rows;
        self.origin_x = placed.origin_x;
        self.origin_y = placed.origin_y;
        self.bar_y = placed.bar_y;
        log.info("layout: {s} font, cell {d}x{d}, {d} columns x {d} rows, margin {d},{d}", .{
            if (main_face) "TrueType" else "PSF", self.renderer.cell_w, self.renderer.cell_h,
            self.cols,                            self.rows,            self.origin_x,
            self.origin_y,
        });
    }

    /// This frame as view.zig draws it.
    fn frame(self: *const Console) view.Frame {
        return .{
            .renderer = &self.renderer,
            .settings = &self.settings,
            .colors = &self.state.colors,
            .layout = .{ .cols = self.cols, .rows = self.rows, .origin_x = self.origin_x, .origin_y = self.origin_y, .bar_y = self.bar_y },
            .camera = self.camera.active(),
            .title = self.title_buf[0..self.title_len],
            .vt_num = self.vt_num,
        };
    }

    fn barTickMs(self: *const Console) i64 {
        return view.tickMs(&self.settings);
    }

    fn clockOverlayOn(self: *const Console) bool {
        return view.clockOn(&self.settings);
    }

    fn overlayRow(self: *const Console) u16 {
        return view.clockRow(&self.settings, self.rows);
    }

    fn drawClockOverlay(self: *Console, buf: *const drm.Buffer) void {
        view.drawClock(self.frame(), buf);
    }

    fn drawStatusBar(self: *Console, buf: *const drm.Buffer) void {
        view.drawStatusBar(self.frame(), buf);
    }

    /// Where the screen is in the history, or null while the scroll bar is not shown.
    fn scrollbarState(self: *Console) ?view.History {
        if (!self.have_display) return null;
        const sb = self.term.screens.active.pages.scrollbar();
        const at: view.History = .{ .total = sb.total, .offset = sb.offset, .len = sb.len };
        return if (view.scrollbarShown(&self.settings, at)) at else null;
    }

    fn drawScrollbar(self: *Console, buf: *const drm.Buffer) void {
        view.drawScrollbar(self.frame(), buf, self.scrollbarState() orelse return);
    }

    fn onScrollbar(self: *Console, x: i32, y: i32) bool {
        return self.scrollbarState() != null and view.onScrollbar(self.frame(), x, y);
    }

    /// Show the part of the history the pointer's height on the scroll bar stands for.
    fn dragScrollbar(self: *Console) void {
        const at = self.scrollbarState() orelse return;
        self.term.scrollViewport(.{ .row = view.scrollbarLine(self.frame(), self.pointer_y, at) });
    }

    /// The minute changed since the bar was drawn: draw it again.
    fn barDue(self: *Console) bool {
        if (!self.have_display or (self.bar_y == null and !self.clockOverlayOn())) return false;
        const minute = @divFloor(wallMs(), self.barTickMs());
        if (minute == self.bar_minute) return false;
        self.bar_minute = minute;
        // Both frame buffers need the new time; the cells under them are unchanged.
        for (&self.damage) |*dm| dm.bar = true;
        // The text under the corner clock is drawn again first: a new date can be shorter.
        if (self.clockOverlayOn()) self.markRow(self.overlayRow());
        self.warnBattery();
        return true;
    }

    /// Said once each time the battery runs down to a new level: a figure in the bar is easy to miss.
    fn warnBattery(self: *Console) void {
        const level = if (sensors.battery()) |b| b.level() else 0;
        if (level > self.battery_warned) {
            self.say(if (level == 2) "battery nearly empty: 5% or less" else "battery low: 15% or less");
            self.notice_until = nowMs() + 4 * notice_ms;
        }
        self.battery_warned = level;
    }

    /// Input devices, the keymap and frame buffers: what only the visible VT
    /// holds.
    fn acquire(self: *Console) void {
        // The keyboard first. The kernel's own is off, so until ours is read
        // nobody can switch away from this VT.
        self.input.repeat_delay = self.settings.key_repeat_delay;
        self.input.repeat_rate = self.settings.key_repeat_rate;
        self.input.open();
        self.have_input = true;
        // Rather the plain login than a console with a cursor that takes no keys.
        if (self.input.shutOut()) {
            log.warn("no keyboard can be opened; giving this VT to the plain getty", .{});
            self.use_fallback = true;
            self.quit = true;
            return;
        }
        self.last_input_ms = nowMs();
        self.blanked = false;
        const key_mode = self.vtdev.unicodeKeys();
        const loaded = kbd.Keymap.load(self.allocator, self.vtdev.fd);
        self.vtdev.restoreKeys(key_mode);
        if (loaded) |km| {
            // The decoder reads the keymap through a pointer, and keeps its
            // lock keys.
            self.keymap.deinit();
            self.keymap = km;
        } else |e| log.warn("acquire: cannot read the keymap ({s}); keeping the previous one", .{@errorName(e)});
        // Ctrl and Alt are usually still down from the keys that switched here.
        self.input.eachHeldKey(&self.decoder, kbd.Decoder.noteHeld);
        log.debug("acquire: {d} input device(s)", .{self.input.devices.items.len});
        self.display_failures = 0;
        self.takeDisplay();
    }

    fn takeDisplay(self: *Console) void {
        self.display_retry_at = null;
        // After a failure, open the card afresh: the one held may be gone (a GPU driver taking over
        // from simpledrm, or being reloaded).
        if (self.display_failures > 0 and self.link < 0) {
            if (drm.Device.openFirst(self.allocator, self.settings.display)) |fresh| {
                self.takeBackAll();
                if (self.dev) |*old| old.close();
                self.dev = fresh;
            } else |e| log.warn("acquire: cannot open a display device again ({s})", .{@errorName(e)});
        }
        const d = &(self.dev orelse return);
        log.debug("acquire: taking the display", .{});
        d.setMaster();
        // Outputs are probed again on every acquire (SPEC.md 5.11).
        d.want = self.settings.mode;
        d.separate = self.settings.separate_screens;
        // A screen is lent one monitor, and sees no other.
        d.setDisplay(if (self.link < 0) self.settings.display else "");
        if (d.probe(self.allocator)) |all| {
            const o = if (self.link < 0) self.divide(all) else all;
            const resized = o.width() != self.out.width() or o.height() != self.out.height();
            log.info("acquire: {d}x{d} on {d} screen(s){s}", .{ o.width(), o.height(), o.len, if (resized) " (changed)" else "" });
            self.out = o;
            self.logScreens();
            if (resized or self.layout_stale) {
                self.buildLayout() catch {};
                self.resizeTerminal();
                self.layout_stale = false;
            }
        } else |e| log.warn("acquire: probing the outputs failed ({s}); keeping the old mode", .{@errorName(e)});

        self.makeBuffers();
    }

    /// The rest of taking the display, once what to show it on is known.
    fn makeBuffers(self: *Console) void {
        const d = &(self.dev orelse return);
        for (0..2) |i| {
            self.bufs[i] = d.createBuffer(self.out.fb_w, self.out.fb_h) catch |e| {
                log.err("acquire: cannot create a {d}x{d} frame buffer ({s}, errno {d})", .{ self.out.fb_w, self.out.fb_h, @errorName(e), sys.errno() });
                // A picture on one monitor is better than none: mirroring needs the largest buffer.
                if (self.out.len > 1) {
                    log.warn("acquire: using the first monitor only", .{});
                    self.freeBuffers();
                    self.out = .arrange(&.{self.out.list[0].out});
                    self.buildLayout() catch {};
                    self.resizeTerminal();
                    // Look again, from all of them, next time.
                    self.layout_stale = true;
                    return self.makeBuffers();
                }
                return self.displayFailed();
            };
        }
        // A new buffer is black, and the mode is set with this one: paint the screen into it first, or
        // the display shows an empty frame (a flash) until the first flip.
        if (self.state.update(self.allocator, &self.term)) |_| {
            var first = self.picture(0);
            self.paintScene(&first);
        } else |_| {}
        // A screen that will not have its mode (the card cannot drive them all) is left out.
        var shown: usize = 0;
        var refused_stretch = false;
        for (self.out.slice()) |*screen| {
            if (d.setMode(screen, &self.bufs[0].?)) {
                screen.live = true;
                shown += 1;
            } else |e| {
                screen.live = false;
                refused_stretch = refused_stretch or screen.out.stretched;
                var nb: [32]u8 = undefined;
                log.err("acquire: cannot set the mode of {s} ({s}, errno {d}; we {s} the display master)", .{ drm.connectorName(&nb, screen.out.connector_type, screen.out.connector_type_id), @errorName(e), d.last_errno, if (d.master) "are" else "are not" });
            }
        }
        // A panel that will not stretch keeps its own mode instead: a picture in a box beats none.
        if (refused_stretch and !d.no_stretch) {
            d.no_stretch = true;
            self.freeBuffers();
            self.layout_stale = true;
            return self.takeDisplay();
        }
        if (shown == 0) return self.displayFailed();
        self.setMonitorPower(true);
        self.back = 1;
        self.flip_pending = false;
        self.have_display = true;
        self.display_failures = 0;
        for (&self.damage) |*dm| dm.full = true;
        log.debug("acquire: done", .{});
        self.draw(0);
        if (self.link < 0) {
            self.lent = false;
            self.placeScreens();
        }
    }

    /// Never keeps a blank VT for good: tries again shortly, with the keyboard
    /// still working, and in the end gives the VT to the fallback getty.
    fn displayFailed(self: *Console) void {
        self.freeBuffers();
        if (self.display_failures >= display_retry_ms.len) {
            log.warn("acquire: giving up on the display", .{});
            // A screen waits to be shown again: the monitor may have been taken back meanwhile.
            if (self.link >= 0) return;
            self.use_fallback = true;
            self.quit = true;
            return;
        }
        const wait = display_retry_ms[self.display_failures];
        self.display_failures += 1;
        self.display_retry_at = nowMs() + wait;
        log.warn("acquire: trying the display again in {d} ms", .{wait});
    }

    fn freeBuffers(self: *Console) void {
        // Never left asleep for whoever has the monitor next.
        self.setMonitorPower(true);
        self.have_display = false;
        self.flip_pending = false;
        if (self.dev) |*d| {
            for (&self.bufs) |*b| if (b.*) |*buf| {
                d.destroyBuffer(buf);
                b.* = null;
            };
        }
        for (&self.damage) |*dm| dm.rows.clearRetainingCapacity();
    }

    fn releaseDisplayResources(self: *Console) void {
        self.flip_retry_at = null;
        self.freeBuffers();
        self.display_retry_at = null;
        self.have_input = false;
        self.input.closeAll();
        self.decoder.reset();
        self.selecting = false;
        self.sb_dragging = false;
        self.buttons_down = 0;
        self.sel.cancel(&self.term);
    }

    /// The kernel asks to switch away: let go of everything, then say yes. The
    /// acknowledgement is sent no matter what, or the user cannot leave.
    fn release(self: *Console) void {
        log.info("tty{d}: release requested (SIGUSR1): another VT is being shown", .{self.vt_num});
        if (self.focused) self.reportFocus(false);
        self.takeBackAll();
        self.lent = false;
        self.setMonitorPower(true); // while still the master
        if (self.dev) |*d| {
            d.dropMaster();
        }
        self.releaseDisplayResources();
        self.vtdev.ackRelease();
        log.info("tty{d}: release acknowledged", .{self.vt_num});
    }

    fn onAcquire(self: *Console) void {
        self.vtdev.ackAcquire();
        self.acquire();
        if (self.focused) self.reportFocus(true);
    }

    // ---- a screen for each monitor ------------------------------------------------

    /// With every monitor out there is nothing to move to: the picture stays as it is until one
    /// comes back.
    fn anyMonitor(self: *Console) bool {
        const d = &(self.dev orelse return false);
        _ = d.probe(self.allocator) catch return false;
        return true;
    }

    /// With separate screens this console keeps the first monitor and notes the others.
    fn divide(self: *Console, all: drm.Screens) drm.Screens {
        self.extra_len = 0;
        if (!self.settings.separate_screens) {
            self.stopScreens();
            return all;
        }
        if (all.len == 0) return all;
        const ours = self.ownMonitor(all.list[0..all.len]);
        if (self.home_port == 0) self.home_port = portOf(&all.list[ours].out);
        for (all.list[0..all.len], 0..) |screen, i| if (i != ours) {
            self.extra[self.extra_len] = screen.out;
            self.extra_len += 1;
        };
        return .arrange(&.{all.list[ours].out});
    }

    /// The port a monitor is in: its kind of socket and which one of that kind.
    fn portOf(out: *const drm.Output) u32 {
        return out.connector_type << 16 | out.connector_type_id;
    }

    /// Our own monitor; while it is out, one that no screen is using.
    fn ownMonitor(self: *const Console, all: []const drm.Screen) usize {
        for (all, 0..) |*screen, i| if (portOf(&screen.out) == self.home_port) return i;
        for (all, 0..) |*screen, i| {
            for (&self.followers) |*f| {
                if (f.alive() and f.port == portOf(&screen.out)) break;
            } else return i;
        }
        return 0;
    }

    /// The screen for a port: the one that had it before, or a free place.
    fn screenFor(self: *const Console, port: u32) ?usize {
        for (&self.followers, 0..) |*f, i| if (f.port == port) return i;
        for (&self.followers, 0..) |*f, i| if (!f.alive() and f.port == 0) return i;
        for (&self.followers, 0..) |*f, i| if (!f.alive()) return i;
        return null;
    }

    fn anyScreens(self: *const Console) bool {
        for (&self.followers) |*f| if (f.alive()) return true;
        return false;
    }

    /// Gives each other monitor to its screen, starting the screen if there is none yet.
    fn placeScreens(self: *Console) void {
        self.screens_at = null;
        for (self.extra[0..self.extra_len]) |*out| {
            const i = self.screenFor(portOf(out)) orelse continue;
            const f = &self.followers[i];
            if (f.port != portOf(out)) {
                f.port = portOf(out);
                f.deaths = 0;
            }
            if (!f.alive()) {
                // Not one that keeps dying, nor before the last one is gone.
                if (f.deaths >= 3 or !f.reap() or !f.start(self.vt_num)) continue;
                _ = screens.send(f.sock, .{ .focus = .{ .on = self.focus == i + 1 } }, null);
            }
            if (f.lessee == 0) _ = self.lendTo(i, out);
        }
        if (self.focus > 0 and self.followers[self.focus - 1].lessee == 0) self.lendOurs();
    }

    /// Whether the screen was given the monitor.
    fn lendTo(self: *Console, i: usize, out: *const drm.Output) bool {
        const d = &(self.dev orelse return false);
        const f = &self.followers[i];
        const lease = d.lease(out) orelse return false;
        defer _ = sys.close(lease.fd);
        if (screens.send(f.sock, .show, lease.fd)) {
            f.lessee = lease.id;
            return true;
        }
        d.revoke(lease.id);
        return false;
    }

    /// For a screen that has no monitor of its own (it was unplugged): it is shown on ours.
    fn lendOurs(self: *Console) void {
        if (self.focus == 0 or self.out.len == 0) return;
        const ours = self.out.list[0].out;
        self.freeBuffers();
        self.lent = true;
        if (self.lendTo(self.focus - 1, &ours)) return;
        // It did not take the monitor: ours must not stay dark.
        log.warn("screen {d}: could not be shown on this monitor", .{self.focus});
        self.lent = false;
        self.takeDisplay();
    }

    /// Takes a monitor back from a screen, once it has stopped drawing on it.
    fn takeBack(self: *Console, i: usize) void {
        const f = &self.followers[i];
        if (f.lessee == 0) return;
        if (screens.send(f.sock, .hide, null)) {
            const until = nowMs() + hide_wait_ms;
            waiting: while (screens.wait(f.sock, @intCast(@max(0, until - nowMs())))) {
                switch (screens.receive(f.sock)) {
                    .closed => break,
                    .nothing => {},
                    .message => |m| {
                        if (m.fd) |fd| _ = sys.close(fd);
                        if (m.message == .hidden) break :waiting;
                    },
                }
                if (nowMs() >= until) break;
            }
        }
        if (self.dev) |*d| d.revoke(f.lessee);
        f.lessee = 0;
    }

    fn takeBackAll(self: *Console) void {
        for (0..self.followers.len) |i| self.takeBack(i);
    }

    /// Their logins end with them.
    fn stopScreens(self: *Console) void {
        self.home_port = 0;
        self.parked = false;
        if (!self.anyScreens()) {
            for (&self.followers) |*f| {
                f.deaths = 0;
                f.port = 0;
            }
            self.focus = 0;
            self.lent = false;
            self.focused = true;
            return;
        }
        self.takeBackAll();
        for (&self.followers) |*f| f.close();
        const until = nowMs() + 3000;
        for (&self.followers) |*f| {
            while (!f.reap() and nowMs() < until) _ = screens.wait(-1, 20);
            if (!f.reap()) {
                _ = std.os.linux.kill(f.pid, .KILL);
                // Collected, so that it is not left as a zombie until the console ends.
                const killed_until = nowMs() + 500;
                while (!f.reap() and nowMs() < killed_until) _ = screens.wait(-1, 10);
            }
            f.deaths = 0;
            f.port = 0;
        }
        self.focus = 0;
        self.lent = false;
        self.setFocused(true, 0);
    }

    fn screenDied(self: *Console, i: usize) void {
        const f = &self.followers[i];
        log.warn("a screen stopped", .{});
        f.close();
        _ = f.reap();
        if (f.lessee != 0) if (self.dev) |*d| d.revoke(f.lessee);
        f.lessee = 0;
        // One that ran a good while starts afresh.
        if (nowMs() - f.started_ms > 60_000) f.deaths = 0;
        f.deaths +|= 1;
        if (f.deaths < 3) self.screens_at = nowMs() + 2000;
        if (self.focus != i + 1) return;
        // Keys already on their way were meant for it, maybe a password: they go nowhere.
        self.focus = 0;
        self.parked = true;
        self.setFocused(false, 0);
        if (self.lent) {
            self.lent = false;
            self.takeDisplay();
        }
    }

    /// Mode 1004: `ESC [ I` or `ESC [ O` for a program that asked to know. Not sent when the mode is
    /// turned on (xterm does not either); a program that wants the state at the start asks the console.
    fn reportFocus(self: *Console, on: bool) void {
        if (self.login_running and self.term.modes.get(.focus_event)) self.send(&.{if (on) "\x1b[I" else "\x1b[O"});
    }

    fn setFocused(self: *Console, on: bool, entered: i8) void {
        // Mode 1004: the program is told when the keyboard comes and goes.
        if (on != self.focused) self.reportFocus(on);
        self.focused = on;
        self.push = 0;
        if (!on) self.pointer_visible = false;
        if (on and entered != 0) {
            self.pointer_x = if (entered < 0) 0 else @intCast(self.out.width() -| 1);
            self.pointer_visible = true;
        }
        self.markAll();
    }

    /// The user has said the keyboard is wanted here.
    fn unpark(self: *Console) void {
        self.parked = false;
        self.setFocused(true, 0);
        self.say("keyboard here");
    }

    /// Moves the keyboard to screen `next` (0 is this one).
    fn focusScreen(self: *Console, next: usize, entered: i8) void {
        const old = self.focus;
        if (next == old) return;
        self.parked = false;
        self.focus = next;
        if (old == 0) self.setFocused(false, 0) else _ = screens.send(self.followers[old - 1].sock, .{ .focus = .{ .on = false } }, null);
        if (next == 0) {
            self.setFocused(true, entered);
            self.say("keyboard here");
        } else _ = screens.send(self.followers[next - 1].sock, .{ .focus = .{ .on = true, .entered = entered } }, null);
        if (self.lent) {
            // Ours again; this lends it on if the new screen has no monitor either.
            self.takeBack(old - 1);
            self.lent = false;
            self.takeDisplay();
        } else if (next > 0 and self.followers[next - 1].lessee == 0) self.lendOurs();
    }

    /// The key: round every screen there is.
    fn nextScreen(self: *Console) void {
        var next = self.focus;
        for (0..self.followers.len + 1) |_| {
            next = (next + 1) % (self.followers.len + 1);
            if (next == 0 or self.followers[next - 1].alive()) break;
        }
        self.focusScreen(next, 0);
    }

    /// The mouse pushed off a side: to the monitor beside it, if there is one.
    fn mouseOff(self: *Console, side: i8) void {
        if (self.lent) return;
        // Past any that has no monitor.
        var next = self.focus;
        while (true) {
            if (side > 0) {
                if (next >= self.followers.len) return;
                next += 1;
            } else {
                if (next == 0) return;
                next -= 1;
            }
            if (next == 0 or self.followers[next - 1].lessee != 0) break;
        }
        self.focusScreen(next, -side);
    }

    /// `over` is how far past the side the mouse has just tried to go.
    fn pushEdge(self: *Console, over: i32) void {
        if (over == 0 or self.buttons_down != 0) {
            self.push = 0;
            return;
        }
        self.push +|= over;
        if (@abs(self.push) < 120) return;
        const side: i8 = if (self.push > 0) 1 else -1;
        self.push = 0;
        if (self.link >= 0) _ = screens.send(self.link, .{ .edge = side }, null) else if (self.anyScreens()) self.mouseOff(side);
    }

    /// The keys that move the keyboard, and those that belong to another screen. True if dealt with.
    fn screenKey(self: *Console, code: u16, ev: *const kbd.Event, dirty: *bool) bool {
        if (self.link >= 0 or (!self.parked and !self.anyScreens())) return false;
        if (self.switch_code == code and ev.action != .press) {
            if (ev.action == .release) self.switch_code = null;
            return true;
        }
        if (self.seat_binds.match(code, ev.unshifted, ev.ctrl, ev.shift, ev.alt, ev.super) == .next_screen) {
            if (ev.action == .press) {
                self.switch_code = code;
                if (self.parked) self.unpark() else self.nextScreen();
                dirty.* = true;
            }
            return true;
        }
        if ((self.focus == 0 and !self.parked) or kbd.vtSwitch(ev) != null) return false;
        if (ev.action != .release) if (self.decoder.consoleKey(code)) |key| {
            if (key != .hold) return false;
            if (ev.action == .press and !self.parked) _ = screens.send(self.followers[self.focus - 1].sock, .hold, null);
            return true;
        };
        if (!self.parked) _ = screens.send(self.followers[self.focus - 1].sock, .{ .key = ev.* }, null);
        return true;
    }

    /// The screens the keyboard is not at hear that someone is there, so that they do not blank.
    fn tellActivity(self: *Console) void {
        const now = nowMs();
        if (now - self.activity_sent_ms < 2000) return;
        self.activity_sent_ms = now;
        for (&self.followers, 1..) |*f, n| if (f.alive() and n != self.focus) {
            _ = screens.send(f.sock, .activity, null);
        };
    }

    /// What a screen says to the console on the VT.
    fn fromScreen(self: *Console, i: usize, dirty: *bool) void {
        for (0..16) |_| {
            switch (screens.receive(self.followers[i].sock)) {
                .nothing => return,
                .closed => {
                    self.screenDied(i);
                    dirty.* = true;
                    return;
                },
                .message => |m| {
                    if (m.fd) |fd| _ = sys.close(fd);
                    if (m.message == .edge and self.focus == i + 1) {
                        self.mouseOff(m.message.edge);
                        dirty.* = true;
                    }
                },
            }
        }
    }

    /// What the console on the VT says to a screen.
    fn fromConsole(self: *Console, dirty: *bool) void {
        for (0..64) |_| {
            const received = switch (screens.receive(self.link)) {
                .nothing => return,
                .closed => {
                    self.quit = true;
                    return;
                },
                .message => |m| m,
            };
            dirty.* = true;
            switch (received.message) {
                .show => if (received.fd) |fd| {
                    if (self.dev) |*d| d.close();
                    self.dev = .{ .fd = fd };
                    self.display_failures = 0;
                    self.last_input_ms = nowMs();
                    self.blanked = false;
                    self.takeDisplay();
                    continue;
                },
                .hide => {
                    self.freeBuffers();
                    self.display_retry_at = null;
                    self.flip_retry_at = null;
                    self.closeDisplay();
                    _ = screens.send(self.link, .hidden, null);
                },
                .focus => |f| {
                    self.setFocused(f.on, f.entered);
                    if (f.on) self.say("keyboard here");
                },
                .key => |key| {
                    self.enterDrop();
                    self.screenInput(key, dirty);
                    self.leaveDrop();
                    self.settleDrop(dirty);
                },
                .pointer => |p| {
                    self.sent_mods = .{ .shift = p.shift, .ctrl = p.ctrl, .alt = p.alt };
                    if (self.have_display) {
                        self.enterDrop();
                        self.handleInput(p.event, dirty);
                        self.leaveDrop();
                        self.settleDrop(dirty);
                    }
                },
                .hold => self.setOutputHeld(!self.output_held),
                .activity => {
                    self.last_input_ms = nowMs();
                    if (self.blanked) {
                        self.blanked = false;
                        self.markAll();
                    }
                },
                .hidden, .edge => {},
            }
            if (received.fd) |fd| _ = sys.close(fd);
        }
    }

    /// A key passed to a screen, already read by the other console.
    fn screenInput(self: *Console, ev: kbd.Event, dirty: *bool) void {
        if (!self.have_display) return;
        self.last_input_ms = nowMs();
        if (self.blanked) {
            if (ev.action == .press) {
                self.blanked = false;
                self.markAll();
            }
            return;
        }
        if (ev.action == .press) self.pointer_visible = false;
        self.handleDecoded(ev.code, ev, dirty);
    }

    fn shiftHeld(self: *const Console) bool {
        return if (self.link >= 0) self.sent_mods.shift else self.decoder.shiftHeld();
    }
    fn ctrlHeld(self: *const Console) bool {
        return if (self.link >= 0) self.sent_mods.ctrl else self.decoder.ctrlHeld();
    }
    fn altHeld(self: *const Console) bool {
        return if (self.link >= 0) self.sent_mods.alt else self.decoder.altHeld();
    }

    // ---- terminal --------------------------------------------------------------------

    fn setupTerminal(self: *Console) !void {
        // Without a hook the terminal refuses PNG pictures (kitty graphics f=100), which is what icat sends.
        vt.sys.decode_png = &decodePng;
        self.term = try self.newTerminal();
        self.attachStream();
    }

    fn newTerminal(self: *Console) !vt.Terminal {
        const a = self.allocator;
        var colors = try termcore.glue.terminalColors(a, self.scheme);
        // The terminal frees the palette once it has taken it.
        errdefer colors.palette.deinit(a);
        if (config.parseColor(self.settings.cursor_color)) |c| colors.cursor = .init(termcore.glue.rgb(c));
        imgdecode.max_pixels = @as(usize, self.settings.image_max_megapixels) * 1_000_000;
        var term = try vt.Terminal.init(self.tiny_io.io(), a, .{
            .cols = self.cols,
            .rows = self.rows,
            // Left alone, the byte limit defaults to 10,000 and cuts the
            // history to a few hundred lines whatever the line limit says.
            .max_scrollback_bytes = scrollbackBytes(self.settings.scrollback_lines),
            .max_scrollback_lines = self.settings.scrollback_lines,
            .kitty_image_storage_limit = self.imageLimit(),
            .kitty_image_loading_limits = self.imageMediums(),
            .default_cursor_style = self.cursorStyle(),
            .colors = colors,
        });
        // Pictures sized in columns or rows need the size of a cell; without it they come out empty.
        term.width_px = @as(u32, self.cols) * self.renderer.cell_w;
        term.height_px = @as(u32, self.rows) * self.renderer.cell_h;
        return term;
    }

    /// The line limit alone bounds the history. Only zero needs the byte
    /// limit: with a line limit of zero a page would still be kept.
    fn scrollbackBytes(lines: u32) ?usize {
        return if (lines == 0) 0 else null;
    }

    /// Direct pictures, and by shared memory (t=s) unless `image-shared-memory` is off. Files (t=f,
    /// t=t) stay refused. The name is opened as the logged-in user, see feedPty.
    fn imageMediums(self: *const Console) @FieldType(vt.Terminal.Options, "kitty_image_loading_limits") {
        return .{ .file = false, .temporary_file = .disabled, .shared_memory = self.settings.image_shared_memory };
    }

    fn imageLimit(self: *const Console) usize {
        return @as(usize, self.settings.image_memory_mb) << 20;
    }

    fn cursorStyle(self: *const Console) @FieldType(vt.Terminal.Options, "default_cursor_style") {
        return switch (self.settings.cursor) {
            .block => .block,
            .bar => .bar,
            .underline => .underline,
        };
    }

    /// Settings of a running terminal that can change under it.
    fn applyTerminalLimits(self: *Console) void {
        self.term.setScrollbackMaxBytes(scrollbackBytes(self.settings.scrollback_lines));
        self.term.setScrollbackMaxLines(self.settings.scrollback_lines);
        self.term.setKittyGraphicsSizeLimit(self.allocator, self.imageLimit());
        self.term.setKittyGraphicsLoadingLimits(self.imageMediums());
        imgdecode.max_pixels = @as(usize, self.settings.image_max_megapixels) * 1_000_000;
        // A shape the running program chose stays until it asks for the default.
        self.term.setDefaultCursorStyle(self.cursorStyle());
    }

    /// The parser for `self.term`, answering through this console.
    fn attachStream(self: *Console) void {
        self.stream = self.term.vtStream();
        var e = vt.TerminalStream.Handler.Effects.readonly;
        e.write_pty = onWritePty;
        e.render_hold = onRenderHold;
        e.clipboard_write = onClipboardWrite;
        e.bell = onBell;
        e.title_changed = onTitle;
        e.device_attributes = onDeviceAttributes;
        e.size = onSizeReport;
        e.xtversion = onXtversion;
        self.stream.handler.effects = e;
        self.stream.handler.unknown_sequence = &onUnknownSequence;
        self.stream.handler.apc_handler.unknown_max_bytes = 64;
    }

    fn deinitTerminal(self: *Console) void {
        self.state.deinit(self.allocator);
        self.state = .empty;
        self.stream.deinit();
        self.term.deinit(self.allocator);
    }

    /// Nothing of a session may reach the next one: its screens, scrollback,
    /// modes, colours and what it copied all go. A new terminal does that;
    /// escape sequences cannot.
    fn newSession(self: *Console) !void {
        self.capture_until = null;
        self.captured_code = null;
        const fresh = try self.newTerminal();
        self.deinitTerminal();
        self.term = fresh;
        self.attachStream();
        self.setPrimary("");
        self.hold_until = null;
        if (self.output_held) self.setOutputHeld(false);
        self.selecting = false;
        self.sb_dragging = false;
        self.sel = .{}; // the terminal its pin was in is gone
        self.pointer_visible = false;
        self.last_cursor = null;
        self.title_len = 0;
        self.title_pgrp = 0;
        self.title_check_at = null;
        self.markAll();
    }

    /// Replaces the paste buffer. It can hold secrets, so what it held is wiped.
    fn setPrimary(self: *Console, text: []const u8) void {
        std.crypto.secureZero(u8, self.primary.allocatedSlice());
        self.primary.clearAndFree(self.allocator);
        self.primary.appendSlice(self.allocator, text) catch {};
    }

    /// Something was copied here: for this console, and for the user's others.
    fn copyText(self: *Console, text: []const u8) void {
        self.setPrimary(text);
        self.syncClipboard();
        self.shared.put(text);
    }

    /// Only a logged-in user's consoles share, and only while the setting says so.
    fn syncClipboard(self: *Console) void {
        self.shared.join(if (self.settings.shared_clipboard) self.session_uid else null);
    }

    fn pasteClipboard(self: *Console) void {
        self.syncClipboard();
        if (self.shared.get(self.allocator)) |text| {
            defer {
                std.crypto.secureZero(u8, text);
                self.allocator.free(text);
            }
            return self.pasteText(text);
        }
        self.pasteText(self.primary.items);
    }

    fn fromHandler(handler: *vt.TerminalStream.Handler) *Console {
        const stream: *vt.TerminalStream = @fieldParentPtr("handler", handler);
        return @fieldParentPtr("stream", stream);
    }

    fn onWritePty(handler: *vt.TerminalStream.Handler, data: []const u8) void {
        fromHandler(handler).send(&.{data});
    }

    /// Sends `parts` to the program as one message: all of it arrives, in
    /// order, or none of it is sent and the log says so.
    fn send(self: *Console, parts: []const []const u8) void {
        if (!self.login_running) return;
        self.outbox.queue(self.allocator, parts) catch |e| {
            log.warn("input not sent: {s}", .{@errorName(e)});
            return;
        };
        self.flushInput();
    }

    fn flushInput(self: *Console) void {
        // A failed write means the terminal has hung up; keeping the input
        // for whoever opens it next would be wrong.
        self.outbox.flush(self.allocator, &self.pty) catch self.outbox.clear(self.allocator);
    }

    fn onTitle(handler: *vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        if (self.in_drop) return; // the status bar names what the console's own terminal runs
        self.title_pgrp = if (self.login_running) tcgetpgrp(self.pty.fd()) else 0;
        if (self.title_check_at == null) self.title_check_at = nowMs() + title_check_ms;
    }

    /// Looks up what is running, once it is due.
    fn titleCheck(self: *Console, now: i64, dirty: *bool) void {
        const at = self.title_check_at orelse return;
        if (now < at) return;
        self.title_check_at = null;
        if (self.refreshTitle()) dirty.* = true;
    }

    /// Takes up what `{title}` should say now: the title the program in front has set, else its
    /// name. Nothing before a login. Returns whether that changed.
    fn refreshTitle(self: *Console) bool {
        var buf: [192]u8 = undefined;
        var comm: []u8 = &.{};
        defer self.allocator.free(comm);
        var text: []const u8 = "";
        if (self.login_running and self.session_uid != null) {
            const front = tcgetpgrp(self.pty.fd());
            const set = self.term.getTitle() orelse "";
            if (set.len > 0 and front == self.title_pgrp) {
                text = status.cleanTitle(&buf, set);
            } else if (front > 0) {
                var path: [48]u8 = undefined;
                const name = std.fmt.bufPrint(&path, "/proc/{d}/comm", .{front}) catch unreachable;
                comm = sys.readFile(self.allocator, name, 64) catch &.{};
                text = status.cleanTitle(&buf, std.mem.trimEnd(u8, comm, "\n"));
            }
        }
        if (std.mem.eql(u8, text, self.title_buf[0..self.title_len])) return false;
        @memcpy(self.title_buf[0..text.len], text);
        self.title_len = text.len;
        // Both frame buffers need it; the cells are as they were.
        for (&self.damage) |*dm| dm.bar = true;
        return true;
    }

    fn onRenderHold(handler: *vt.TerminalStream.Handler, hold: bool) void {
        fromHandler(handler).hold_until = if (hold) nowMs() + render_hold_ms else null;
    }

    /// Ends a hold that has run too long, and says whether it did.
    fn expireRenderHold(self: *Console, now: i64) bool {
        const deadline = self.hold_until orelse return false;
        if (now < deadline) return false;
        self.hold_until = null;
        self.term.modes.set(.synchronized_output, false);
        self.markAll();
        return true;
    }

    fn onBell(handler: *vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        if (!self.settings.visual_bell or self.blanked) return;
        self.bell_until = nowMs() + 150;
        self.markAll();
    }

    fn onClipboardWrite(handler: *vt.TerminalStream.Handler, write: vt.clipboard.Write) void {
        const self = fromHandler(handler);
        if (!self.settings.osc52) return;
        for (write.contents) |c| {
            if (!std.mem.eql(u8, c.mime, "text/plain") or c.data.len > max_osc52_bytes) continue;
            self.copyText(c.data);
            return;
        }
    }

    fn onDeviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        return .{};
    }

    fn onSizeReport(handler: *vt.TerminalStream.Handler) ?vt.size_report.Size {
        const self = fromHandler(handler);
        return .{ .rows = self.rows, .columns = self.cols, .cell_width = @intCast(self.renderer.cell_w), .cell_height = @intCast(self.renderer.cell_h) };
    }

    fn onXtversion(_: *vt.TerminalStream.Handler) []const u8 {
        return "dkconsole " ++ build_options.version;
    }

    fn ptySize(self: *const Console) termcore.pty.Size {
        return .{ .cols = self.cols, .rows = self.rows, .cell_w = @intCast(self.renderer.cell_w), .cell_h = @intCast(self.renderer.cell_h) };
    }

    fn resizeTerminal(self: *Console) void {
        self.stream.handler.resize(.{
            .cols = self.cols,
            .rows = self.rows,
            .cell_size_px = .{ .width = self.renderer.cell_w, .height = self.renderer.cell_h },
        }) catch |e| log.warn("resize failed: {s}", .{@errorName(e)});
        if (self.login_running) self.pty.resize(self.ptySize());
        self.resizeDrop();
    }

    // ---- login -------------------------------------------------------------------------

    fn startLogin(self: *Console) void {
        const a = self.allocator;
        self.login_retry_at = null;
        self.printIssue();
        const configured = a.dupeSentinel(u8, self.settings.login_program, 0) catch return self.loginFailed();
        defer a.free(configured);
        if (configured.len > 0 and !sys.exists(configured)) log.warn("login-program {s} does not exist; looking for a login in the usual places", .{configured});
        const path: [:0]const u8 = if (configured.len > 0 and sys.exists(configured)) configured else for (login_paths) |p| {
            if (sys.exists(p)) break p;
        } else {
            log.warn("no login program found (tried {s}, ...)", .{login_paths[0]});
            self.stream.nextSlice("dkconsole: no login program found\r\n");
            return self.loginFailed();
        };
        var failure: c_int = 0;
        // TERM names the terminfo entry programs read our capabilities from; one this
        // system lacks falls back to a name it has. COLORTERM is left out when empty.
        const term = terminfo.choose(self.settings.term);
        if (!std.mem.eql(u8, term, self.settings.term)) log.warn("term {s} has no terminfo entry here; using {s}", .{ self.settings.term, term });
        self.key_profile = keycompat.profileFor(term);
        var term_buf: [80]u8 = undefined;
        var colorterm_buf: [40]u8 = undefined;
        var env_buf: [2][:0]const u8 = undefined;
        var env_len: usize = 0;
        env_buf[env_len] = envLine(&term_buf, "TERM={s}", .{term}) orelse "TERM=xterm-256color";
        env_len += 1;
        if (self.settings.colorterm.len > 0) {
            env_buf[env_len] = envLine(&colorterm_buf, "COLORTERM={s}", .{self.settings.colorterm}) orelse "COLORTERM=truecolor";
            env_len += 1;
        }
        self.pty = Pty.spawn(a, .{
            .failure_errno = &failure,
            .path = path,
            // -p keeps TERM and COLORTERM, the only variables this login has; login sets the rest.
            .argv = if (self.settings.login_preserve_env) &.{ "login", "-p" } else &.{"login"},
            .env = env_buf[0..env_len],
            .size = self.ptySize(),
        }) catch |e| {
            log.warn("cannot start {s}: {s} (errno {d})", .{ path, @errorName(e), failure });
            self.stream.nextSlice("dkconsole: cannot start login\r\n");
            return self.loginFailed();
        };
        self.login_started_at = nowMs();
        self.login_running = true;
        log.info("login started: {s}, pid {d}", .{ path, self.pty.pid });
    }

    /// Tries again shortly, or gives the VT to the fallback getty: a console
    /// that cannot offer a login must not keep the VT.
    fn loginFailed(self: *Console) void {
        self.login_failures += 1;
        if (self.login_failures >= max_login_failures) {
            log.warn("login failed {d} times in a row; giving up", .{self.login_failures});
            self.use_fallback = true;
            self.quit = true;
            return;
        }
        self.login_retry_at = nowMs() + login_retry_ms;
    }

    fn printIssue(self: *Console) void {
        const a = self.allocator;
        const path = if (self.settings.issue_file.len > 0) self.settings.issue_file else return;
        const text = sys.readFile(a, path, 64 << 10) catch |e| {
            if (e != error.NotFound) log.warn("{s}: not shown ({s}; the limit is 64 KiB)", .{ path, @errorName(e) });
            return;
        };
        defer a.free(text);
        var uts: issue.Uts = .{};
        var line: [16]u8 = undefined;
        const tty = std.fmt.bufPrint(&line, "tty{d}", .{self.vt_num}) catch "tty";
        var sysinfo = uts.system(tty);
        var clock: issue.Clock = .{};
        clock.now();
        sysinfo.date = clock.date;
        sysinfo.time = clock.time;
        const os_release = sys.readFile(a, "/etc/os-release", 16 << 10) catch a.alloc(u8, 0) catch return;
        defer a.free(os_release);
        sysinfo.os_release = os_release;
        const utmp = sys.readFile(a, "/var/run/utmp", 1 << 20) catch a.alloc(u8, 0) catch return;
        defer a.free(utmp);
        sysinfo.users = issue.countUsers(utmp);
        sysinfo.addr_fn = issue.systemAddress;
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        issue.expand(&aw.writer, text, sysinfo) catch return;
        self.stream.nextSlice(aw.written());
    }

    /// `login` ended: discard the session and start it again. It never runs a
    /// shell itself.
    fn loginExited(self: *Console) void {
        // The drop-down's shell ending is not the session ending.
        if (self.in_drop) {
            self.login_running = false;
            self.drop_ended = true;
            return;
        }
        // Its login belongs to the session that is over.
        self.closeDrop();
        log.info("login ended; starting it again", .{});
        // First: nothing of what follows belongs in that user's video.
        self.stopRecording("recording saved");
        self.stopWebcam("webcam off");
        self.endCommands();
        const quick = self.login_started_at != 0 and nowMs() - self.login_started_at < quick_login_ms;
        self.pty.deinit();
        self.pty_resume_at = null;
        self.outbox.clear(self.allocator);
        self.login_running = false;
        self.newSession() catch |e| {
            // The old session must not be shown to anyone else. Leaving lets
            // the init system start a clean console.
            log.err("cannot make a new terminal ({s}); restarting", .{@errorName(e)});
            self.failed = true;
            self.quit = true;
            return;
        };
        // Back at the prompt: the user's settings go with the user.
        const had_user = self.session_uid != null;
        const was_known = self.session_known;
        self.session_uid = null;
        self.session_known = false;
        if (had_user) {
            self.unwatchUser();
            self.syncClipboard();
        }
        // The user's settings go; so does the end of `minimal`.
        if (had_user or (was_known and self.settings.minimal)) {
            var changed = false;
            self.reloadConfig(&changed);
        }
        self.session_check_at = null;
        if (quick) return self.loginFailed();
        self.login_failures = 0;
        self.startLogin();
    }

    // ---- the loop ---------------------------------------------------------------------

    fn loop(self: *Console) void {
        var fds: [96]evdev.PollFd = undefined;
        var events: std.ArrayList(evdev.Event) = .empty;
        defer events.deinit(self.allocator);

        while (!self.quit) {
            var n: usize = 0;
            const sig_i = n;
            fds[n] = .{ .fd = self.sig_fd, .events = evdev.POLLIN, .revents = 0 };
            n += 1;
            const pty_i = n;
            fds[n] = self.ptyPollFd(nowMs());
            n += 1;
            const conf_i = n;
            fds[n] = .{ .fd = self.conf_watch, .events = evdev.POLLIN, .revents = 0 };
            n += 1;
            const drm_i = n;
            fds[n] = .{ .fd = if (self.have_display and self.flip_pending) self.dev.?.fd else -1, .events = evdev.POLLIN, .revents = 0 };
            n += 1;
            fds[n] = .{ .fd = if (self.recorder.pending()) self.recorder.fd else -1, .events = evdev.POLLOUT, .revents = 0 };
            n += 1;
            const command_i = n;
            for (&self.running.slots) |*r| {
                fds[n] = .{ .fd = r.fd, .events = evdev.POLLIN, .revents = 0 };
                n += 1;
            }
            const link_i = n;
            fds[n] = .{ .fd = self.link, .events = evdev.POLLIN, .revents = 0 };
            n += 1;
            const hotplug_i = n;
            fds[n] = .{ .fd = self.hotplug_fd, .events = evdev.POLLIN, .revents = 0 };
            n += 1;
            const drop_i = n;
            fds[n] = .{ .fd = -1, .events = 0, .revents = 0 };
            if (self.drop != null) {
                self.swapDrop();
                fds[n] = self.ptyPollFd(nowMs());
                self.swapDrop();
            }
            n += 1;
            const wall_i = n;
            fds[n] = .{ .fd = self.wallpaper.fd, .events = evdev.POLLIN, .revents = 0 };
            n += 1;
            const follower_i = n;
            for (&self.followers) |*f| {
                fds[n] = .{ .fd = f.sock, .events = evdev.POLLIN, .revents = 0 };
                n += 1;
            }
            const input_i = n;
            if (self.have_input) n += self.input.pollFds(fds[n..]);

            const r = poll(&fds, n, self.timeoutMs());
            if (r < 0) {
                if (sys.errno() == sys.EINTR) continue;
                log.err("poll failed (errno {d}); stopping", .{sys.errno()});
                self.failed = true;
                break;
            }
            const now = nowSeconds();
            var dirty = false;
            if (fds[sig_i].revents != 0) self.handleSignals(&dirty);
            if (self.quit) break;
            if (fds[conf_i].revents != 0 and self.settingsFilesChanged()) self.reloadConfig(&dirty);
            if (fds[pty_i].revents & evdev.POLLOUT != 0 and self.login_running) self.flushInput();
            if (fds[pty_i].revents & ~@as(c_short, evdev.POLLOUT) != 0) self.readPty(&dirty);
            if (fds[drm_i].revents != 0) {
                self.flips_waiting -|= self.dev.?.readEvents(self.flip_number);
                if (self.flips_waiting == 0) {
                    self.flip_pending = false;
                    self.back ^= 1;
                    dirty = true;
                }
            }
            if (fds[drop_i].revents != 0 and self.drop != null) {
                self.swapDrop();
                if (fds[drop_i].revents & evdev.POLLOUT != 0 and self.login_running) self.flushInput();
                var changed = false;
                if (fds[drop_i].revents & ~@as(c_short, evdev.POLLOUT) != 0) self.readPty(&changed);
                self.swapDrop();
                if (changed and self.drop_shown) dirty = true;
                self.settleDrop(&dirty);
            }
            for (&self.running.slots, fds[command_i..][0..self.running.slots.len]) |*running, p| if (p.revents != 0) running.drain();
            if (self.have_input) {
                events.clearRetainingCapacity();
                for (fds[input_i..n]) |p| {
                    if (p.revents != 0) self.input.service(p.fd, &events);
                }
                for (events.items) |ev| {
                    const locks = .{ self.decoder.caps, self.decoder.num };
                    if (self.have_display or self.lent) {
                        self.enterDrop();
                        self.handleInput(ev, &dirty);
                        self.leaveDrop();
                        self.settleDrop(&dirty);
                    } else self.handleBlindInput(ev);
                    if (locks[0] != self.decoder.caps or locks[1] != self.decoder.num) {
                        kbd.setLockLeds(self.vtdev.fd, self.decoder.caps, self.decoder.num);
                    }
                }
            }
            if (fds[link_i].revents != 0) self.fromConsole(&dirty);
            for (0..self.followers.len) |i| if (fds[follower_i + i].revents != 0 and self.followers[i].alive()) self.fromScreen(i, &dirty);
            if (fds[hotplug_i].revents != 0 and screens.hotplugged(self.hotplug_fd)) self.hotplug_at = nowMs() + 700;
            // Not if it was called off while the other events were handled.
            if (fds[wall_i].revents != 0 and self.wallpaper.fd == fds[wall_i].fd) {
                self.takeWallpaper();
                self.markAll();
                dirty = true;
            }
            if (self.hotplug_at) |at| if (nowMs() >= at) {
                self.hotplug_at = null;
                // A monitor going to sleep may report itself gone: setting the mode would wake it.
                if (self.powered_off) {
                    self.hotplug_missed = true;
                    continue;
                }
                if ((self.have_display or self.lent) and self.anyMonitor()) {
                    log.info("a monitor was plugged in or out", .{});
                    self.takeBackAll();
                    self.freeBuffers();
                    self.lent = false;
                    self.display_failures = 0;
                    self.takeDisplay();
                    dirty = true;
                }
            };
            self.modprobeStep();
            if (self.screens_at) |at| if (nowMs() >= at) {
                self.screens_at = null;
                if (self.have_display) self.placeScreens();
            };
            if (self.login_retry_at) |at| if (nowMs() >= at) {
                self.startLogin();
                dirty = true;
            };
            if (self.display_retry_at) |at| if (nowMs() >= at) {
                self.takeDisplay();
                dirty = true;
            };
            if (self.quit) break;
            if (self.expireRenderHold(nowMs())) dirty = true;
            if (self.cursor_blink_due(now)) dirty = true;
            if (self.barDue()) dirty = true;
            if (self.powerDue(nowMs())) dirty = true;
            if (self.flip_retry_at) |at| if (nowMs() >= at) {
                self.flip_retry_at = null;
                dirty = true;
            };
            self.sessionCheck(nowMs(), &dirty);
            self.titleCheck(nowMs(), &dirty);
            if (self.commands_kill_at) |at| if (nowMs() >= at) {
                self.commands_kill_at = null;
                self.running.killEnded();
            };
            if (self.notice_until) |t| if (nowMs() >= t) {
                self.notice_until = null;
                self.markAll();
                dirty = true;
            };
            if (self.popup) |p| if (p.until) |t| if (nowMs() >= t) self.closePopup(&dirty);
            if (dirty) {
                self.record_changed = true;
                self.camera_changed = true;
            }
            // Sends what is left of a frame, or the next one when it is due.
            self.recordTick(nowMs());
            self.cameraTick(nowMs());
            if (dirty) self.draw(now);
            self.syncPower();
        }
    }

    fn ptyPollFd(self: *Console, now: i64) evdev.PollFd {
        if (self.pty_resume_at) |at| if (now >= at) {
            self.pty_resume_at = null;
        };
        return .{
            // Held by Scroll Lock, only what was typed still moves.
            .fd = if (self.login_running and self.pty_resume_at == null and (!self.output_held or self.outbox.pending())) self.pty.fd() else -1,
            .events = (if (self.output_held) @as(c_short, 0) else evdev.POLLIN) | (if (self.outbox.pending()) @as(c_short, evdev.POLLOUT) else 0),
            .revents = 0,
        };
    }

    fn timeoutMs(self: *const Console) c_int {
        var ms: i64 = -1;
        if (self.have_display and self.settings.cursor_blink) {
            ms = if (ms < 0) 500 else @min(ms, 500);
        }
        // The status bar shows the time to the minute: wake when it changes, and only while it is on screen.
        if (self.have_display and (self.bar_y != null or self.clockOverlayOn())) {
            const left = self.barTickMs() - @mod(wallMs(), self.barTickMs());
            ms = if (ms < 0) left else @min(ms, left);
        }
        if (self.have_display and self.settings.blank_timeout > 0 and !self.blanked) {
            const left = @max(0, self.last_input_ms + @as(i64, self.settings.blank_timeout) * 1000 - nowMs());
            ms = if (ms < 0) left else @min(ms, left);
        }
        if (self.bell_until) |t| {
            const left = @max(0, t - nowMs());
            ms = if (ms < 0) left else @min(ms, left);
        }
        var frame_due: ?i64 = null;
        if (self.recorder.active() and !self.recorder.pending()) {
            // Hidden or blank, only the time limit matters.
            frame_due = if (self.have_display and !self.blanked and self.hold_until == null)
                self.record_frame_at + @as(i64, if (self.record_changed) record.frame_ms else record.idle_frame_ms)
            else
                self.record_began + @as(i64, self.settings.record_max_minutes) * 60_000;
        }
        if (self.settings.record_max_minutes == 0 and !(self.have_display and !self.blanked and self.hold_until == null)) frame_due = null;
        // A frame stuck on its way must not put off the time limit.
        if (self.recorder.pending() and self.settings.record_max_minutes > 0) frame_due = self.record_began + @as(i64, self.settings.record_max_minutes) * 60_000;
        const camera_due: ?i64 = if (self.camera.active()) self.camera_frame_at + @as(i64, if (self.camera_changed) record.frame_ms else record.idle_frame_ms) else null;
        for ([_]?i64{ camera_due, self.session_check_at, self.display_retry_at, self.login_retry_at, self.hold_until, self.pty_resume_at, self.flip_retry_at, self.notice_until, self.hotplug_at, self.screens_at, self.modprobe_check_at, self.title_check_at, self.commands_kill_at, frame_due, if (self.popup) |p| p.until else null }) |deadline| {
            const left = @max(0, (deadline orelse continue) - nowMs());
            ms = if (ms < 0) left else @min(ms, left);
        }
        return @intCast(ms);
    }

    fn cursor_blink_due(self: *Console, now: i64) bool {
        _ = now;
        if (!self.have_display or !self.settings.cursor_blink) return false;
        // Toggled once per poll timeout; the timer runs only on the visible VT.
        var ts: Timespec = undefined;
        _ = clock_gettime(1, &ts);
        const ms = ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
        if (ms < self.next_blink) return false;
        self.next_blink = ms + 500;
        self.cursor_on = !self.cursor_on;
        return true;
    }

    fn handleSignals(self: *Console, dirty: *bool) void {
        var buf: [32]u8 = undefined;
        for (vtmod.drainSignals(self.sig_fd, &buf)) |s| {
            switch (s) {
                vtmod.SIGUSR1 => self.release(),
                vtmod.SIGUSR2 => {
                    self.onAcquire();
                    dirty.* = true;
                },
                vtmod.SIGCHLD => {
                    if (self.recorder.exited()) {
                        self.recordingFailed();
                        dirty.* = true;
                    }
                    for (&self.endings) |*e| _ = e.reap();
                    for (&self.followers) |*f| if (!f.alive()) {
                        _ = f.reap();
                    };
                    self.reapCommands(dirty);
                    if (self.login_running and self.pty.poll() != null) {
                        self.loginExited();
                        dirty.* = true;
                    }
                },
                else => self.quit = true, // TERM, INT, HUP
            }
        }
    }

    fn reloadConfig(self: *Console, dirty: *bool) void {
        var buf: [512]u8 align(4) = undefined;
        while (sys.read(self.conf_watch, &buf, buf.len) > 0) {}
        // The file may be there already by the time its directory is seen.
        if (self.conf_watch_parent) self.addConfigWatch(configtool.etcPath());
        // The strings of the old settings live in documents that loadSettings
        // frees, so keep copies of the ones compared below.
        const a = self.allocator;
        const old_font = a.dupe(u8, self.settings.font) catch return;
        defer a.free(old_font);
        const old_fallbacks = a.dupe(u8, self.settings.fallback_fonts) catch return;
        defer a.free(old_fallbacks);
        const old_bar = a.dupe(u8, self.settings.status_bar) catch return;
        defer a.free(old_bar);
        const old_size = self.settings.font_size;
        const old_scale = self.settings.scale;
        const old_padding = self.settings.padding;
        const old_max = .{ self.settings.max_columns, self.settings.max_rows };
        const old_mode = self.settings.mode;
        const old_separate = self.settings.separate_screens;
        const old_display = a.dupe(u8, self.settings.display) catch return;
        defer a.free(old_display);
        log.info("{s} changed; reading it again", .{configtool.etcPath()});
        self.loadSettings();
        self.syncClipboard();
        // Fonts and colours change on the next frame; `fallback` is read at start-up.
        const font_changed = !std.mem.eql(u8, old_font, self.settings.font) or
            !std.mem.eql(u8, old_fallbacks, self.settings.fallback_fonts) or
            old_size != self.settings.font_size or old_scale != self.settings.scale or
            old_padding != self.settings.padding or old_max[0] != self.settings.max_columns or old_max[1] != self.settings.max_rows or
            !std.mem.eql(u8, old_bar, self.settings.status_bar);
        if (font_changed) {
            if (self.have_display) {
                self.buildLayout() catch |e| {
                    log.err("cannot rebuild the layout after a font change: {s}", .{@errorName(e)});
                    return;
                };
                self.resizeTerminal();
            } else self.layout_stale = true;
        }
        // A different mode or connector is applied by taking the display again.
        // A screen's monitor is the other console's business.
        if (self.link < 0 and (self.have_display or self.lent) and
            (!std.meta.eql(old_mode, self.settings.mode) or !std.mem.eql(u8, old_display, self.settings.display) or old_separate != self.settings.separate_screens))
        {
            log.info("display settings changed; switching the display", .{});
            self.takeBackAll();
            self.lent = false;
            self.releaseDisplayResources();
            self.acquire();
        }
        self.applyTerminalLimits();
        // Only the defaults: what a program set (OSC 10, 11, 12) stays until it resets it.
        self.term.colors.background.default = termcore.glue.rgb(self.scheme.background);
        self.term.colors.foreground.default = termcore.glue.rgb(self.scheme.foreground);
        self.term.colors.palette.changeDefault(self.allocator, termcore.glue.palette(self.scheme)) catch {};
        self.term.colors.cursor.default = if (config.parseColor(self.settings.cursor_color)) |c| termcore.glue.rgb(c) else null;
        self.renderer.bold_bright = self.settings.bold_bright;
        if (self.have_input) self.input.setRepeat(self.settings.key_repeat_delay, self.settings.key_repeat_rate);
        if (!self.settings.mouse) self.pointer_visible = false;
        for (&self.damage) |*dm| dm.full = true;
        dirty.* = true;
    }

    /// Output of the program on the terminal. A picture sent by shared memory is opened by the
    /// terminal, which runs as root: with the file rights of the logged-in user (nobody at the prompt),
    /// a program cannot show a segment it could not read itself.
    fn feedPty(self: *Console, data: []const u8) void {
        const as = sys.enterFsUser(self.session_uid orelse 65534, if (self.session_uid != null) self.session_gid else 65534);
        defer sys.leaveFsUser(as);
        self.stream.nextSlice(data);
    }

    fn readPty(self: *Console, dirty: *bool) void {
        if (!self.login_running) return;
        var buf: [16384]u8 = undefined;
        var rounds: usize = 0;
        // Bounded, so a flood of output cannot starve the keyboard.
        while (rounds < 16) : (rounds += 1) {
            const n = self.pty.readSome(&buf) catch {
                // Nothing has the terminal open. Usually login has ended;
                // if it still runs, do not spin on the descriptor.
                if (self.pty.poll() != null) self.loginExited() else self.pty_resume_at = nowMs() + hangup_wait_ms;
                dirty.* = true;
                return;
            };
            if (n == 0) break;
            self.feedPty(buf[0..n]);
            dirty.* = true;
            // A program starting or ending writes, or is typed at: look once it has had time to.
            if (self.title_check_at == null) self.title_check_at = nowMs() + title_check_ms;
            // Whoever the login is now, look soon: at the prompt it is root's, after a login the user's.
            if (!self.session_known and self.session_check_at == null) self.session_check_at = nowMs() + session_check_ms;
        }
    }

    // ---- drawing ---------------------------------------------------------------------

    fn markRow(self: *Console, y: usize) void {
        for (&self.damage) |*dm| {
            if (dm.full) continue;
            if (dm.rows.items.len <= y) dm.rows.appendNTimes(self.allocator, false, y + 1 - dm.rows.items.len) catch {
                dm.full = true;
                continue;
            };
            dm.rows.items[y] = true;
        }
    }

    fn markAll(self: *Console) void {
        for (&self.damage) |*dm| dm.full = true;
    }

    fn draw(self: *Console, now: i64) void {
        _ = now;
        if (!self.have_display or self.hold_until != null) return;
        // Asleep, there is nothing to draw to; woken, the monitors come first.
        if (self.powered_off) {
            if (self.blanked and self.settings.blank_power_off) return;
            self.setMonitorPower(true);
        }
        self.state.update(self.allocator, &self.term) catch return;
        // A picture shown, moved or taken away changes no cell, so say so here.
        const gen = self.state.imagePlacementsGeneration();
        if (gen != self.image_gen) {
            self.image_gen = gen;
            self.markAll();
        }
        // The strip covers cells: when it appears or goes, redraw them.
        const sb_now = self.scrollbarState() != null;
        if (sb_now != self.sb_visible) {
            self.sb_visible = sb_now;
            self.markAll();
        }

        // What the renderer says changed, plus the cursor's old and new rows.
        // `partial` says that only the rows flagged changed.
        if (self.state.dirty == .full) {
            self.markAll();
        } else {
            const row_data = self.state.row_data.slice();
            for (row_data.items(.dirty), 0..) |d, y| if (d) self.markRow(y);
        }
        const cursor = self.cursorToDraw();
        // Only when the cursor changed (moved, hidden, blinked, restyled): a row marked on every call
        // made each finished flip ask for another frame, 60 a second, forever.
        const same_cursor = if (self.last_cursor) |lc| (if (cursor) |c| std.meta.eql(lc, c) else false) else cursor == null;
        if (!same_cursor) {
            if (self.last_cursor) |lc| self.markRow(lc.y);
            if (cursor) |c| self.markRow(c.y);
        }
        self.last_cursor = cursor;
        self.markPointerRows();
        // With a picture on screen every change redraws the whole frame: painting single rows around
        // a picture left black lines and pointer trails on real displays.
        if (self.images_shown) {
            for (self.damage) |dm| {
                if (!dm.full and std.mem.indexOfScalar(bool, dm.rows.items, true) != null) {
                    self.markAll();
                    break;
                }
            }
        }
        self.state.clean();

        // With the drop-down over it, the whole frame is painted: rows of two terminals overlap.
        if (self.drop_shown) self.markAll();
        if (self.flip_pending) return; // keep the damage; the flip event brings us back
        const dm = &self.damage[self.back];
        const any = dm.full or dm.bar or std.mem.indexOfScalar(bool, dm.rows.items, true) != null;
        if (!any) return;
        var frame_buffer = self.picture(self.back);
        const buf = &frame_buffer;

        if (self.blanked) {
            render.Renderer.fill(buf, 0, 0, buf.width, buf.height, 0);
            dm.full = false;
            dm.bar = false;
            @memset(dm.rows.items, false);
        } else if (dm.full) {
            self.useBackdrop(buf);
            self.renderer.drawMargins(buf, self.origin_y, self.rows, render.pack(self.state.colors.background));
            self.paintGrid(buf, if (self.drop_shown) null else cursor, null);
            self.paintDrop(buf);
        } else {
            // A row redrawn from its cells loses the picture under it: paint it again, in that row only.
            self.useBackdrop(buf);
            for (dm.rows.items, 0..) |d, y| {
                if (d and y < self.state.rows) self.paintGrid(buf, cursor, y);
            }
        }
        dm.full = false;
        dm.bar = false;
        @memset(dm.rows.items, false);
        if (!self.blanked) {
            self.drawStatusBar(buf);
            self.drawClockOverlay(buf);
            if (!self.drop_shown) self.drawScrollbar(buf);
            self.drawNotice(buf);
            if (self.help_open) self.drawHelp(buf);
            self.drawPopup(buf);
            if (self.bell_until != null) self.drawBellFrame(buf);
        }
        if (self.pointer_visible and !self.blanked) render.drawPointer(buf, @intCast(@max(0, self.pointer_x)), @intCast(@max(0, self.pointer_y)));

        {
            const t = nowMs();
            self.frames_drawn += 1;
            if (t - self.frames_since_ms >= 1000) {
                if (self.frames_since_ms != 0) log.debug("draw: {d} frame(s) in the last {d} ms", .{ self.frames_drawn, t - self.frames_since_ms });
                self.frames_drawn = 0;
                self.frames_since_ms = t;
            }
        }
        self.flip_number += 1;
        const sent = self.present(buf);
        if (sent.screens > 0) {
            self.flip_pending = true;
            self.flips_waiting = sent.screens;
        }
        if (!sent.refused) {
            self.flip_refusals = 0;
        } else {
            // Try again shortly, or the last output stays unseen until something changes; a display
            // that keeps refusing is left until something does.
            self.markAll();
            self.flip_refusals +|= 1;
            if (self.flip_refusals <= 10) self.flip_retry_at = nowMs() + 50;
        }
    }

    const Sent = struct { screens: u32 = 0, refused: bool = false };

    /// Shows the finished frame on every screen. Tests draw into memory, with no card to flip.
    fn present(self: *Console, buf: *const drm.Buffer) Sent {
        if (builtin.is_test and self.dev == null) return .{ .screens = 1 };
        var sent: Sent = .{};
        for (self.out.slice()) |*screen| {
            if (!screen.live) continue;
            if (self.dev.?.flip(&screen.out, buf, self.flip_number)) sent.screens += 1 else sent.refused = true;
        }
        return sent;
    }

    fn cursorToDraw(self: *const Console) ?render.Cursor {
        // In copy mode the cursor is the one the keys move: a block in the yellow of the palette.
        if (self.sel.copy_mode) return .{ .x = self.sel.x, .y = self.sel.y, .style = .block, .color = self.state.colors.palette[11] };
        const c = self.state.cursor;
        if (!c.visible) return null;
        const pos = c.viewport orelse return null;
        // Without the keyboard it is hollow and still.
        if (c.blinking and self.settings.cursor_blink and !self.cursor_on and self.focused) return null;
        return .{
            .x = pos.x,
            .y = pos.y,
            .style = if (!self.focused) .hollow else switch (c.visual_style) {
                .block => .block,
                .block_hollow => .hollow,
                .bar => .bar,
                .underline => .underline,
            },
            .color = self.state.colors.cursor orelse self.state.colors.foreground,
        };
    }

    fn markPointerRows(self: *Console) void {
        // Nothing to do while the pointer is where it was drawn: marking its rows on every call made each
        // finished flip ask for another frame.
        const at: ?[2]i64 = if (self.pointer_visible) .{ self.pointer_x, self.pointer_y } else null;
        if (std.meta.eql(at, self.pointer_marked)) return;
        self.pointer_marked = at;
        if (self.pointer_shown_rows) |r| {
            var y = r[0];
            while (y <= r[1]) : (y += 1) self.markRow(y);
        }
        if (!self.pointer_visible) {
            self.pointer_shown_rows = null;
            if (self.pointer_in_margin) self.markAll();
            self.pointer_in_margin = false;
            return;
        }
        const cell_h = self.renderer.cell_h;
        const top = @as(u32, @intCast(@max(0, self.pointer_y)));
        // The pointer is drawn into the frame and taken out by drawing what is under it again. Rows do that
        // for the cells; the margins above and below the grid (padding, a screen not a whole number of
        // rows high) are only painted by a full redraw, so one that touched them needs one to go.
        const grid_top = self.origin_y;
        const grid_bottom = self.origin_y + @as(u32, self.rows) * cell_h;
        const in_margin = top < grid_top or @min(top + render.pointer_h, self.out.height()) > grid_bottom;
        if (in_margin or self.pointer_in_margin) self.markAll();
        self.pointer_in_margin = in_margin;
        const first = (top -| self.origin_y) / cell_h;
        const last = @min(@as(u32, self.rows) - 1, (top + render.pointer_h -| self.origin_y) / cell_h);
        self.pointer_shown_rows = .{ @min(first, last), last };
        var y = first;
        while (y <= last) : (y += 1) self.markRow(y);
    }

    // ---- input ---------------------------------------------------------------------

    fn handleInput(self: *Console, ev: evdev.Event, dirty: *bool) void {
        switch (ev) {
            .key => {},
            else => if (!self.settings.mouse) return,
        }
        switch (ev) {
            .button => |b| {
                const bit = @as(u8, 1) << @intCast(b.code & 7);
                if (b.pressed) self.buttons_down |= bit else self.buttons_down &= ~bit;
                // A click says where the keyboard is wanted; it is not passed on.
                if (self.parked) {
                    if (b.pressed) {
                        self.unpark();
                        dirty.* = true;
                    }
                    return;
                }
            },
            .wheel => if (self.parked) return,
            else => {},
        }
        self.last_input_ms = nowMs();
        if (self.link < 0 and self.anyScreens()) self.tellActivity();
        // With the keyboard at another screen, this one only wakes: nothing is held back.
        if (self.link < 0 and self.focus != 0) {
            if (self.blanked) {
                self.blanked = false;
                self.markAll();
                dirty.* = true;
            }
            switch (ev) {
                .key => |k| self.handleKey(k.code, k.value, dirty),
                else => _ = screens.send(self.followers[self.focus - 1].sock, .{ .pointer = .{ .event = ev, .shift = self.shiftHeld(), .ctrl = self.ctrlHeld(), .alt = self.altHeld() } }, null),
            }
            return;
        }
        // The first input after a blank only wakes the screen; it is not typed. Letting go of a key
        // (Shift+F2's own, to begin with) does not wake it, and the decoder still hears of every key,
        // so a modifier is neither left stuck nor lost.
        if (self.blanked) {
            const wakes = switch (ev) {
                .key => |k| k.value == 1,
                .button => |b| b.pressed,
                else => true,
            };
            switch (ev) {
                .key => |k| _ = self.decoder.feed(k.code, k.value),
                else => {},
            }
            if (wakes) {
                self.blanked = false;
                self.markAll();
                dirty.* = true;
            }
            return;
        }
        switch (ev) {
            .key => |k| self.handleKey(k.code, k.value, dirty),
            .motion => |m| {
                self.pointer_visible = true;
                const wanted_x = self.pointer_x +| m.dx;
                self.pointer_x = std.math.clamp(wanted_x, 0, @as(i32, @intCast(self.out.width())) - 1);
                self.pointer_y = std.math.clamp(self.pointer_y + m.dy, 0, @as(i32, @intCast(self.out.height())) - 1);
                // Parked, the pointer only moves: it takes a click or a key to say where typing goes.
                if (self.parked) {
                    dirty.* = true;
                    return;
                }
                self.pointerMoved(dirty);
                self.pushEdge(wanted_x -| self.pointer_x);
            },
            .position => |p| {
                self.pointer_visible = true;
                self.pointer_x = @intCast(@as(u32, p.x) * (self.out.width() - 1) / 65535);
                self.pointer_y = @intCast(@as(u32, p.y) * (self.out.height() - 1) / 65535);
                if (self.parked) {
                    dirty.* = true;
                    return;
                }
                self.pointerMoved(dirty);
            },
            .button => |b| self.handleButton(b.code, b.pressed, dirty),
            .wheel => |w| {
                if (self.term.flags.mouse_event != .none) {
                    var i: i32 = 0;
                    while (i < @abs(w)) : (i += 1) self.sendMouse(.press, if (w > 0) .four else .five);
                } else {
                    self.term.scrollViewport(.{ .delta = -@as(isize, w) * 3 });
                    dirty.* = true;
                }
            },
        }
    }

    /// With nothing on the screen only switching away works: nobody should
    /// type at a prompt they cannot see.
    fn handleBlindInput(self: *Console, ev: evdev.Event) void {
        switch (ev) {
            .key => |k| {
                const decoded = self.decoder.feed(k.code, k.value);
                if (kbd.vtSwitch(&decoded)) |n| self.vtdev.activate(n);
            },
            else => {},
        }
    }

    fn setOutputHeld(self: *Console, held: bool) void {
        self.output_held = held;
        kbd.setScrollLockLed(self.vtdev.fd, held);
        self.markAll(); // the HELD mark comes or goes
    }

    /// What the kernel does for this key on its own console, which no longer sees the keyboard here:
    /// ask init to reboot (SIGINT), or with `kernel.ctrl-alt-del` set, restart at once.
    fn ctrlAltDel(self: *Console) void {
        if (sysctlNumber(self.allocator, "/proc/sys/kernel/ctrl-alt-del", 0) != 0) {
            std.os.linux.sync();
            _ = std.os.linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
            return;
        }
        const pid = sysctlNumber(self.allocator, "/proc/sys/kernel/cad_pid", 1);
        log.info("Ctrl+Alt+Del: asking process {d} to reboot", .{pid});
        if (pid > 0) _ = std.os.linux.kill(pid, .INT);
    }

    fn sysctlNumber(allocator: std.mem.Allocator, path: []const u8, otherwise: i32) i32 {
        const text = sys.readFile(allocator, path, 32) catch return otherwise;
        defer allocator.free(text);
        return std.fmt.parseInt(i32, std.mem.trim(u8, text, " \n"), 10) catch otherwise;
    }

    fn handleKey(self: *Console, code: u16, value: i32, dirty: *bool) void {
        const ev = self.decoder.feed(code, value);
        // The pointer hides again on the next key press.
        if (ev.action == .press and self.pointer_visible) {
            self.pointer_visible = false;
            dirty.* = true;
        }
        if (self.screenKey(code, &ev, dirty)) return;
        if (kbd.vtSwitch(&ev)) |n| {
            self.vtdev.activate(n);
            return;
        }
        if (ev.action != .release) if (self.decoder.consoleKey(code)) |key| {
            if (ev.action == .press) switch (key) {
                .vt => |n| self.vtdev.activate(n),
                .previous_vt, .next_vt => if (self.vtdev.neighbour(key == .next_vt)) |n| self.vtdev.activate(n),
                .hold => self.setOutputHeld(!self.output_held),
                .boot => {
                    log.info("boot key: code {d}, keymap table {d}, ctrl {}, alt {}", .{ code, self.decoder.state(0xff), ev.ctrl, ev.alt });
                    self.boot_key(self);
                },
            };
            return;
        };
        self.handleDecoded(code, ev, dirty);
    }

    /// A key that is this console's to deal with.
    fn handleDecoded(self: *Console, code: u16, ev: kbd.Event, dirty: *bool) void {
        // The kernel's keys above still work while a shortcut is being read.
        if (self.captureKey(code, &ev)) return;
        // The box about a failed command closes on Esc or Enter; other keys are typed as ever, since
        // it can appear while something is being written.
        if (self.popup != null and ev.action == .press and boxes.closesPopup(code)) return self.closePopup(dirty);
        var bound = self.settings.binds.match(code, ev.unshifted, ev.ctrl, ev.shift, ev.alt, ev.super);
        // With one screen there is nowhere to go: the key is the program's.
        if (bound == .next_screen) bound = null;
        // A command's key comes before the console's own: whoever set it meant it.
        if (!self.help_open and !self.sel.copy_mode) if (self.settings.commands.match(code, ev.unshifted, ev.ctrl, ev.shift, ev.alt, ev.super)) |command| {
            if (ev.action == .press) {
                self.runCommand(&command);
                dirty.* = true;
            }
            return;
        };
        // These two work over the help box and in copy mode.
        if (ev.action == .press and bound == .screenshot and self.have_display) {
            self.takeScreenshot();
            dirty.* = true;
            return;
        }
        if (bound == .drop_down and !self.help_open) {
            if (ev.action == .press) self.drop_toggle = true;
            return;
        }
        if (bound == .webcam and !self.help_open) {
            if (ev.action == .press) {
                self.toggleWebcam();
                dirty.* = true;
            }
            return;
        }
        if (bound == .record and !self.help_open) {
            if (ev.action == .press) {
                self.toggleRecording();
                dirty.* = true;
            }
            return;
        }
        if (ev.action == .press and bound == .blank) {
            self.blanked = true;
            self.markAll();
            dirty.* = true;
            return;
        }
        // The help box takes the next key that is not a modifier, and keeps it from the shell.
        if (self.help_open) {
            if (ev.action == .press and !isModifierKey(code)) self.setHelp(false, dirty);
            return;
        }
        if (self.sel.copy_mode) {
            if (ev.action != .release and !isModifierKey(code)) self.copyModeKey(select.usCode(code, ev.unshifted), ev.shift, dirty);
            return;
        }
        // A bound key never reaches the program, its repeats and release included.
        if (bound) |action| {
            const press = ev.action == .press;
            switch (action) {
                .copy => if (press) self.copySelection(),
                .paste => if (press) self.pasteClipboard(),
                .copy_mode => if (press) self.copyModeStart(dirty),
                .help => if (press) self.setHelp(true, dirty),
                .scroll_up, .scroll_down, .scroll_top, .scroll_bottom => if (ev.action != .release) {
                    const page = @as(isize, self.rows) - 1;
                    self.term.scrollViewport(switch (action) {
                        .scroll_up => .{ .delta = -page },
                        .scroll_down => .{ .delta = page },
                        .scroll_top => .top,
                        else => .bottom,
                    });
                    dirty.* = true;
                },
                // Dealt with before this, when there is another screen.
                .screenshot, .blank, .record, .webcam, .drop_down, .next_screen => {},
            }
            return;
        }
        if (!self.login_running) return;

        var event: vt.input.KeyEvent = .{
            .action = switch (ev.action) {
                .press => .press,
                .repeat => .repeat,
                .release => .release,
            },
            .key = termcore.keymap.fromEvdev(code),
            .mods = .{ .shift = ev.shift, .ctrl = ev.ctrl, .alt = ev.alt, .super = ev.super, .caps_lock = ev.caps_lock, .num_lock = ev.num_lock },
            .utf8 = if (ev.action == .release) "" else ev.textSlice(),
            .unshifted_codepoint = ev.unshifted,
        };
        if (event.utf8.len > 0 and ev.shift) event.consumed_mods = .{ .shift = true };
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const opts = vt.input.KeyEncodeOptions.fromTerminal(&self.term);
        vt.input.encodeKey(&w, event, opts) catch return;
        const out = keycompat.translate(self.key_profile, w.buffered());
        // Typing returns to the newest line; a key that sends nothing, or Shift or Ctrl alone, does not.
        if (out.len > 0 and ev.action != .release and !isModifierKey(code)) self.term.scrollViewport(.bottom);
        if (out.len > 0) {
            // Typing ends a hold, unlike on the kernel's console: Scroll Lock is easily hit by
            // accident, not every keyboard shows it, and a held screen looks like a hung one.
            if (self.output_held and ev.action == .press and !isModifierKey(code)) self.setOutputHeld(false);
            self.send(&.{out});
        }
        dirty.* = true;
    }

    // ---- the drop-down terminal ----------------------------------------------------

    fn swapDrop(self: *Console) void {
        const pane = &(self.drop orelse return);
        inline for (@typeInfo(Pane).@"struct".field_names) |name| std.mem.swap(@FieldType(Pane, name), &@field(self, name), &@field(pane, name));
        self.in_drop = !self.in_drop;
    }

    /// Where keys and the mouse go while the drop-down is shown. `leaveDrop` undoes it.
    fn enterDrop(self: *Console) void {
        if (self.drop_shown and !self.in_drop) self.swapDrop();
    }

    fn leaveDrop(self: *Console) void {
        if (self.in_drop) self.swapDrop();
    }

    fn dropRows(self: *const Console, of: u16) u16 {
        const rows: u32 = @as(u32, of) * self.settings.drop_down_height / 100;
        return @intCast(std.math.clamp(rows, 1, @max(1, of)));
    }

    /// Does what a key asked for and what the drop-down's own end calls for.
    fn settleDrop(self: *Console, dirty: *bool) void {
        if (self.drop_ended) {
            self.drop_ended = false;
            self.closeDrop();
            dirty.* = true;
        }
        if (!self.drop_toggle) return;
        self.drop_toggle = false;
        dirty.* = true;
        if (self.drop_shown) {
            self.drop_shown = false;
        } else if (self.drop == null) {
            self.openDrop();
        } else self.drop_shown = true;
        self.markAll();
    }

    /// A login for who is already logged in here: `login -f`, which asks for no password.
    fn openDrop(self: *Console) void {
        const uid = self.session_uid orelse return self.say("log in to use the drop-down terminal");
        const pw = std.c.getpwuid(uid) orelse return self.say("drop-down: your user has no passwd entry");
        const name = std.mem.span(pw.name orelse return);
        const configured = self.allocator.dupeSentinel(u8, self.settings.login_program, 0) catch return;
        defer self.allocator.free(configured);
        const path: [:0]const u8 = if (configured.len > 0 and sys.exists(configured)) configured else for (login_paths) |p| {
            if (sys.exists(p)) break p;
        } else return self.say("drop-down: no login program found");
        self.startDrop(path, &.{ "login", "-p", "-f", name }) catch |e| {
            log.warn("drop-down terminal not started: {s}", .{@errorName(e)});
            self.say("drop-down terminal not started");
        };
    }

    fn startDrop(self: *Console, path: [:0]const u8, argv: []const [:0]const u8) !void {
        const rows = self.dropRows(self.rows);
        const cols = self.cols;
        self.drop = .{ .rows = rows, .cols = cols };
        self.swapDrop();
        errdefer {
            self.swapDrop();
            self.drop = null;
        }
        self.term = try self.newTerminal();
        self.attachStream();
        errdefer self.deinitTerminal();
        var term_buf: [80]u8 = undefined;
        var colorterm_buf: [40]u8 = undefined;
        var env_buf: [2][:0]const u8 = undefined;
        var env_len: usize = 0;
        env_buf[env_len] = envLine(&term_buf, "TERM={s}", .{terminfo.choose(self.settings.term)}) orelse "TERM=xterm-256color";
        env_len += 1;
        if (self.settings.colorterm.len > 0) {
            env_buf[env_len] = envLine(&colorterm_buf, "COLORTERM={s}", .{self.settings.colorterm}) orelse "COLORTERM=truecolor";
            env_len += 1;
        }
        var failure: c_int = 0;
        self.pty = try Pty.spawn(self.allocator, .{ .failure_errno = &failure, .path = path, .argv = argv, .env = env_buf[0..env_len], .size = self.ptySize() });
        self.login_running = true;
        log.info("drop-down terminal started, pid {d}", .{self.pty.pid});
        self.swapDrop();
        self.drop_shown = true;
    }

    fn closeDrop(self: *Console) void {
        self.leaveDrop();
        if (self.drop == null) return;
        self.swapDrop();
        self.pty.deinit();
        self.outbox.deinit(self.allocator);
        self.deinitTerminal();
        // The LED is the console's own again.
        self.output_held = false;
        self.swapDrop();
        self.drop = null;
        self.drop_shown = false;
        self.markAll();
    }

    /// The drop-down follows the grid when the font or the screen changes.
    fn resizeDrop(self: *Console) void {
        if (self.drop == null or self.in_drop) return;
        const rows = self.dropRows(self.rows);
        const cols = self.cols;
        self.swapDrop();
        defer self.swapDrop();
        self.rows = rows;
        self.cols = cols;
        self.resizeTerminal();
    }

    /// Over the top rows of the console's own terminal, with a line under it.
    fn paintDrop(self: *Console, buf: *const drm.Buffer) void {
        if (!self.drop_shown or self.in_drop) return;
        self.swapDrop();
        defer self.swapDrop();
        self.state.update(self.allocator, &self.term) catch return;
        const bg = render.pack(self.state.colors.background);
        const height = @as(u32, self.rows) * self.renderer.cell_h;
        const width = @as(u32, self.cols) * self.renderer.cell_w;
        render.Renderer.fill(buf, self.origin_x, self.origin_y, width, height, bg);
        self.paintGrid(buf, self.cursorToDraw(), null);
        render.Renderer.fill(buf, self.origin_x, self.origin_y + height, width, @max(2, self.renderer.cell_h / 8), render.pack(self.state.colors.foreground));
        self.state.clean();
    }

    // ---- keyboard copy mode ---------------------------------------------------------

    fn copyModeStart(self: *Console, dirty: *bool) void {
        // The render state is brought up to date here: output since the last frame is not in it yet.
        self.state.update(self.allocator, &self.term) catch {};
        const c = self.state.cursor.viewport;
        self.sel.start(&self.term, if (c) |at| .{ .x = at.x, .y = at.y } else null);
        self.markAll();
        dirty.* = true;
    }

    fn copyModeKey(self: *Console, code: u16, shift: bool, dirty: *bool) void {
        dirty.* = true;
        switch (self.sel.key(&self.term, code, shift)) {
            .stay => {},
            .copy => {
                self.copySelection();
                self.sel.end(&self.term);
            },
            .leave => self.sel.end(&self.term),
        }
        self.markAll();
    }

    fn pasteText(self: *Console, text: []const u8) void {
        if (text.len == 0 or !self.login_running) return;
        const copy = self.allocator.dupe(u8, text) catch return;
        defer {
            std.crypto.secureZero(u8, copy);
            self.allocator.free(copy);
        }
        const opts = vt.input.PasteOptions.fromTerminal(&self.term);
        const parts = vt.input.encodePaste(copy, opts);
        self.send(&parts);
        self.term.scrollViewport(.bottom);
    }

    /// The cell under the pointer.
    fn cellAt(self: *const Console) view.Cell {
        return view.cellAt(self.frame(), self.pointer_x, self.pointer_y);
    }

    fn sendMouse(self: *Console, action: vt.input.MouseAction, button: ?vt.input.MouseButton) void {
        if (!self.login_running) return;
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const MouseSize = @FieldType(vt.input.MouseEncodeOptions, "size");
        const size: MouseSize = .{
            .screen = .{ .width = self.out.width(), .height = self.out.height() },
            .cell = .{ .width = self.renderer.cell_w, .height = self.renderer.cell_h },
            // What is really left below and right of the grid: the status bar makes top and bottom differ.
            .padding = .{
                .top = self.origin_y,
                .bottom = self.out.height() -| self.origin_y -| self.rows * self.renderer.cell_h,
                .right = self.out.width() -| self.origin_x -| self.cols * self.renderer.cell_w,
                .left = self.origin_x,
            },
        };
        var opts = vt.input.MouseEncodeOptions.fromTerminal(&self.term, size);
        opts.any_button_pressed = self.selecting;
        opts.last_cell = &self.mouse_cell;
        vt.input.encodeMouse(&w, .{
            .action = action,
            .button = button,
            .mods = .{ .shift = self.shiftHeld(), .ctrl = self.ctrlHeld(), .alt = self.altHeld() },
            .pos = .{ .x = @floatFromInt(self.pointer_x), .y = @floatFromInt(self.pointer_y) },
        }, opts) catch return;
        self.send(&.{w.buffered()});
    }

    fn pointerMoved(self: *Console, dirty: *bool) void {
        dirty.* = true;
        if (self.sb_dragging) return self.dragScrollbar();
        const shift = self.shiftHeld();
        if (self.term.flags.mouse_event != .none and !shift) {
            if (self.term.flags.mouse_event == .any or (self.term.flags.mouse_event == .button and self.selecting))
                self.sendMouse(.motion, if (self.selecting) self.held_button else null);
            return;
        }
        if (!self.selecting) return;
        const cell = self.cellAt();
        self.sel.drag(&self.term, cell.col, cell.row, self.altHeld());
    }

    fn setHelp(self: *Console, open: bool, dirty: *bool) void {
        self.help_open = open;
        self.markAll(); // closing needs the cells back, and opening is drawn over a clean frame
        dirty.* = true;
    }

    /// Pictures made of placeholder cells (unicode placeholders) are drawn from the cells, so they need
    /// the whole screen redrawn. An ordinary placement (icat) is not one: asking the iterator for any
    /// placement at all said yes whenever a picture was on screen, and every blink or keystroke then
    /// redrew the screen and the picture.
    fn hasPlaceholderImages(self: *const Console) bool {
        const it = self.state.imagePlacementIterator();
        for (it.rows) |runs| if (runs.items.len > 0) return true;
        return false;
    }

    /// Pictures the terminal was asked to show (the kitty graphics protocol: `icat`, `kitten icat`),
    /// above the text, in the order of their z-index. The grid's pixel rectangle clips them.
    /// Makes the screen-sized copy of `background-image` when the setting, who set it, the screen or
    /// the background colour has changed. A file that cannot be used is tried once, then left.
    fn updateBackdrop(self: *Console) void {
        const path = self.settings.background_image;
        const w = self.out.width();
        const h = self.out.height();
        const color = render.pack(termcore.glue.rgb(self.scheme.background));
        var made: u64 = 0;
        if (path.len > 0 and w > 0 and h > 0) {
            var hash = std.hash.Wyhash.init(0);
            hash.update(path);
            const uid: i64 = if (self.settings.background_from_user) self.session_uid orelse -1 else -1;
            hash.update(std.mem.asBytes(&[_]i64{ uid, w, h, color, self.settings.background_opacity }));
            made = hash.final() | 1;
        }
        if (made == self.backdrop_made) return;
        self.dropBackdrop();
        self.backdrop_made = made;
        if (made == 0) return;
        self.startWallpaper(path, w, h, color) catch |e| {
            log.warn("background-image {s}: not used ({s})", .{ path, @errorName(e) });
            return;
        };
        if (self.wallpaper.wait(self.wallpaper_wait)) self.takeWallpaper();
    }

    fn startWallpaper(self: *Console, path: []const u8, w: u32, h: u32, color: u32) !void {
        var job: wallpaper.Job = .{ .path = path, .width = w, .height = h, .color = color, .opacity = self.settings.background_opacity };
        if (self.settings.background_from_user) if (self.session_uid) |u| {
            const pw = std.c.getpwuid(u) orelse return error.UnknownUser;
            job.uid = u;
            job.gid = pw.gid;
            if (pw.dir) |dir| job.home = std.mem.span(dir);
        };
        self.wallpaper_began = nowMs();
        try self.wallpaper.start(self.allocator, job);
    }

    /// The child making the picture has finished.
    fn takeWallpaper(self: *Console) void {
        const path = self.settings.background_image;
        const color = self.wallpaper.color;
        var why: [64]u8 = @splat(0);
        const pixels = self.wallpaper.take(self.allocator, &why) catch |e| {
            log.warn("background-image {s}: not used ({s})", .{ path, if (e == error.NotUsed) std.mem.sliceTo(&why, 0) else @errorName(e) });
            return;
        };
        self.backdrop.drop(self.allocator);
        self.backdrop = .{ .pixels = pixels, .color = color };
        log.info("background-image {s}: ready after {d} ms", .{ path, nowMs() - self.wallpaper_began });
    }

    fn dropBackdrop(self: *Console) void {
        self.wallpaper.cancel();
        self.backdrop.drop(self.allocator);
        self.renderer.backdrop = null;
    }

    // ---- monitor power ---------------------------------------------------------

    /// Sleeps the monitors once the black frame is up, and wakes them when it is over.
    fn syncPower(self: *Console) void {
        const off = self.have_display and self.blanked and self.settings.blank_power_off;
        if (off == self.powered_off) return;
        if (off and self.flip_pending) return; // the flip event brings us back
        self.setMonitorPower(!off);
    }

    fn setMonitorPower(self: *Console, on: bool) void {
        if (on != self.powered_off) return;
        self.powered_off = !on;
        log.debug("monitors: {s}", .{if (on) "on" else "off"});
        if (self.dev) |*d| for (self.out.slice()) |*screen| {
            if (screen.live and !d.setPower(screen.out.connector_id, on)) log.info("the monitor cannot be switched {s} (errno {d})", .{ if (on) "on" else "off", d.last_errno });
        };
        if (!on) return;
        self.markAll();
        if (self.hotplug_missed) {
            self.hotplug_missed = false;
            self.hotplug_at = nowMs();
        }
    }

    /// Puts the picture behind this frame, if it is to have it.
    fn useBackdrop(self: *Console, buf: *const drm.Buffer) void {
        self.updateBackdrop();
        self.renderer.backdrop = self.backdrop.behind(buf, render.pack(self.state.colors.background));
    }

    /// The cells and the pictures, for the whole grid or one row of it. A picture with a negative
    /// z-index goes under the text, one far below zero also under cells with a background of their own.
    fn paintGrid(self: *Console, buf: *const drm.Buffer, cursor: ?render.Cursor, only_row: ?usize) void {
        // A background picture is a layer under the cells too.
        var under = self.renderer.backdrop != null;
        var it = self.state.imagePlacementIterator();
        while (it.next()) |p| {
            if (p.layer != .above_text) under = true;
        }
        const first = only_row orelse 0;
        const end = if (only_row) |r| r + 1 else self.state.rows;
        if (!under) {
            for (first..end) |y| self.renderer.drawRow(buf, self.origin_x, self.origin_y, &self.state, y, cursor);
            return self.drawImages(buf, only_row, null);
        }
        const layers = [_]struct { render.Renderer.Pass, vt.RenderState.ImageLayer }{
            .{ .base, .below_background },
            .{ .backgrounds, .below_text },
            .{ .text, .above_text },
        };
        for (layers) |layer| {
            for (first..end) |y| self.renderer.drawRowPass(buf, self.origin_x, self.origin_y, &self.state, y, cursor, layer[0]);
            self.drawImages(buf, only_row, layer[1]);
        }
    }

    /// The pictures of one layer, or with none given all of them, lowest first.
    fn below(_: void, a: vt.RenderState.ImagePlacement, b: vt.RenderState.ImagePlacement) bool {
        if (a.layer != b.layer) return @backingInt(a.layer) < @backingInt(b.layer);
        return a.z < b.z;
    }

    /// With more placements than a frame draws, the ones that would be on top are kept.
    fn keepTopmost(list: []vt.RenderState.ImagePlacement, n: *usize, p: vt.RenderState.ImagePlacement) void {
        if (n.* < list.len) {
            list[n.*] = p;
            n.* += 1;
            return;
        }
        var lowest: usize = 0;
        for (list, 0..) |q, i| if (below({}, q, list[lowest])) {
            lowest = i;
        };
        if (below({}, list[lowest], p)) list[lowest] = p;
    }

    fn drawImages(self: *Console, buf: *const drm.Buffer, only_row: ?usize, layer: ?vt.RenderState.ImageLayer) void {
        var list: [max_images]vt.RenderState.ImagePlacement = undefined;
        var n: usize = 0;
        var it = self.state.imagePlacementIterator();
        while (it.next()) |p| keepTopmost(&list, &n, p);
        self.images_shown = n > 0;
        if (n == 0) return;
        std.mem.sort(vt.RenderState.ImagePlacement, list[0..n], {}, below);
        const storage = &self.term.screens.active.kitty_images;
        // With a row given, only that row's pixels are painted: the rest of the picture stays as it is.
        const clip: render.Clip = if (only_row) |r|
            .{ .x = self.origin_x, .y = self.origin_y + @as(u32, @intCast(r)) * self.renderer.cell_h, .w = @as(u32, self.cols) * self.renderer.cell_w, .h = self.renderer.cell_h }
        else
            .{ .x = self.origin_x, .y = self.origin_y, .w = @as(u32, self.cols) * self.renderer.cell_w, .h = @as(u32, self.rows) * self.renderer.cell_h };
        for (list[0..n]) |p| {
            if (layer) |l| if (p.layer != l) continue;
            const img = storage.imageById(p.image_id) orelse continue;
            const bytes = switch (img.data) {
                .complete => |d| d,
                .pending => continue,
            };
            const format: render.PixelFormat = switch (img.format) {
                .rgb => .rgb,
                .rgba => .rgba,
                .gray => .gray,
                .gray_alpha => .gray_alpha,
                .png => continue, // decoded to RGBA before it is stored
            };
            const dx = @as(i32, @intCast(self.origin_x)) + p.x * @as(i32, @intCast(self.renderer.cell_w)) + @as(i32, @intCast(p.offset_x));
            const dy = @as(i32, @intCast(self.origin_y)) + p.y * @as(i32, @intCast(self.renderer.cell_h)) + @as(i32, @intCast(p.offset_y));
            const sw = if (p.source_width == 0) img.width else p.source_width;
            const sh = if (p.source_height == 0) img.height else p.source_height;
            render.drawImage(buf, clip, dx, dy, p.width, p.height, bytes, format, img.width, img.height, p.source_x, p.source_y, sw, sh);
        }
    }

    /// Everything on the screen but the pointer and the overlays: the margins, the cells, pictures, the
    /// status bar and the scroll bar.
    fn paintScene(self: *Console, buf: *const drm.Buffer) void {
        self.useBackdrop(buf);
        self.renderer.drawMargins(buf, self.origin_y, self.rows, render.pack(self.state.colors.background));
        const cursor = self.cursorToDraw();
        self.paintGrid(buf, if (self.drop_shown) null else cursor, null);
        self.paintDrop(buf);
        self.drawStatusBar(buf);
        self.drawClockOverlay(buf);
        self.drawScrollbar(buf);
    }

    /// Saves the screen as a PNG in `screenshot-dir`, and flashes the frame to say so.
    fn takeScreenshot(self: *Console) void {
        const inside = self.in_drop;
        if (inside) self.swapDrop();
        defer if (inside) self.swapDrop();
        // One a second at most, so a held or tapped key cannot fill the disk.
        const now = nowMs();
        if (self.last_shot_at != 0 and now - self.last_shot_at < screenshot_gap_ms) return;
        // With nobody logged in the picture would be root's and anyone at the keyboard could make it:
        // only where the administrator said to put them.
        if (self.session_uid == null and (self.settings.screenshot_dir.len == 0 or self.settings.screenshot_dir[0] == '~')) {
            self.say("screenshot: log in first, or set screenshot-dir");
            return;
        }
        self.last_shot_at = now;
        // With a user logged in the picture is theirs: saved in their directory, with their rights.
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        var home: ?[]const u8 = null;
        var gid: u32 = 0;
        if (self.session_uid) |u| if (std.c.getpwuid(u)) |pw| {
            gid = pw.gid;
            if (pw.dir) |d| {
                const text = std.mem.span(d);
                if (text.len > 0 and text.len < home_buf.len) {
                    @memcpy(home_buf[0..text.len], text);
                    home = home_buf[0..text.len];
                }
            }
        };
        // A user's session with no home to be found: writing as root where their settings say is no answer.
        if (home == null and self.session_uid != null) {
            log.warn("screenshot: user {d} has no passwd entry; none taken", .{self.session_uid.?});
            return self.say("screenshot: no passwd entry or home directory for your user");
        }
        const as_user: ?sys.FsUser = if (home != null) sys.enterFsUser(self.session_uid.?, gid) else null;
        defer if (as_user) |s| sys.leaveFsUser(s);
        const dir = saveDir(&dir_buf, self.settings.screenshot_dir, home, "Pictures") orelse return self.say("screenshot: the directory path is too long");
        self.saveScreenshot(dir);
    }

    fn saveScreenshot(self: *Console, dir: []const u8) void {
        const a = self.allocator;
        const w = self.out.width();
        const h = self.out.height();
        if (w == 0 or h == 0) return;
        const bytes = a.alignedAlloc(u8, .fromByteUnits(4096), @as(usize, w) * h * 4) catch return self.say("screenshot: out of memory");
        defer a.free(bytes);
        const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = w * 4, .size = bytes.len, .width = w, .height = h, .pixels = bytes };
        self.state.update(a, &self.term) catch return self.say("screenshot: cannot render the screen");
        self.paintScene(&buf);
        const rgb = a.alloc(u8, @as(usize, w) * h * 3) catch return self.say("screenshot: out of memory");
        defer a.free(rgb);
        var o: usize = 0;
        for (0..h) |y| for (buf.row(@intCast(y))) |px| {
            rgb[o] = @truncate(px >> 16);
            rgb[o + 1] = @truncate(px >> 8);
            rgb[o + 2] = @truncate(px);
            o += 3;
        };
        const png = png_mod.encodeRgb(a, w, h, rgb) catch |e| {
            log.warn("screenshot: cannot encode ({s})", .{@errorName(e)});
            return self.say("screenshot: could not encode the picture");
        };
        defer a.free(png);

        var host: [65]u8 = undefined;
        const t = status.now(&host, self.vt_num, .{});
        var n: u32 = 1;
        while (n < 100) : (n += 1) {
            var name: [std.fs.max_path_bytes]u8 = undefined;
            const path = if (n == 1)
                std.fmt.bufPrint(&name, "{s}/dkconsole-tty{d}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}.png", .{ dir, self.vt_num, t.year, t.month, t.day, t.hour, t.minute, t.second }) catch return self.say("screenshot: the directory path is too long")
            else
                std.fmt.bufPrint(&name, "{s}/dkconsole-tty{d}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{d}.png", .{ dir, self.vt_num, t.year, t.month, t.day, t.hour, t.minute, t.second, n }) catch return self.say("screenshot: the directory path is too long");
            if (sys.writePrivateFile(path, png)) {
                log.info("screenshot saved: {s} ({d}x{d})", .{ path, w, h });
                @memcpy(self.last_shot[0..path.len], path);
                self.last_shot_len = path.len;
                self.bell_until = nowMs() + 150; // a flash, so you know it happened
                self.markAll();
                return;
            } else |e| switch (e) {
                error.Exists => continue,
                else => {
                    log.warn("screenshot: cannot write in {s} ({s})", .{ dir, @errorName(e) });
                    return self.say(if (e == error.AccessDenied) "screenshot: no permission to write in the screenshot directory" else "screenshot: could not write the file (does the directory exist? is the disk full?)");
                },
            }
        }
    }

    // ---- recording --------------------------------------------------------------------

    fn say(self: *Console, text: []const u8) void {
        log.info("{s}", .{text});
        self.notice = text;
        self.notice_until = nowMs() + notice_ms;
        self.markAll();
    }

    fn toggleRecording(self: *Console) void {
        if (self.recorder.active()) return self.stopRecording("recording saved");
        const ffmpeg = self.ffmpeg orelse return self.say("recording needs ffmpeg");
        // Only inside a login: a recording started at the prompt would take in whoever logs in next.
        if (!self.session_known) return self.say("log in to record");
        const w = self.out.width();
        const h = self.out.height();
        if (!self.have_display or w == 0 or h == 0) return;

        const uid = self.session_uid orelse 0;
        const pw = std.c.getpwuid(uid) orelse return self.say("cannot record: no passwd entry");
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const home_text = if (pw.dir) |d| std.mem.span(d) else "";
        if (home_text.len == 0 or home_text.len >= home_buf.len) return self.say("cannot record: no home directory");
        @memcpy(home_buf[0..home_text.len], home_text);
        const home = home_buf[0..home_text.len];
        const gid: u32 = pw.gid;

        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = path: {
            // Looked at with the user's rights, as ffmpeg will write.
            const saved = sys.enterFsUser(uid, gid);
            defer sys.leaveFsUser(saved);
            const dir = saveDir(&dir_buf, self.settings.record_dir, home, "Videos") orelse return self.say("cannot record: the directory path is too long");
            break :path self.freeVideoName(&path_buf, dir) orelse return self.say("cannot record: no free file name");
        };

        // Room for another ending when this one stops.
        for (&self.endings) |*e| _ = e.reap();
        for (&self.endings) |*e| {
            if (e.pid <= 0) break;
        } else self.endings[0].kill();

        const audio = record.audioFor(self.settings.record_audio, uid);
        self.recorder.start(self.allocator, .{ .ffmpeg = ffmpeg, .out = path, .width = w, .height = h, .uid = uid, .gid = gid, .audio = audio, .audio_group = if (audio != null) record.audioGroup(pw.name, gid) else null }) catch
            return self.say("cannot start ffmpeg (out of memory, or no more processes)");
        log.info("recording to {s}", .{path});
        self.record_began = nowMs();
        self.record_frame_at = 0;
        self.record_changed = true;
        self.notice_until = null;
        self.markAll();
    }

    fn freeVideoName(self: *const Console, buf: []u8, dir: []const u8) ?[:0]const u8 {
        var host: [65]u8 = undefined;
        const t = status.now(&host, self.vt_num, .{});
        var n: u32 = 1;
        while (n < 100) : (n += 1) {
            var suffix_buf: [8]u8 = undefined;
            const suffix = if (n == 1) "" else std.fmt.bufPrint(&suffix_buf, "-{d}", .{n}) catch return null;
            const path = std.fmt.bufPrintSentinel(buf, "{s}/dkconsole-tty{d}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}{s}.mkv", .{ dir, self.vt_num, t.year, t.month, t.day, t.hour, t.minute, t.second, suffix }, 0) catch return null;
            if (!sys.exists(path)) return path;
        }
        return null;
    }

    fn stopRecording(self: *Console, why: []const u8) void {
        if (!self.recorder.active()) return;
        const ending = self.recorder.stop(self.allocator);
        for (&self.endings) |*e| if (e.pid <= 0) {
            e.* = ending;
            break;
        };
        self.say(why);
    }

    /// ffmpeg went by itself: no room, no such directory, or killed.
    fn recordingFailed(self: *Console) void {
        var said: [400]u8 = undefined;
        const text = self.recorder.said(&said);
        self.stopRecording(record.reason(text) orelse "recording failed (see the log)");
    }

    /// Sends the next frame when one is due. Nothing is recorded while another VT is shown or the
    /// screen is blank: the video holds the last picture.
    fn recordTick(self: *Console, now: i64) void {
        if (!self.recorder.active()) return;
        if (self.settings.record_max_minutes > 0 and now - self.record_began >= @as(i64, self.settings.record_max_minutes) * 60_000) return self.stopRecording("recording saved (time limit)");
        if (self.recorder.pending()) {
            if (!self.recorder.send()) self.recordingFailed();
            return;
        }
        if (!self.have_display or self.blanked or self.hold_until != null) return;
        if (self.out.width() != self.recorder.width or self.out.height() != self.recorder.height)
            return self.stopRecording("recording saved (the screen changed)");
        const wait: i64 = if (self.record_changed) record.frame_ms else record.idle_frame_ms;
        if (now - self.record_frame_at < wait) return;
        const w = self.recorder.width;
        const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = w * 4, .size = self.recorder.frame.len, .width = w, .height = self.recorder.height, .pixels = self.recorder.frame };
        self.state.update(self.allocator, &self.term) catch return;
        self.paintCapture(&buf);
        self.recorder.sent = 0;
        self.record_frame_at = now;
        self.record_changed = false;
        if (!self.recorder.send()) self.recordingFailed();
    }

    /// What a video or the webcam shows: the screen, without the marks that are for its user.
    fn paintCapture(self: *Console, buf: *const drm.Buffer) void {
        self.paintScene(buf);
        if (self.help_open) self.drawHelp(buf);
        self.drawPopup(buf);
        if (self.pointer_visible) render.drawPointer(buf, @intCast(@max(0, self.pointer_x)), @intCast(@max(0, self.pointer_y)));
    }

    // ---- the webcam -------------------------------------------------------------------

    fn toggleWebcam(self: *Console) void {
        if (self.camera.active()) return self.stopWebcam("webcam off");
        self.startWebcam();
    }

    fn startWebcam(self: *Console) void {
        // A test reads the real user's settings, webcam-autostart among them: it must not open their camera.
        if (builtin.is_test) return;
        // The picture is the first screen's.
        if (self.link >= 0) return self.say("webcam: use the first screen");
        // Only inside a login, as a recording is.
        if (!self.session_known) return self.say("log in to use the webcam");
        if (self.out.width() == 0 or self.out.height() == 0) return;
        if (self.modprobe_pid > 0) return self.say("webcam: the module is still loading");
        self.openCamera(true);
    }

    /// Opens the loopback device. With `may_load` and `webcam-load-module`, a missing module starts
    /// modprobe, and the camera is opened again when it has finished (`modprobeStep`): the console
    /// does not wait for it.
    fn openCamera(self: *Console, may_load: bool) void {
        self.camera.start(self.allocator, self.settings.webcam_device, self.out.width(), self.out.height()) catch |e| {
            if (e == error.NoModule and may_load and self.settings.webcam_load_module) {
                log.info("webcam: v4l2loopback is not loaded; running modprobe (webcam-load-module)", .{});
                if (webcam.startModprobe()) |pid| {
                    self.modprobe_pid = pid;
                    self.modprobe_until = nowMs() + modprobe_limit_ms;
                    self.modprobe_check_at = nowMs() + 50;
                    return self.say("webcam: loading the module...");
                }
                log.warn("webcam: modprobe v4l2loopback could not be started", .{});
            }
            log.warn("webcam: not started: {s}", .{@errorName(e)});
            return self.say(switch (e) {
                error.NoModule => "webcam: v4l2loopback is not loaded; install it, then modprobe v4l2loopback exclusive_caps=1",
                error.NoDevice => "webcam: v4l2loopback is loaded but has no device; modprobe it with devices=4",
                error.Missing => "webcam: webcam-device does not exist",
                error.NotLoopback => "webcam: webcam-device is not a v4l2loopback device",
                error.Denied => "webcam: no permission to open the loopback device",
                error.Busy => "webcam: every loopback device is in use (another tty's webcam, or a reader at another size)",
                error.Failed => "webcam: could not be started (see the log)",
            });
        };
        self.camera_frame_at = 0;
        self.camera_changed = true;
        self.say("webcam on");
    }

    /// The modprobe started by `openCamera`: when it has ended, try the camera again.
    fn modprobeStep(self: *Console) void {
        const at = self.modprobe_check_at orelse return;
        const now = nowMs();
        if (now < at) return;
        const done = webcam.modprobeDone(self.modprobe_pid, now >= self.modprobe_until) orelse {
            self.modprobe_check_at = now + 50;
            return;
        };
        self.modprobe_pid = 0;
        self.modprobe_check_at = null;
        if (!done) {
            log.warn("webcam: modprobe v4l2loopback failed", .{});
            return self.say("webcam: modprobe v4l2loopback failed");
        }
        // The user may have moved on while it ran.
        if (self.camera.active() or self.link >= 0 or !self.session_known) return;
        self.openCamera(false);
    }

    fn stopWebcam(self: *Console, why: []const u8) void {
        if (!self.camera.active()) return;
        self.camera.stop(self.allocator);
        self.say(why);
    }

    /// Sends the next frame when one is due. Unlike a recording it goes on while another VT is
    /// shown: whatever reads the camera may well be over there.
    fn cameraTick(self: *Console, now: i64) void {
        if (!self.camera.active()) return;
        if (self.out.width() & ~@as(u32, 1) != self.camera.width or self.out.height() != self.camera.height)
            return self.stopWebcam("webcam off (the screen changed)");
        const wait: i64 = if (self.camera_changed) record.frame_ms else record.idle_frame_ms;
        if (now - self.camera_frame_at < wait) return;
        self.camera_frame_at = now;
        // Blank or held, the picture stays as it was.
        const still = (self.blanked and self.have_display) or self.hold_until != null;
        const sent = if (still) self.camera.write() else sent: {
            const w = self.camera.width;
            const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = w * 4, .size = self.camera.picture.len, .width = w, .height = self.camera.height, .pixels = self.camera.picture };
            self.state.update(self.allocator, &self.term) catch return;
            self.paintCapture(&buf);
            self.camera_changed = false;
            break :sent self.camera.send();
        };
        if (!sent) self.stopWebcam("the webcam has gone");
    }

    /// The mark that says the screen is being recorded, or what just happened to a recording. On
    /// the screen only, not in the video.
    fn drawNotice(self: *Console, buf: *const drm.Buffer) void {
        const recording = self.recorder.active();
        // The bar says CAM; without that, a mark here does.
        const camera = self.camera.active() and (self.bar_y == null or (std.mem.indexOf(u8, self.settings.status_left, "{camera}") == null and std.mem.indexOf(u8, self.settings.status_right, "{camera}") == null));
        if (!recording and !camera and self.notice_until == null and !self.parked and !self.output_held) return;
        var text_buf: [48]u8 = undefined;
        const text = std.fmt.bufPrint(&text_buf, " {s} ", .{if (self.output_held)
            "HELD: type or press Scroll Lock"
        else if (recording)
            if (self.recorder.audio) "REC+MIC" else "REC"
        else if (self.parked)
            "keyboard off: click or next-screen key"
        else if (self.notice_until != null)
            self.notice
        else
            "CAM"}) catch return;
        const len: u32 = @intCast(@min(text.len, self.cols));
        // Below the corner clock when that has the top right.
        const down: u32 = if (std.mem.eql(u8, self.settings.clock_overlay, "top-right")) self.renderer.cell_h else 0;
        const bg: u32 = if (recording) 0xC00000 else render.pack(self.state.colors.foreground);
        const fg: u32 = if (recording) 0xFFFFFF else render.pack(self.state.colors.background);
        self.renderer.drawText(buf, self.origin_x, self.origin_y + down, self.cols - len, len, text, fg, bg);
    }

    fn drawBellFrame(self: *Console, buf: *const drm.Buffer) void {
        const t: u32 = @max(4, self.renderer.cell_w / 2);
        const fg = render.pack(self.state.colors.foreground);
        render.Renderer.fill(buf, 0, 0, buf.width, t, fg);
        render.Renderer.fill(buf, 0, buf.height -| t, buf.width, t, fg);
        render.Renderer.fill(buf, 0, 0, t, buf.height, fg);
        render.Renderer.fill(buf, buf.width -| t, 0, t, buf.height, fg);
    }

    /// The idle time ran out, or the bell frame has been up long enough.
    fn powerDue(self: *Console, now: i64) bool {
        var due = false;
        // Before the display check: left set on a hidden VT, an elapsed bell makes every poll return at once.
        if (self.bell_until) |t| if (now >= t) {
            self.bell_until = null;
            if (self.have_display) {
                self.markAll();
                due = true;
            }
        };
        if (!self.have_display) return false;
        if (self.settings.blank_timeout > 0 and !self.blanked and now - self.last_input_ms >= @as(i64, self.settings.blank_timeout) * 1000) {
            self.blanked = true;
            self.markAll();
            due = true;
        }
        return due;
    }

    fn drawHelp(self: *Console, buf: *const drm.Buffer) void {
        // Colors unless NO_COLOR is set to something (https://no-color.org).
        const color = if (sys.env("NO_COLOR")) |v| v.len == 0 else true;
        boxes.drawHelp(self.frame(), buf, .{ .record = self.ffmpeg != null, .webcam = true, .screens = self.link >= 0 or self.anyScreens() }, color);
    }

    // ---- reading a key for the settings menu --------------------------------------------

    /// `ESC _ dkconsole;capture ESC \` asks for the next key to be named to the program instead of
    /// being acted on, so that the menu can fill in a shortcut by having it pressed.
    fn onUnknownSequence(handler: *vt.TerminalStream.Handler, seq: vt.TerminalStream.Handler.UnknownSequence) void {
        const self = fromHandler(handler);
        const data = switch (seq) {
            .apc => |s| s.content,
            else => return,
        };
        if (std.mem.eql(u8, data, "dkconsole;capture")) {
            self.capture_until = nowMs() + capture_ms;
            self.send(&.{"\x1b_dkconsole;capture;ready\x1b\\"});
        } else if (std.mem.eql(u8, data, "dkconsole;capture;off")) {
            self.capture_until = null;
        }
    }

    /// True if the key was for whoever asked to be told it.
    fn captureKey(self: *Console, code: u16, ev: *const kbd.Event) bool {
        if (self.captured_code == code) {
            if (ev.action == .release) self.captured_code = null;
            if (ev.action != .press) return true;
        }
        const until = self.capture_until orelse return false;
        if (nowMs() >= until) {
            self.capture_until = null;
            return false;
        }
        if (ev.action != .press or isModifierKey(code)) return false;
        self.capture_until = null;
        self.captured_code = code;
        var buf: [48]u8 = undefined;
        const combo: binds.Combo = .{ .code = binds.keyOf(code, ev.unshifted), .ctrl = ev.ctrl, .shift = ev.shift, .alt = ev.alt, .super = ev.super };
        // An empty name: a key that cannot be bound.
        const name = binds.nameCombo(&buf, combo) orelse "";
        self.send(&.{ "\x1b_dkconsole;key;", name, "\x1b\\" });
        return true;
    }

    // ---- the user's commands ------------------------------------------------------------

    fn runCommand(self: *Console, command: *const commands.Command) void {
        // Only inside a login: at the prompt there is nobody to run it as, or to type it for.
        if (!self.session_known) return self.say("log in to use commands");
        if (command.kind == .type) {
            if (!self.login_running) return;
            self.send(&.{ command.text, "\r" });
            self.term.scrollViewport(.bottom);
            return;
        }
        if (command.kind == .app) return self.runApp(command.text);
        if (self.running.run(command.text, self.session_uid orelse 0, self.settings.term, null)) |why|
            return self.showPopup("Command not run", command.text, why, "");
        log.info("started: {s}", .{command.text});
    }

    /// One at a time; its key again goes back to it.
    fn runApp(self: *Console, line: []const u8) void {
        if (self.app_pid > 0 and self.running.has(self.app_pid)) return self.vtdev.activate(self.app_vt);
        const refuse = "App not started";
        // A second screen has no say over the VT.
        if (self.link >= 0) return self.showPopup(refuse, line, "start it from the first screen", "");
        if (std.c.geteuid() != 0) return self.showPopup(refuse, line, "the console is not running as root", "");
        const uid = self.session_uid orelse return self.say("log in to use commands");
        const pw = std.c.getpwuid(uid) orelse return self.showPopup(refuse, line, "your user has no passwd entry", "");
        const name = std.mem.span(pw.name orelse return);
        const vt_num = self.vtdev.spare() orelse return self.showPopup(refuse, line, "there is no free tty", "");
        const slot = self.running.free() orelse return self.showPopup(refuse, line, "four commands are still running", "");
        app.start(slot, line, name, vt_num) catch return self.showPopup(refuse, line, "it could not be started", "");
        self.app_pid = slot.pid;
        self.app_vt = vt_num;
        log.info("started on tty{d}: {s}", .{ vt_num, line });
        self.vtdev.activate(vt_num);
    }

    /// Back to the console when the program has gone, unless the user is elsewhere by now.
    fn appEnded(self: *Console) void {
        if (self.app_pid <= 0 or self.running.has(self.app_pid)) return;
        self.app_pid = -1;
        if (self.vtdev.activeNum() == self.app_vt) self.vtdev.activate(self.vt_num);
    }

    fn reapCommands(self: *Console, dirty: *bool) void {
        var why: [64]u8 = undefined;
        while (self.running.failure(&why)) |failed| {
            log.warn("command {s}: {s}", .{ failed.command, failed.why });
            self.showPopup("Command failed", failed.command, failed.why, failed.said);
            dirty.* = true;
        }
        self.appEnded();
    }

    /// Logout, or the console stopping: nothing a command started outlives the session.
    fn endCommands(self: *Console) void {
        self.running.end();
        if (self.running.leaving()) self.commands_kill_at = nowMs() + command_grace_ms;
        self.popup = null;
    }

    fn showPopup(self: *Console, title: []const u8, command: []const u8, why: []const u8, said: []const u8) void {
        self.popup = .make(title, command, why, said);
        self.markAll();
    }

    fn closePopup(self: *Console, dirty: *bool) void {
        self.popup = null;
        self.markAll();
        dirty.* = true;
    }

    fn drawPopup(self: *Console, buf: *const drm.Buffer) void {
        if (self.popup) |*p| p.draw(self.frame(), buf, nowMs());
    }

    fn handleButton(self: *Console, code: u16, pressed: bool, dirty: *bool) void {
        dirty.* = true;
        if (self.popup != null and pressed) return self.closePopup(dirty);
        if (self.help_open) {
            if (pressed) self.setHelp(false, dirty);
            return;
        }
        const button: vt.input.MouseButton = switch (code) {
            evdev.BTN_LEFT => .left,
            evdev.BTN_RIGHT => .right,
            evdev.BTN_MIDDLE => .middle,
            else => return,
        };
        // The scroll bar takes the left button before a program's mouse reporting or a selection does.
        if (button == .left) {
            if (!pressed and self.sb_dragging) {
                self.sb_dragging = false;
                return;
            }
            if (pressed and self.onScrollbar(self.pointer_x, self.pointer_y)) {
                self.sb_dragging = true;
                self.dragScrollbar();
                return;
            }
        }
        const shift = self.shiftHeld();
        if (self.term.flags.mouse_event != .none and !shift) {
            self.selecting = pressed;
            if (pressed) self.held_button = button;
            self.sendMouse(if (pressed) .press else .release, button);
            return;
        }
        if (button == .middle) {
            if (pressed) self.pasteClipboard();
            return;
        }
        // Right click copies what is selected: drag with the left button, then click the right.
        if (button == .right) {
            if (pressed) self.copySelection();
            return;
        }
        if (button != .left) return;
        if (pressed) {
            const cell = self.cellAt();
            if (self.sel.press(&self.term, cell.col, cell.row)) self.selecting = true;
        } else {
            self.selecting = false;
            // Selecting copies, within this console (SPEC.md 5.11).
            if (self.sel.release(&self.term)) self.copySelection();
        }
    }

    fn copySelection(self: *Console) void {
        const text = select.text(self.allocator, &self.term) orelse return;
        defer self.allocator.free(text);
        self.copyText(text);
    }
};

// ---- tests ------------------------------------------------------------------------

/// A console with a terminal and no kernel devices. Its "login" is /bin/true.
fn testConsole(a: std.mem.Allocator) !*Console {
    const c = try a.create(Console);
    errdefer a.destroy(c);
    c.* = .{ .allocator = a, .vt_num = 1 };
    c.settings = config.Settings.resolve(.{}, 1);
    c.settings.login_program = "/bin/true";
    // `-p` is for login; the shells some tests run in its place need not know it.
    c.settings.login_preserve_env = false;
    c.settings.issue_file = "";
    // The tests' arithmetic is for 8x16 cells and no bar, whatever the shipped defaults are.
    c.settings.status_bar = "off";
    c.settings.font_size = 16;
    // A picture is waited for, however slow the machine running the tests.
    c.wallpaper_wait = 30_000;
    c.scheme = termcore.schemes.scheme("campbell");
    c.renderer.cell_w = 8;
    c.renderer.cell_h = 16;
    try c.setupTerminal();
    return c;
}

fn destroyTestConsole(c: *Console) void {
    const a = c.allocator;
    c.dropBackdrop();
    c.pty.deinit();
    c.outbox.deinit(a);
    c.primary.deinit(a);
    c.fonts.deinit(a);
    if (c.docs_loaded) {
        c.etc_doc.deinit();
        c.defs_doc.deinit();
    }
    if (c.user_loaded) c.user_doc.deinit();
    for (&c.damage) |*d| d.rows.deinit(a);
    c.deinitTerminal();
    a.destroy(c);
}

fn screenHas(c: *Console, needle: []const u8) !bool {
    const text = try c.term.plainString(std.testing.allocator);
    defer std.testing.allocator.free(text);
    return std.mem.indexOf(u8, text, needle) != null;
}

test "nothing of a session survives logout" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    const background = c.term.colors.background.get();
    const foreground = c.term.colors.foreground.get();

    // Output, a clipboard write, then the alternate screen with modes, black
    // on black, and a synchronized update left open.
    c.settings.osc52 = true;
    c.stream.nextSlice("TOPSECRET-FIRST-USER\r\n");
    c.stream.nextSlice("\x1b]52;c;aHVudGVyMi1jbGlwYm9hcmQ=\x07");
    try std.testing.expectEqualStrings("hunter2-clipboard", c.primary.items);
    c.stream.nextSlice("\x1b[?1049h\x1b[?2004h\x1b[?1000h\x1b]11;#000000\x07\x1b]10;#000000\x07\x1b[?2026h");
    try std.testing.expect(c.hold_until != null);
    c.selecting = true;
    c.pointer_visible = true;

    c.loginExited();

    try std.testing.expectEqual(@as(usize, 0), c.primary.items.len);
    try std.testing.expect(c.hold_until == null and !c.selecting and !c.pointer_visible);
    try std.testing.expect(!c.term.modes.get(.bracketed_paste));
    try std.testing.expectEqual(@as(@TypeOf(c.term.flags.mouse_event), .none), c.term.flags.mouse_event);
    try std.testing.expectEqual(background, c.term.colors.background.get());
    try std.testing.expectEqual(foreground, c.term.colors.foreground.get());
    try std.testing.expect(!try screenHas(c, "TOPSECRET"));
    c.stream.nextSlice("\x1b[?1049l");
    try std.testing.expect(!try screenHas(c, "TOPSECRET"));
}

test "a display that cannot be taken is retried, then given up" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var waited: i64 = 0;
    for (display_retry_ms) |wait| {
        const before = nowMs();
        c.displayFailed();
        try std.testing.expect(!c.quit and !c.use_fallback);
        try std.testing.expect(c.display_retry_at.? >= before + wait);
        try std.testing.expect(c.timeoutMs() > wait - 50 and c.timeoutMs() <= wait);
        waited += wait;
    }
    try std.testing.expect(waited < 5000);
    c.displayFailed();
    try std.testing.expect(c.quit and c.use_fallback);
}

test "a login that cannot start is retried, then the fallback takes over" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.settings.login_program = "/etc/hostname"; // exists, cannot be run
    var tries: u32 = 1;
    c.startLogin();
    while (!c.quit) : (tries += 1) {
        try std.testing.expect(!c.login_running);
        try std.testing.expect(c.login_retry_at != null);
        try std.testing.expect(c.timeoutMs() > login_retry_ms - 500 and c.timeoutMs() <= login_retry_ms);
        c.startLogin();
    }
    try std.testing.expect(c.use_fallback);
    try std.testing.expectEqual(@as(u32, max_login_failures), tries);
    try std.testing.expect(try screenHas(c, "cannot start login"));
}

test "a login that keeps ending at once leads to the fallback" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.startLogin();
    var exits: u32 = 0;
    while (!c.quit and exits < 20) : (exits += 1) {
        if (!c.login_running) c.startLogin();
        c.loginExited();
    }
    try std.testing.expect(c.use_fallback);
    try std.testing.expectEqual(@as(u32, max_login_failures), exits);
}

test "a login that lasted clears the failure count" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.login_failures = max_login_failures - 1;
    c.login_started_at = nowMs() - quick_login_ms - 1;
    c.loginExited();
    try std.testing.expect(!c.quit);
    try std.testing.expectEqual(@as(u32, 0), c.login_failures);
    try std.testing.expect(c.login_running);
}

test "a render hold that is never released runs out" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    const before = nowMs();
    c.stream.nextSlice("\x1b[?2026h");
    const deadline = c.hold_until.?;
    try std.testing.expect(deadline >= before + render_hold_ms);
    try std.testing.expect(c.timeoutMs() > render_hold_ms - 500 and c.timeoutMs() <= render_hold_ms);
    try std.testing.expect(!c.expireRenderHold(deadline - 1));
    try std.testing.expect(c.expireRenderHold(deadline));
    try std.testing.expect(c.hold_until == null);
    try std.testing.expect(!c.term.modes.get(.synchronized_output));
    // Released in time, there is nothing to expire.
    c.stream.nextSlice("\x1b[?2026h\x1b[?2026l");
    try std.testing.expect(c.hold_until == null);
}

test "the session's user is who logged in, not whoever takes the terminal later" {
    // login still root at its prompt; then the shell it starts; root logging in; a login that
    // becomes the shell itself (the user's, or root's), whatever that shell's children are.
    try std.testing.expectEqual(@as(?u32, null), Console.loginUser(0, false, null));
    try std.testing.expectEqual(@as(?u32, 1000), Console.loginUser(0, false, 1000));
    try std.testing.expectEqual(@as(?u32, 0), Console.loginUser(0, false, 0));
    try std.testing.expectEqual(@as(?u32, 1000), Console.loginUser(1000, true, 1001));
    try std.testing.expectEqual(@as(?u32, 0), Console.loginUser(0, true, 1000));
    // The shell login starts need not lead a session: shadow's does not. A child that is not
    // root's is the user's.
    if (std.c.getuid() == 0) return;
    var child = try Pty.spawn(std.testing.allocator, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-c", "sleep 5 & wait" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .size = .{ .cols = 80, .rows = 24 },
    });
    defer child.deinit();
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 200_000_000 }, null);
    try std.testing.expectEqual(@as(?u32, std.c.getuid()), sys.shellChildUid(std.testing.allocator, child.pid));
    try std.testing.expect(!sys.isLoginShell(std.testing.allocator, child.pid));
}

test "root's login is a session too" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.pty = try Pty.spawn(std.testing.allocator, .{
        .path = "/bin/sh",
        .argv = &.{ "-sh", "-c", "sleep 5" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .size = .{ .cols = 80, .rows = 24 },
    });
    c.login_running = true;
    c.session_check_at = 0;
    var dirty = false;
    c.sessionCheck(nowMs(), &dirty);
    // Whoever runs the tests, root among them.
    try std.testing.expectEqual(@as(?u32, std.c.getuid()), c.session_uid);
}

test "a monitor stays with its screen when another is unplugged" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    const port = struct {
        fn screen(n: u32) drm.Screen {
            var out = std.mem.zeroes(drm.Output);
            out.connector_type = 11;
            out.connector_type_id = n;
            return .{ .out = out, .x = 0, .y = 0 };
        }
    }.screen;
    const key = struct {
        fn of(n: u32) u32 {
            return 11 << 16 | n;
        }
    }.of;
    c.home_port = key(1);
    // Screens running for ports 2 and 3; any descriptor makes one "alive".
    c.followers[0] = .{ .sock = 1000, .port = key(2) };
    c.followers[1] = .{ .sock = 1001, .port = key(3) };
    defer c.followers = @splat(.{});
    try std.testing.expectEqual(@as(?usize, 1), c.screenFor(key(3)));
    try std.testing.expectEqual(@as(?usize, 2), c.screenFor(key(4)));
    // Our own monitor wherever it is listed; without it, one nobody is using.
    try std.testing.expectEqual(@as(usize, 1), c.ownMonitor(&.{ port(2), port(1) }));
    try std.testing.expectEqual(@as(usize, 1), c.ownMonitor(&.{ port(2), port(4) }));
}

test "when the screen being typed at ends, the next keys go nowhere" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.keymap = kbd.Keymap.init(c.allocator);
    defer c.keymap.deinit();
    c.decoder = kbd.Decoder.init(&c.keymap);
    c.parked = true;
    var dirty = false;
    var ev = std.mem.zeroes(kbd.Event);
    ev.action = .press;
    ev.code = 30;
    ev.unshifted = 'a';
    try std.testing.expect(c.screenKey(30, &ev, &dirty));
    try std.testing.expect(c.parked);
    // A click says where the keyboard is wanted.
    c.handleInput(.{ .button = .{ .code = evdev.BTN_LEFT, .pressed = true } }, &dirty);
    try std.testing.expect(!c.parked and c.focused);
}

test "a login that became the user's shell gives them their settings once" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    if (std.c.getuid() == 0) return error.SkipZigTest;
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.pty = try Pty.spawn(std.testing.allocator, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-c", "sleep 5" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .size = .{ .cols = 80, .rows = 24 },
    });
    c.login_running = true;
    try std.testing.expect(c.session_uid == null);
    c.session_check_at = 0;
    var dirty = false;
    c.sessionCheck(nowMs(), &dirty);
    try std.testing.expectEqual(@as(?u32, std.c.getuid()), c.session_uid);
    try std.testing.expect(c.session_known and c.session_check_at == null);
}

test "a hung-up terminal with a running program does not spin the loop" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.pty = try Pty.spawn(std.testing.allocator, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-c", "exec <&- >&- 2>&-; sleep 0.5; echo back >/dev/tty; sleep 5" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .size = .{ .cols = 80, .rows = 24 },
    });
    c.login_running = true;
    // The process is this user's, as it would be after a login: nothing to reload.
    c.session_uid = std.c.getuid();

    // The loop's own calls, for a second.
    var wakes: u32 = 0;
    var dirty = false;
    const end = nowMs() + 1000;
    while (nowMs() < end) {
        var fds = [1]evdev.PollFd{c.ptyPollFd(nowMs())};
        const wait = c.timeoutMs();
        _ = poll(&fds, 1, if (wait < 0 or wait > 100) 100 else wait);
        if (fds[0].revents != 0) c.readPty(&dirty);
        c.sessionCheck(nowMs(), &dirty);
        c.titleCheck(nowMs(), &dirty);
        wakes += 1;
    }
    try std.testing.expect(wakes < 100);
    try std.testing.expect(c.login_running);
    // What the program wrote after reopening the terminal still arrived.
    try std.testing.expect(try screenHas(c, "back"));
}

test "{title} is the program's title, else its name, and empty at the prompt" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.pty = try Pty.spawn(std.testing.allocator, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-c", "read x; printf '\\033]0;my title\\007'; read x" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .size = .{ .cols = 80, .rows = 24 },
    });
    c.login_running = true;
    // Nothing is named before a login.
    try std.testing.expect(!c.refreshTitle());
    c.session_uid = std.c.getuid();
    const deadline = nowMs() + 5000;
    var dirty = false;
    while (nowMs() < deadline and c.title_len == 0) {
        _ = c.refreshTitle();
        _ = poll(&[0]evdev.PollFd{}, 0, 10);
    }
    // /bin/sh's name, whichever shell it is.
    try std.testing.expect(c.title_len > 0 and !std.mem.eql(u8, c.title_buf[0..c.title_len], "my title"));
    c.send(&.{"\n"});
    while (nowMs() < deadline and !std.mem.eql(u8, c.title_buf[0..c.title_len], "my title")) {
        var fds = [1]evdev.PollFd{c.ptyPollFd(nowMs())};
        _ = poll(&fds, 1, 50);
        if (fds[0].revents != 0) c.readPty(&dirty);
        c.titleCheck(nowMs(), &dirty);
    }
    try std.testing.expectEqualStrings("my title", c.title_buf[0..c.title_len]);
    // A title left by a program no longer in front is not shown.
    c.title_pgrp += 1;
    try std.testing.expect(c.refreshTitle());
    try std.testing.expect(!std.mem.eql(u8, c.title_buf[0..c.title_len], "my title"));
}

/// A screen of `w` by `h` pixels, as far as laying out text goes.
fn setTestOutput(c: *Console, w: u16, h: u16) void {
    c.out = .{ .w = w, .h = h, .fb_w = w, .fb_h = h };
}

test "a minute passing redraws the status bar, not the screen" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 1024, 768);
    c.settings.status_bar = "top";
    try c.buildLayout();
    c.have_display = true;
    defer c.have_display = false;
    for (&c.damage) |*dm| dm.full = false;
    try std.testing.expect(c.barDue()); // the first reading of the clock
    for (&c.damage) |*dm| {
        try std.testing.expect(dm.bar);
        try std.testing.expect(!dm.full);
        try std.testing.expect(std.mem.indexOfScalar(bool, dm.rows.items, true) == null);
    }
    try std.testing.expect(!c.barDue()); // the same minute: nothing more to do
}

test "the status bar takes one row and sits outside the terminal" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 1920, 1080);
    try c.buildLayout();
    const rows = c.rows;
    const origin = c.origin_y;
    try std.testing.expect(c.bar_y == null);

    c.settings.status_bar = "top";
    try c.buildLayout();
    try std.testing.expectEqual(rows - 1, c.rows);
    try std.testing.expectEqual(c.bar_y.? + c.renderer.cell_h, c.origin_y);
    try std.testing.expectEqual(origin, c.bar_y.?);

    c.settings.status_bar = "bottom";
    try c.buildLayout();
    try std.testing.expectEqual(rows - 1, c.rows);
    try std.testing.expectEqual(origin, c.origin_y);
    try std.testing.expectEqual(c.origin_y + @as(u32, c.rows) * c.renderer.cell_h, c.bar_y.?);

    // A screen with no row to spare has no bar.
    c.settings.status_bar = "top";
    setTestOutput(c, 640, 5 * 16);
    try c.buildLayout();
    try std.testing.expect(c.bar_y == null);
}

test "a pointer over the margin below the grid is taken out by a full redraw" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 390); // 24 rows of 16 and 6 spare pixels
    try c.buildLayout();
    c.damage[0].full = false;
    c.damage[1].full = false;
    c.pointer_visible = true;
    c.pointer_x = 10;
    c.pointer_y = 100; // over the grid: rows only
    c.markPointerRows();
    try std.testing.expect(!c.damage[0].full);
    c.pointer_y = 386; // over the margin
    c.markPointerRows();
    try std.testing.expect(c.damage[0].full and c.damage[1].full);
    // On its way out of the margin the last frame with the pointer there is cleaned too.
    c.damage[0].full = false;
    c.damage[1].full = false;
    c.pointer_y = 100;
    c.markPointerRows();
    try std.testing.expect(c.damage[0].full);
    c.damage[0].full = false;
    c.markPointerRows();
    try std.testing.expect(!c.damage[0].full);
}

test "the status bar keeps a cell clear at both ends" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    c.settings.status_bar = "top";
    c.settings.status_left = "HHHHHHHH";
    c.settings.status_right = "PM";
    c.settings.status_foreground = "#ffffff";
    c.settings.status_background = "#000000";
    try c.buildLayout();
    const size = 640 * 400 * 4;
    const mem = try a.alignedAlloc(u8, .fromByteUnits(4096), size);
    defer a.free(mem);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = size, .width = 640, .height = 400, .pixels = mem };
    @memset(mem, 0x55);
    c.drawStatusBar(&buf);
    const y = c.bar_y.?;
    const cw = c.renderer.cell_w;
    var left_lit = false;
    var right_lit = false;
    for (y..y + c.renderer.cell_h) |row| {
        const px = buf.row(@intCast(row));
        // The first and the last cell of the grid are bare background.
        for (0..cw) |x| {
            try std.testing.expectEqual(@as(u32, 0), px[c.origin_x + x] & 0xffffff);
            try std.testing.expectEqual(@as(u32, 0), px[c.origin_x + @as(u32, c.cols) * cw - 1 - x] & 0xffffff);
        }
        for (cw..2 * cw) |x| left_lit = left_lit or px[c.origin_x + x] & 0xffffff != 0;
        for (cw..2 * cw) |x| right_lit = right_lit or px[c.origin_x + @as(u32, c.cols) * cw - 1 - x] & 0xffffff != 0;
    }
    try std.testing.expect(left_lit and right_lit);
}

test "padding and max-columns/max-rows shrink and centre the grid" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 1024, 768);
    try c.buildLayout();
    const cols = c.cols;
    const rows = c.rows;
    try std.testing.expectEqual(@as(u32, 0), c.origin_x);

    c.settings.padding = 16;
    try c.buildLayout();
    try std.testing.expectEqual(cols - 4, c.cols); // 16 px each side is two 8 px cells each
    try std.testing.expectEqual(rows - 2, c.rows);
    try std.testing.expectEqual(@as(u32, 16), c.origin_x);
    try std.testing.expectEqual(@as(u32, 16), c.origin_y);

    c.settings.padding = 0;
    c.settings.max_columns = 80;
    c.settings.max_rows = 25;
    try c.buildLayout();
    try std.testing.expectEqual(@as(u16, 80), c.cols);
    try std.testing.expectEqual(@as(u16, 25), c.rows);
    // Centred: (1024 - 80 * 8) / 2 and (768 - 25 * 16) / 2.
    try std.testing.expectEqual(@as(u32, 192), c.origin_x);
    try std.testing.expectEqual(@as(u32, 184), c.origin_y);

    // A limit above what fits changes nothing, and a silly padding is held back.
    c.settings.max_columns = 1000;
    c.settings.max_rows = 1000;
    c.settings.padding = 500;
    try c.buildLayout();
    try std.testing.expect(c.cols >= 20 and c.rows >= 5);
    try std.testing.expect(c.origin_x + @as(u32, c.cols) * c.renderer.cell_w <= 1024);
}

test "the scroll bar shows while scrolled back, and dragging it moves the viewport" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 1024, 768);
    c.have_display = true;
    try c.buildLayout();
    c.resizeTerminal();
    try printLines(c, 200);
    // At the bottom (the default mode, auto): nothing to show.
    try std.testing.expect(c.scrollbarState() == null);
    c.term.scrollViewport(.{ .delta = -50 });
    const sb = c.scrollbarState().?;
    try std.testing.expect(sb.total > sb.len and sb.offset + sb.len < sb.total);

    // Off hides it; always shows it even at the bottom.
    c.settings.scrollbar = "off";
    try std.testing.expect(c.scrollbarState() == null);
    c.settings.scrollbar = "always";
    c.term.scrollViewport(.bottom);
    try std.testing.expect(c.scrollbarState() != null);
    c.settings.scrollbar = "auto";
    c.term.scrollViewport(.{ .delta = -50 });

    // A press on the strip at the top of the track goes to the top of the history.
    c.pointer_x = @intCast(c.out.width() - 2);
    c.pointer_y = @intCast(c.origin_y);
    try std.testing.expect(c.onScrollbar(c.pointer_x, c.pointer_y));
    var dirty = false;
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    try std.testing.expect(c.sb_dragging);
    try std.testing.expectEqual(@as(usize, 0), c.term.screens.active.pages.scrollbar().offset);
    // Dragging to the bottom of the track goes to the newest lines.
    c.pointer_y = @intCast(c.origin_y + @as(u32, c.rows) * c.renderer.cell_h - 1);
    c.pointerMoved(&dirty);
    const end = c.term.screens.active.pages.scrollbar();
    try std.testing.expect(end.offset + end.len >= end.total -| 1);
    c.handleButton(evdev.BTN_LEFT, false, &dirty);
    try std.testing.expect(!c.sb_dragging);
    // Away from the strip a press is not the scroll bar's.
    try std.testing.expect(!c.onScrollbar(10, @intCast(c.origin_y)));
}

// The testing allocator reports leaks and double frees: what the console does
// again and again over its life must free what it replaces.
test "reloads, relayouts, selections and logouts free what they replace" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 1920, 1080);
    const dejavu = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf";
    const fonts = [_][]const u8{ "", "spleen-32", dejavu, "/etc/hostname", "/nonexistent" };
    var dirty = false;
    for (0..3) |_| {
        for (fonts) |font| {
            c.settings.font = font;
            c.settings.fallback_fonts = if (font.len == 0) dejavu else "/etc/hostname";
            try c.buildLayout();
            c.resizeTerminal();
            c.stream.nextSlice("some text to draw and select\r\n");
            try c.state.update(c.allocator, &c.term);
            for (c.renderer.faces) |face| _ = face.coverage('A', false, false, c.renderer.cell_w);
        }
        // Reading the settings again, as after a change to the file.
        c.loadSettings();
        c.reloadConfig(&dirty);
        c.settings.login_program = "/bin/true";
        c.settings.issue_file = "/etc/hostname";
        c.pointer_y = 0;
        c.pointer_x = 0;
        c.handleButton(evdev.BTN_LEFT, true, &dirty);
        c.pointer_x = 200;
        c.pointerMoved(&dirty);
        c.handleButton(evdev.BTN_LEFT, false, &dirty);
        for (&c.damage) |*d| d.full = false;
        c.markRow(40);
        c.markRow(3);
        c.loginExited();
    }
}

test "a TrueType fallback does not become the main font" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 1920, 1080);
    const dejavu = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf";
    if (!sys.exists(dejavu)) return error.SkipZigTest;
    c.settings.font = "spleen-32";
    try c.buildLayout();
    const cell = .{ c.renderer.cell_w, c.renderer.cell_h, c.cols, c.rows };
    c.settings.fallback_fonts = dejavu;
    for ([_]u32{ 1, 2 }) |scale| {
        c.settings.scale = scale;
        c.settings.font_size = 32 / scale;
        try c.buildLayout();
        try std.testing.expect(!c.renderer.main_face);
        try std.testing.expectEqual(c.renderer.cell_h, c.renderer.faces[0].cell_h);
    }
    c.settings.scale = 1;
    c.settings.font_size = 0;
    try c.buildLayout();
    try std.testing.expectEqual(cell, .{ c.renderer.cell_w, c.renderer.cell_h, c.cols, c.rows });
    // The main font draws what it has; the face only what it lacks.
    try std.testing.expect(c.renderer.glyphFor('A', false, false).? == .bitmap);
    try std.testing.expect(c.renderer.glyphFor(0x1E9E, false, false).? == .coverage);
}

test "a font too big for the screen is not used" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    const dejavu = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf";
    if (!sys.exists(dejavu)) return error.SkipZigTest;
    // Too narrow to shrink into: 8 pixels high is the smallest tried.
    setTestOutput(c, 64, 480);
    c.settings.font = dejavu;
    try c.buildLayout();
    try std.testing.expect(!c.renderer.main_face);
    try std.testing.expect(@as(u32, c.cols) * c.renderer.cell_w <= 64 or c.renderer.cell_w == 8);
}

/// A keymap with just Shift and Ctrl (KT_SHIFT 7; KG_SHIFT 0, KG_CTRL 2) on their evdev codes.
fn useShiftCtrlKeymap(c: *Console) !void {
    c.keymap = kbd.Keymap.init(c.allocator);
    const table = try c.allocator.create([256]u16);
    table.* = @splat(0);
    table[42] = (7 << 8) | 0;
    table[29] = (7 << 8) | 2;
    table[56] = (7 << 8) | 3;
    table[30] = (11 << 8) | 'a'; // a letter, so that tests can see what is typed
    c.keymap.tables[0] = table;
    c.decoder = kbd.Decoder.init(&c.keymap);
}

test "kitty graphics: a picture in shared memory (t=s) is drawn and its segment is removed by the terminal; a file (t=f) is refused" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();
    const name = "/dkconsole-test-shm";
    const fd = std.c.shm_open(name, @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }), 0o600);
    try std.testing.expect(fd >= 0);
    _ = std.c.shm_unlink(name); // in case it is not read below
    const fd2 = std.c.shm_open(name, @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }), 0o600);
    try std.testing.expect(fd2 >= 0);
    _ = std.c.close(fd);
    try std.testing.expectEqual(@as(c_int, 0), std.c.ftruncate(fd2, 4096));
    const map = try std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd2, 0);
    @memcpy(map[0..3], "\xff\x00\x00");
    std.posix.munmap(map);
    _ = std.c.close(fd2);
    c.feedPty("\x1b_Ga=T,t=s,f=24,s=1,v=1,c=2,r=1,q=2;L2RrY29uc29sZS10ZXN0LXNobQ==\x1b\\");
    try c.state.update(a, &c.term);
    var it = c.state.imagePlacementIterator();
    try std.testing.expect(it.next() != null);
    // The terminal took the name off: it cannot be opened again.
    try std.testing.expect(std.c.shm_open(name, @bitCast(std.c.O{ .ACCMODE = .RDONLY }), 0) < 0);
    // A file is not a medium this console takes.
    c.feedPty("\x1b_Ga=T,t=f,i=9,f=24,s=1,v=1,q=2;L2V0Yy9ob3N0bmFtZQ==\x1b\\");
    try std.testing.expect(c.term.screens.active.kitty_images.imageById(9) == null);
    // With image-shared-memory off a segment is not taken either.
    c.settings.image_shared_memory = false;
    c.applyTerminalLimits();
    const fd3 = std.c.shm_open(name, @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }), 0o600);
    try std.testing.expect(fd3 >= 0);
    defer _ = std.c.shm_unlink(name);
    try std.testing.expectEqual(@as(c_int, 0), std.c.ftruncate(fd3, 4096));
    _ = std.c.close(fd3);
    c.feedPty("\x1b_Ga=T,t=s,i=7,f=24,s=1,v=1,q=2;L2RrY29uc29sZS10ZXN0LXNobQ==\x1b\\");
    try std.testing.expect(c.term.screens.active.kitty_images.imageById(7) == null);
}

test "kitty graphics: the support query is answered and a placed picture is drawn" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();
    // The program's input is a pipe, so what the console writes back to it can be read here.
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = sys.close(fds[0]);
    c.pty = .{ .master = fds[1], .pid = 0 };
    c.login_running = true;
    defer c.login_running = false;

    // What icat asks first: transmit one pixel with action q (query), and expect OK.
    c.stream.nextSlice("\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\");
    var reply: [64]u8 = undefined;
    const got = sys.read(fds[0], &reply, reply.len);
    try std.testing.expect(got > 0);
    try std.testing.expectEqualStrings("\x1b_Gi=31;OK\x1b\\", reply[0..@intCast(got)]);

    // Then it sends a picture and places it: one red RGB pixel, shown over 2 columns and 1 row.
    c.stream.nextSlice("\x1b_Ga=T,f=24,s=1,v=1,c=2,r=1,q=2;/wAA\x1b\\");
    try c.state.update(a, &c.term);
    var it = c.state.imagePlacementIterator();
    const p = it.next() orelse return error.NoPlacementFound;
    try std.testing.expectEqual(@as(u32, 2 * 8), p.width);
    try std.testing.expectEqual(@as(u32, 16), p.height);

    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 640 * 400 * 4);
    defer a.free(bytes);
    @memset(bytes, 0);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 400, .pixels = bytes };
    try std.testing.expect(!c.hasPlaceholderImages()); // an ordinary placement, drawn by position
    c.drawImages(&buf, null, null);
    try std.testing.expect(c.images_shown);
    const x: u32 = @intCast(c.origin_x + @as(u32, @intCast(p.x)) * 8 + 1);
    const y: u32 = @intCast(c.origin_y + @as(u32, @intCast(p.y)) * 16 + 1);
    try std.testing.expectEqual(@as(u32, 0xFF0000), buf.row(y)[x]);
}

test "kitty graphics: typing over a picture and redrawing only the damaged rows gives the same screen as a full redraw" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();
    var px: [8 * 8 * 3]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate(i *% 37);
    var b64: [256]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, &px);
    var cmd: [400]u8 = undefined;
    // Placed at row 2 and 30 columns by 8 rows wide, as icat does; the cursor ends below it.
    const text = try std.fmt.bufPrint(&cmd, "\x1b[3;1H\x1b_Ga=T,f=24,s=8,v=8,c=30,r=8,q=2;{s}\x1b\\", .{enc});
    c.stream.nextSlice(text);
    try c.state.update(a, &c.term);

    const size = 640 * 400 * 4;
    const inc = try a.alignedAlloc(u8, .fromByteUnits(4096), size);
    defer a.free(inc);
    const full = try a.alignedAlloc(u8, .fromByteUnits(4096), size);
    defer a.free(full);
    const bi: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = size, .width = 640, .height = 400, .pixels = inc };
    const bf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = size, .width = 640, .height = 400, .pixels = full };
    c.paintScene(&bi);
    const old_cursor_row = c.cursorToDraw().?.y;
    // Type on a row inside the picture, then draw only that row and the cursor's old row, as the loop does.
    c.stream.nextSlice("\x1b[5;4Hhello");
    try c.state.update(a, &c.term);
    const cursor = c.cursorToDraw();
    for ([_]usize{ 4, old_cursor_row }) |y| {
        c.paintGrid(&bi, cursor, y);
    }
    c.paintScene(&bf);
    try std.testing.expectEqualSlices(u8, full, inc);
}

test "kitty graphics: a full-screen picture scrolled by output and typed over redraws the same incrementally" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 1360, 768);
    c.settings.status_bar = "top";
    // Text that does not change with the clock, or a minute passing between the two paints fails the test.
    c.settings.status_left = "bar";
    c.settings.status_right = "";
    try c.buildLayout();
    c.resizeTerminal();
    const iw = 1360;
    const ih = 765;
    const px = try a.alloc(u8, iw * ih * 3);
    defer a.free(px);
    for (px, 0..) |*b, i| b.* = @truncate((i / 3) *% 7 +% i);
    const b64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(px.len));
    defer a.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, px);
    // Sent in 4096-byte chunks, as icat does for non-shared transfers.
    var i: usize = 0;
    while (i < b64.len) : (i += 4096) {
        const end = @min(i + 4096, b64.len);
        const more: u8 = if (end < b64.len) '1' else '0';
        var head: [96]u8 = undefined;
        const h = if (i == 0)
            try std.fmt.bufPrint(&head, "\x1b_Ga=T,q=2,f=24,s={d},v={d},m={c};", .{ iw, ih, more })
        else
            try std.fmt.bufPrint(&head, "\x1b_Gm={c};", .{more});
        c.stream.nextSlice(h);
        c.stream.nextSlice(b64[i..end]);
        c.stream.nextSlice("\x1b\\");
    }
    c.stream.nextSlice("\r\n");
    try c.state.update(a, &c.term);
    var screen = try TestScreen.init(c, 1360, 768);
    defer screen.deinit();
    screen.frame();
    try std.testing.expect(c.images_shown);
    // The shell prints a prompt (scrolling a line), then the user types a few characters.
    for ([_][]const u8{ "prompt$ ", "\r\n", "ls\r\n", "typed" }) |step| {
        const before = c.flip_number;
        c.stream.nextSlice(step);
        screen.frame();
        screen.frame();
        try std.testing.expect(c.flip_number > before);
        try screen.expectUpToDate();
    }
    // With a picture on screen even one character repaints the whole frame: painting single rows
    // around a picture left black lines on real displays.
    screen.frame();
    const at = (20 * c.renderer.cell_h * 1360 + 5) * 4;
    for (screen.pixels) |px_buf| px_buf[at] +%= 1;
    const marked = screen.shown()[at];
    c.stream.nextSlice("y");
    screen.frame();
    try std.testing.expect(screen.shown()[at] != marked);
}

test "kitty graphics: extreme sizes and offsets from a program do not crash the drawing" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();
    const hostile = [_][]const u8{
        "\x1b_Ga=T,f=24,s=1,v=1,X=4000000000,Y=4000000000,c=4000000000,r=4000000000,q=2;AAAA\x1b\\",
        "\x1b_Ga=T,f=24,s=1,v=1,x=4000000000,y=4000000000,w=4000000000,h=4000000000,z=-2147483648,q=2;AAAA\x1b\\",
        "\x1b_Ga=T,f=24,s=1,v=1,X=2147483647,Y=2147483647,q=2;AAAA\x1b\\",
        "\x1b_Ga=T,f=24,s=1,v=1,c=65535,r=65535,C=1,q=2;AAAA\x1b\\",
        "\x1b[2000;2000H\x1b_Ga=T,f=24,s=1,v=1,c=3,r=3,q=2;AAAA\x1b\\",
    };
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 640 * 400 * 4);
    defer a.free(bytes);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 400, .pixels = bytes };
    for (hostile) |cmd| {
        c.stream.nextSlice(cmd);
        try c.state.update(a, &c.term);
        c.drawImages(&buf, null, null);
        for (0..c.rows) |row| c.drawImages(&buf, row, null);
    }
}

test "kitty graphics: a PNG sent as it is (icat) is decoded and drawn" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();

    // A 1 x 1 blue PNG, sent in one chunk the way icat does: a=T (transmit and show), f=100.
    const png = try @import("png.zig").encodeRgb(a, 1, 1, &.{ 0, 0, 255 });
    defer a.free(png);
    const b64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer a.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);
    const seq = try std.fmt.allocPrint(a, "\x1b_Ga=T,f=100,c=2,r=1,q=2;{s}\x1b\\", .{b64});
    defer a.free(seq);
    c.stream.nextSlice(seq);

    try c.state.update(a, &c.term);
    var it = c.state.imagePlacementIterator();
    const p = it.next() orelse return error.NoPlacementFound;
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 640 * 400 * 4);
    defer a.free(bytes);
    @memset(bytes, 0);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 400, .pixels = bytes };
    c.drawImages(&buf, null, null);
    const x: u32 = @intCast(c.origin_x + @as(u32, @intCast(p.x)) * 8 + 1);
    const y: u32 = @intCast(c.origin_y + @as(u32, @intCast(p.y)) * 16 + 1);
    try std.testing.expectEqual(@as(u32, 0x0000FF), buf.row(y)[x]);
}

test "a user's file is read with their rights, and applies only while they are logged in" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    const uid = std.c.getuid();
    const gid = std.c.getgid();
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "user-settings-test.toml");
    {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&pb, path)) |z| _ = sys.unlink(z.ptr);
    }
    defer {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&pb, path)) |z| _ = sys.unlink(z.ptr);
    }
    try sys.writePrivateFile(path, "[console]\nstatus-bar = \"top\"\nlogin-program = \"/tmp/evil\"\n");

    c.user_doc = @import("tomlcfg.zig").Document.init(a);
    c.user_loaded = true;
    _ = c.loadUserDocFrom(path, uid, gid);
    // Applied only with a session: at the login prompt there is no user layer.
    var etc = try @import("tomlcfg.zig").Document.parse(a, "[console]\nstatus-bar = \"bottom\"\nlogin-program = \"/bin/login\"\n");
    defer etc.deinit();
    const with_user = config.Settings.resolve(.{ .user = &c.user_doc, .etc = &etc }, 1);
    try std.testing.expectEqualStrings("top", with_user.status_bar);
    try std.testing.expectEqualStrings("/bin/login", with_user.login_program);
    const without = config.Settings.resolve(.{ .etc = &etc }, 1);
    try std.testing.expectEqualStrings("bottom", without.status_bar);

    // Missing, unreadable, too large and not-a-file are all "no user settings", never a failure.
    try std.testing.expectError(error.NotFound, sys.readFileAs(a, uid, gid, "/tmp/dkconsole-no-such-file", 1024));
    try std.testing.expectError(error.Failed, sys.readFileAs(a, uid, gid, "/dev/null", 1024));
    try std.testing.expectError(error.TooBig, sys.readFileAs(a, uid, gid, path, 8));
    // The real user id of a process, from /proc.
    try std.testing.expectEqual(@as(?u32, uid), sys.processUid(a, std.c.getpid()));
    try std.testing.expectEqual(@as(?u32, null), sys.processUid(a, 2147483647));
}

test "a typo in the user's file keeps their last good settings; a deleted file clears them" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    const uid = std.c.getuid();
    const gid = std.c.getgid();
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "user-typo-test.toml");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const z = sys.pathZ(&pb, path).?;
    _ = sys.unlink(z.ptr);
    defer _ = sys.unlink(z.ptr);
    c.session_uid = uid;
    c.user_doc = @import("tomlcfg.zig").Document.init(a);
    c.user_loaded = true;
    c.user_doc_uid = uid;

    try sys.writePrivateFile(path, "[console]\nstatus-bar = \"top\"\n");
    _ = c.loadUserDocFrom(path, uid, gid);
    try std.testing.expectEqualStrings("top", c.user_doc.get("console", "status-bar").?);
    // Saved half way through an edit: the last good settings stay.
    _ = sys.unlink(z.ptr);
    try sys.writePrivateFile(path, "[console\nstatus-bar = ");
    _ = c.loadUserDocFrom(path, uid, gid);
    try std.testing.expectEqualStrings("top", c.user_doc.get("console", "status-bar").?);
    // The file is removed: the settings go with it.
    _ = sys.unlink(z.ptr);
    _ = c.loadUserDocFrom(path, uid, gid);
    try std.testing.expect(c.user_doc.get("console", "status-bar") == null);
}

test "the user's layer goes away at logout" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    c.session_uid = std.c.getuid();
    c.user_doc = @import("tomlcfg.zig").Document.init(a);
    c.user_loaded = true;
    c.user_doc_uid = c.session_uid;
    _ = try c.user_doc.set("console", "status-bar", "bottom");
    c.settings = config.Settings.resolve(.{ .user = &c.user_doc }, 1);
    try std.testing.expectEqualStrings("bottom", c.settings.status_bar);
    c.loginExited();
    try std.testing.expect(c.session_uid == null);
    try std.testing.expect(c.user_doc.get("console", "status-bar") == null);
    try std.testing.expect(!std.mem.eql(u8, c.settings.status_bar, "bottom"));
}

test "the keys that open the help follow the bindings" {
    var table = binds.Table.from(binds.defaults);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Shift+F1 or Ctrl+Alt+H: help", helpHint(&buf, &table));
    var moved = binds.defaults;
    moved[@backingInt(binds.Action.help)] = "none";
    moved[@backingInt(binds.Action.copy_mode)] = "none";
    moved[@backingInt(binds.Action.paste)] = "ctrl+alt+v";
    table = binds.Table.from(moved);
    try std.testing.expectEqualStrings("", helpHint(&buf, &table));
    var help: boxes.Help = .{};
    help.fill(&table, .{});
    var paste = false;
    for (help.lines[0..help.len]) |l| {
        try std.testing.expect(std.mem.indexOf(u8, l.text, "copy mode") == null);
        try std.testing.expect(std.mem.indexOf(u8, l.text, "this help") == null);
        if (std.mem.eql(u8, l.keys, "Ctrl+Alt+V")) paste = true;
    }
    try std.testing.expect(paste);
}

test "the screenshot directory is the user's home, Pictures, or where they chose" {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    var home_buf: [64]u8 = undefined;
    const home = sys.testPath(&home_buf, "home");
    var pictures_buf: [80]u8 = undefined;
    const pictures = try std.fmt.bufPrintSentinel(&pictures_buf, "{s}/Pictures", .{home}, 0);
    sys.makeDir(home);
    defer _ = std.c.rmdir(home.ptr);
    try std.testing.expectEqualStrings("/var/tmp", saveDir(&b, "", null, "Pictures").?);
    try std.testing.expectEqualStrings(home, saveDir(&b, "", home, "Pictures").?);
    sys.makeDir(pictures);
    defer _ = std.c.rmdir(pictures.ptr);
    try std.testing.expectEqualStrings(pictures, saveDir(&b, "", home, "Pictures").?);
    try std.testing.expectEqualStrings("/home/ann/shots", saveDir(&b, "~/shots", "/home/ann", "Pictures").?);
    try std.testing.expectEqualStrings("/var/tmp", saveDir(&b, "~/shots", null, "Pictures").?);
    try std.testing.expectEqualStrings("/srv/shots", saveDir(&b, "/srv/shots", "/home/ann", "Pictures").?);
}

test "a screenshot is a PNG of the screen, in a file only its owner can read" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.stream.nextSlice("shot me");
    c.settings.screenshot_dir = "/tmp";
    c.takeScreenshot();
    try std.testing.expect(c.last_shot_len > 0);
    const path = c.last_shot[0..c.last_shot_len];
    defer {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&pb, path)) |z| _ = sys.unlink(z.ptr);
    }
    const data = try sys.readFile(a, path, 8 << 20);
    defer a.free(data);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", data[0..8]);
    try std.testing.expectEqual(@as(u32, 640), std.mem.readInt(u32, data[16..20], .big));
    try std.testing.expectEqual(@as(u32, 400), std.mem.readInt(u32, data[20..24], .big));
    try std.testing.expect(c.bell_until != null); // the flash
    var pb2: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 0o600), sys.modeOf(sys.pathZ(&pb2, path).?.ptr, false) & 0o777);
    // The picture has the background, and the text on it.
    const picture = try imgdecode.decodeConfigured(a, data);
    defer picture.deinit(a);
    const first = picture.rgba[0..4];
    var other: usize = 0;
    var at: usize = 0;
    while (at < picture.rgba.len) : (at += 4) {
        if (!std.mem.eql(u8, picture.rgba[at..][0..4], first)) other += 1;
    }
    try std.testing.expect(other > 20 and other < 640 * 400 / 4);
    // A directory that is not there: nothing is saved, and nothing breaks.
    c.last_shot_len = 0;
    c.last_shot_at = 0;
    c.settings.screenshot_dir = "/nonexistent-dir";
    c.takeScreenshot();
    try std.testing.expectEqual(@as(usize, 0), c.last_shot_len);
}

test "screenshots: not with nobody logged in unless a directory is set, and one a second at most" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.state.update(a, &c.term) catch {};
    // The default setting, and no session: nothing is saved.
    c.settings.screenshot_dir = "";
    c.takeScreenshot();
    try std.testing.expectEqual(@as(usize, 0), c.last_shot_len);
    c.settings.screenshot_dir = "~/shots";
    c.takeScreenshot();
    try std.testing.expectEqual(@as(usize, 0), c.last_shot_len);

    // A directory the administrator named: saved, and a second press at once is ignored.
    c.settings.screenshot_dir = "/tmp";
    c.takeScreenshot();
    try std.testing.expect(c.last_shot_len > 0);
    var first: [256]u8 = undefined;
    const n = c.last_shot_len;
    @memcpy(first[0..n], c.last_shot[0..n]);
    defer {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (sys.pathZ(&pb, first[0..n])) |z| _ = sys.unlink(z.ptr);
    }
    c.last_shot_len = 0;
    c.takeScreenshot();
    try std.testing.expectEqual(@as(usize, 0), c.last_shot_len);
    // A second later it works again.
    c.last_shot_at -= screenshot_gap_ms;
    c.takeScreenshot();
    try std.testing.expect(c.last_shot_len > 0);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    if (sys.pathZ(&pb, c.last_shot[0..c.last_shot_len])) |z| _ = sys.unlink(z.ptr);
}

test "blanking: idle time, Shift+F2, and the waking key is not typed" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    var dirty = false;
    var pty = try TestPty.init(c);
    defer pty.deinit();
    var got: [64]u8 = undefined;
    c.have_display = true;
    c.settings.blank_timeout = 10;
    c.last_input_ms = 1000;
    try std.testing.expect(!c.powerDue(5000));
    try std.testing.expect(c.powerDue(11_000));
    try std.testing.expect(c.blanked);
    c.handleInput(.{ .key = .{ .code = 30, .value = 1 } }, &dirty); // wakes, and is dropped
    try std.testing.expect(!c.blanked);
    c.handleInput(.{ .key = .{ .code = 30, .value = 0 } }, &dirty);
    try std.testing.expectEqualStrings("", pty.typed(&got));
    c.handleInput(.{ .key = .{ .code = 30, .value = 1 } }, &dirty); // awake: this one is typed
    c.handleInput(.{ .key = .{ .code = 30, .value = 0 } }, &dirty);
    try std.testing.expect(pty.typed(&got).len > 0);
    // Shift+F2 blanks at once.
    c.handleInput(.{ .key = .{ .code = 42, .value = 1 } }, &dirty);
    c.handleInput(.{ .key = .{ .code = 60, .value = 1 } }, &dirty);
    try std.testing.expect(c.blanked);
    c.handleInput(.{ .motion = .{ .dx = 1, .dy = 1 } }, &dirty);
    try std.testing.expect(!c.blanked);
    // With the mouse off, motion is ignored: it neither wakes nor shows a pointer.
    c.settings.mouse = false;
    c.blanked = true;
    c.handleInput(.{ .motion = .{ .dx = 1, .dy = 1 } }, &dirty);
    try std.testing.expect(c.blanked);
    c.have_display = false;
}

test "the bell flashes only when asked to, and for a short while" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.have_display = true;
    c.stream.nextSlice("\x07");
    try std.testing.expect(c.bell_until == null);
    c.settings.visual_bell = true;
    c.stream.nextSlice("\x07");
    try std.testing.expect(c.bell_until != null);
    try std.testing.expect(!c.powerDue(c.bell_until.? - 1));
    try std.testing.expect(c.powerDue(c.bell_until.? + 1));
    try std.testing.expect(c.bell_until == null);
    c.have_display = false;
}

test "Shift+F1 opens the key help, and the next key closes it without typing" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    setTestOutput(c, 1024, 768);
    try c.buildLayout();
    var dirty = false;
    var pty = try TestPty.init(c);
    defer pty.deinit();
    var got: [64]u8 = undefined;
    c.handleKey(59, 1, &dirty); // F1 alone does nothing here
    try std.testing.expect(!c.help_open);
    c.handleKey(59, 0, &dirty);
    try std.testing.expect(pty.typed(&got).len > 0); // F1 itself is typed
    c.handleKey(42, 1, &dirty);
    c.handleKey(59, 1, &dirty);
    try std.testing.expect(c.help_open);
    c.handleKey(59, 0, &dirty);
    c.handleKey(42, 0, &dirty);
    c.handleKey(42, 1, &dirty); // a modifier alone leaves it open
    try std.testing.expect(c.help_open);
    c.handleKey(42, 0, &dirty);
    c.handleKey(30, 1, &dirty);
    try std.testing.expect(!c.help_open);
    c.handleKey(30, 0, &dirty);
    try std.testing.expectEqualStrings("", pty.typed(&got));
    // A click closes it too.
    c.handleKey(42, 1, &dirty);
    c.handleKey(59, 1, &dirty);
    c.handleKey(59, 0, &dirty);
    c.handleKey(42, 0, &dirty);
    try std.testing.expect(c.help_open);
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    try std.testing.expect(!c.help_open);
}

test "right click and Ctrl+Shift+C copy the selection, Ctrl+Shift+V pastes it" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var dirty = false;
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    c.stream.nextSlice("copy me\r\n");
    c.pointer_x = 0;
    c.pointer_y = 0;
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    c.pointer_x = 8 * 6;
    c.pointerMoved(&dirty);
    c.handleButton(evdev.BTN_LEFT, false, &dirty);
    try std.testing.expectEqualStrings("copy me", c.primary.items);
    // Something else replaces the buffer; a right click puts the selection back.
    c.setPrimary("other");
    c.handleButton(evdev.BTN_RIGHT, true, &dirty);
    try std.testing.expectEqualStrings("copy me", c.primary.items);
    c.setPrimary("other");
    c.handleKey(29, 1, &dirty); // Ctrl
    c.handleKey(42, 1, &dirty); // Shift
    c.handleKey(46, 1, &dirty); // C
    c.handleKey(46, 0, &dirty);
    try std.testing.expectEqualStrings("copy me", c.primary.items);
    var pty = try TestPty.init(c);
    defer pty.deinit();
    var got: [64]u8 = undefined;
    c.handleKey(47, 1, &dirty); // V
    c.handleKey(47, 0, &dirty);
    try std.testing.expectEqualStrings("copy me", pty.typed(&got));
    // With nothing selected, copying leaves the buffer alone.
    c.term.screens.active.clearSelection();
    c.setPrimary("kept");
    c.handleButton(evdev.BTN_RIGHT, true, &dirty);
    try std.testing.expectEqualStrings("kept", c.primary.items);
}

test "a rebound key does the console's work, and the old one goes to the program" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    var moved = binds.defaults;
    moved[@backingInt(binds.Action.paste)] = "ctrl+alt+v";
    moved[@backingInt(binds.Action.help)] = "none";
    c.settings.binds = binds.Table.from(moved);
    c.setPrimary("pasted");
    var pty = try TestPty.init(c);
    defer pty.deinit();
    var got: [64]u8 = undefined;
    var dirty = false;
    c.handleKey(29, 1, &dirty); // Ctrl
    c.handleKey(56, 1, &dirty); // Alt
    c.handleKey(47, 1, &dirty); // V
    c.handleKey(47, 0, &dirty);
    c.handleKey(56, 0, &dirty);
    c.handleKey(29, 0, &dirty);
    try std.testing.expectEqualStrings("pasted", pty.typed(&got));
    // Shift+Insert is no longer the console's: the program gets its sequence.
    c.handleKey(42, 1, &dirty);
    c.handleKey(110, 1, &dirty);
    c.handleKey(110, 0, &dirty);
    try std.testing.expectEqualStrings("\x1b[2;2~", pty.typed(&got));
    c.handleKey(59, 1, &dirty); // Shift+F1, unbound
    c.handleKey(59, 0, &dirty);
    c.handleKey(42, 0, &dirty);
    try std.testing.expect(!c.help_open);
    try std.testing.expect(pty.typed(&got).len > 0);
}

test "a command's key types it or runs it, only inside a login, and a failure is shown" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    setTestOutput(c, 1024, 768);
    try c.buildLayout();
    // F5 types, and F1 (with Shift, the help key) is taken by a command.
    var doc = try @import("tomlcfg.zig").Document.parse(std.testing.allocator, "[commands]\n\"f5\" = \"type echo hi\"\n\"shift+f1\" = \"run /nonexistent/thing\"\n");
    defer doc.deinit();
    c.settings.commands = .{ .docs = .{ &doc, null } };
    var pty = try TestPty.init(c);
    defer pty.deinit();
    var got: [64]u8 = undefined;
    var dirty = false;
    c.handleKey(63, 1, &dirty);
    c.handleKey(63, 0, &dirty);
    try std.testing.expectEqualStrings("", pty.typed(&got));
    try std.testing.expectEqualStrings("log in to use commands", c.notice);

    c.session_known = true;
    c.session_uid = std.c.getuid();
    c.handleKey(63, 1, &dirty);
    c.handleKey(63, 2, &dirty); // held: typed once
    c.handleKey(63, 0, &dirty);
    try std.testing.expectEqualStrings("echo hi\r", pty.typed(&got));

    c.handleKey(42, 1, &dirty);
    c.handleKey(59, 1, &dirty);
    c.handleKey(59, 0, &dirty);
    c.handleKey(42, 0, &dirty);
    try std.testing.expect(!c.help_open);
    for (0..2000) |_| {
        c.reapCommands(&dirty);
        if (c.popup != null) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    const p = c.popup orelse return error.NoPopup;
    try std.testing.expectEqualStrings("/nonexistent/thing", p.lines[0][0..p.lens[0]]);
    try std.testing.expectEqualStrings("not found", p.lines[1][0..p.lens[1]]);
    try std.testing.expect(p.lens[2] > 0);
    // Another key is typed and leaves the box up; Esc closes it and is not typed.
    _ = pty.typed(&got);
    c.handleKey(30, 1, &dirty);
    c.handleKey(30, 0, &dirty);
    try std.testing.expectEqualStrings("a", pty.typed(&got));
    try std.testing.expect(c.popup != null);
    c.handleKey(1, 1, &dirty);
    try std.testing.expect(c.popup == null);
    try std.testing.expectEqualStrings("", pty.typed(&got));
    c.endCommands();
}

test "the corner clock is drawn without a status bar, and wakes the console to change" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    var screen = try TestScreen.init(c, 640, 384);
    defer screen.deinit();
    c.settings.cursor_blink = false;
    try std.testing.expect(c.bar_y == null);
    c.settings.clock_overlay = "off";
    try std.testing.expect(!c.clockOverlayOn());
    c.settings.clock_overlay = "bottom-right";
    c.settings.clock_overlay_text = "{time}";
    try std.testing.expectEqual(c.rows - 1, c.overlayRow());
    c.have_display = true;
    defer c.have_display = false;
    try std.testing.expect(c.timeoutMs() >= 0 and c.timeoutMs() <= 60_000);
    try std.testing.expect(c.barDue());
}

test "recording needs ffmpeg and a login, and stops at its limit" {
    const ffmpeg = record.find() orelse return error.SkipZigTest;
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    var screen = try TestScreen.init(c, 640, 384);
    defer screen.deinit();
    c.toggleRecording();
    try std.testing.expectEqualStrings("recording needs ffmpeg", c.notice);
    c.ffmpeg = ffmpeg;
    c.toggleRecording();
    try std.testing.expectEqualStrings("log in to record", c.notice);
    try std.testing.expect(!c.recorder.active());

    var dir_buf: [64]u8 = undefined;
    const dir = sys.testPath(&dir_buf, "videos");
    sys.makeDir(dir);
    defer _ = std.c.rmdir(dir.ptr);
    c.session_known = true;
    c.session_uid = std.c.getuid();
    c.settings.record_dir = dir;
    c.toggleRecording();
    try std.testing.expect(c.recorder.active());
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (0..3) |_| {
        c.record_changed = true;
        c.record_frame_at = 0;
        c.recordTick(nowMs());
        while (c.recorder.pending()) c.recordTick(nowMs());
    }
    c.stopRecording("recording saved");
    try std.testing.expect(!c.recorder.active());
    for (0..2000) |_| {
        if (c.endings[0].reap()) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    // One video, of this console, and it is Matroska.
    const listing = std.c.opendir(dir) orelse return error.NoDirectory;
    defer _ = std.c.closedir(listing);
    var videos: usize = 0;
    while (std.c.readdir(listing)) |entry| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        if (!std.mem.endsWith(u8, name, ".mkv")) continue;
        videos += 1;
        const path = try std.fmt.bufPrintSentinel(&name_buf, "{s}/{s}", .{ dir, name }, 0);
        defer _ = std.c.unlink(path.ptr);
        const video = try sys.readFile(std.testing.allocator, path, 4 << 20);
        defer std.testing.allocator.free(video);
        try std.testing.expect(std.mem.startsWith(u8, video, "\x1a\x45\xdf\xa3"));
    }
    try std.testing.expectEqual(@as(usize, 1), videos);

    // The time limit ends one by itself.
    c.toggleRecording();
    c.record_began -= @as(i64, c.settings.record_max_minutes) * 60_000;
    c.recordTick(nowMs());
    try std.testing.expect(!c.recorder.active());
    for (&c.endings) |*e| e.kill();
}

test "programs set the paste buffer only when allowed to" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.setPrimary("selected by hand");
    c.stream.nextSlice("\x1b]52;c;aW5qZWN0ZWQ=\x07"); // "injected"
    try std.testing.expectEqualStrings("selected by hand", c.primary.items);
    c.settings.osc52 = true;
    c.stream.nextSlice("\x1b]52;c;aW5qZWN0ZWQ=\x07");
    try std.testing.expectEqualStrings("injected", c.primary.items);
}

test "a selection whose start is gone is dropped, not copied" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var dirty = false;
    c.setPrimary("earlier");
    // Dragging within unchanged text copies it.
    c.stream.nextSlice("first line\r\n");
    c.pointer_x = 0;
    c.pointer_y = 0;
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    c.pointer_x = 8 * 4;
    c.pointerMoved(&dirty);
    c.handleButton(evdev.BTN_LEFT, false, &dirty);
    try std.testing.expectEqualStrings("first", c.primary.items);

    // The pressed line scrolls out of the history during the drag.
    c.setPrimary("earlier");
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    var line: [32]u8 = undefined;
    for (0..200_000) |i| c.stream.nextSlice(try std.fmt.bufPrint(&line, "line {d}\r\n", .{i}));
    try std.testing.expect(c.sel.anchorPin(&c.term) == null);
    c.pointerMoved(&dirty);
    c.handleButton(evdev.BTN_LEFT, false, &dirty);
    try std.testing.expectEqualStrings("earlier", c.primary.items);
    try std.testing.expect(c.sel.anchor == null);

    // The program switches screens during the drag.
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    c.stream.nextSlice("\x1b[?1049hother screen");
    c.pointerMoved(&dirty);
    c.handleButton(evdev.BTN_LEFT, false, &dirty);
    try std.testing.expectEqualStrings("earlier", c.primary.items);
    // And a logout in the middle of one.
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    c.loginExited();
    try std.testing.expect(c.sel.anchor == null);
}

fn historyLines(c: *Console) !usize {
    const text = try c.term.screens.active.dumpStringAlloc(std.testing.allocator, .{ .screen = .{} });
    defer std.testing.allocator.free(text);
    return std.mem.count(u8, text, "\n") + 1;
}

fn printLines(c: *Console, n: usize) !void {
    var line: [32]u8 = undefined;
    for (0..n) |i| c.stream.nextSlice(try std.fmt.bufPrint(&line, "line {d}\r\n", .{i}));
}

test "scrollback-lines decides how much history is kept, also while running" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.cols = 160;
    c.rows = 50;
    c.settings.scrollback_lines = 5000;
    try c.newSession();
    try printLines(c, 20_000);
    // History is dropped a page at a time (some hundreds of lines at this
    // width), so the limit is approximate. 10,000 bytes allowed under 600.
    try std.testing.expect(try historyLines(c) > 4000);
    // History is dropped a page at a time, so the limit is approximate.
    try std.testing.expect(try historyLines(c) < 7000);

    c.settings.scrollback_lines = 0;
    c.applyTerminalLimits();
    try std.testing.expect(try historyLines(c) <= c.rows);
    try printLines(c, 1000);
    try std.testing.expect(try historyLines(c) <= c.rows);

    c.settings.scrollback_lines = 3000;
    c.applyTerminalLimits();
    try printLines(c, 20_000);
    try std.testing.expect(try historyLines(c) > 2000);
    try std.testing.expect(try historyLines(c) < 4000);
}

test "a settings directory created later is watched" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var base: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&base, "/tmp/dkconsole-watch-{d}", .{std.os.linux.getpid()}, 0);
    sys.makeDir(root);
    defer _ = std.os.linux.rmdir(root.ptr);
    var pb: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}/etc/config.toml", .{root});
    c.conf_watch = inotify_init1(sys.O_CLOEXEC | sys.O_NONBLOCK);
    defer _ = sys.close(c.conf_watch);
    c.addConfigWatch(path);
    try std.testing.expect(c.conf_watch_parent);

    var db: [96]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&db, "{s}/etc", .{root}, 0);
    sys.makeDir(dir);
    defer _ = std.os.linux.rmdir(dir.ptr);
    var events: [512]u8 align(4) = undefined;
    try std.testing.expect(sys.read(c.conf_watch, &events, events.len) > 0);
    c.addConfigWatch(path);
    try std.testing.expect(!c.conf_watch_parent);
    var fb: [96]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&fb, "{s}", .{path}, 0);
    try sys.writeFileAtomic(path, "[console]\n");
    defer _ = sys.unlink(file.ptr);
    try std.testing.expect(sys.read(c.conf_watch, &events, events.len) > 0);
}

test "marking a row marks only that row" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    for (&c.damage) |*d| d.full = false;
    c.markRow(6);
    c.markRow(2);
    c.markRow(9);
    for (&c.damage) |*d| try std.testing.expectEqualSlices(bool, &.{ false, false, true, false, false, false, true, false, false, true }, d.rows.items);
}

test "a pointer that has not moved marks nothing again (no frame loop while idle)" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.pointer_visible = true;
    c.pointer_x = 40;
    c.pointer_y = 30;
    c.markPointerRows();
    for (&c.damage) |*d| try std.testing.expect(std.mem.indexOfScalar(bool, d.rows.items, true) != null or d.full);
    for (&c.damage) |*d| {
        d.full = false;
        @memset(d.rows.items, false);
    }
    c.markPointerRows(); // same place: nothing to redraw
    for (&c.damage) |*d| try std.testing.expect(!d.full and std.mem.indexOfScalar(bool, d.rows.items, true) == null);
    c.pointer_x = 400; // moved: the old and the new rows
    c.markPointerRows();
    for (&c.damage) |*d| try std.testing.expect(std.mem.indexOfScalar(bool, d.rows.items, true) != null or d.full);
}

fn tapKey(c: *Console, code: u16, dirty: *bool) void {
    c.handleKey(code, 1, dirty);
    c.handleKey(code, 0, dirty);
}

fn startCopyMode(c: *Console, dirty: *bool) void {
    c.handleKey(29, 1, dirty); // Ctrl
    c.handleKey(42, 1, dirty); // Shift
    c.handleKey(57, 1, dirty); // Space
    c.handleKey(57, 0, dirty);
    c.handleKey(42, 0, dirty);
    c.handleKey(29, 0, dirty);
}

test "copy mode: move with the keys, select with v, copy with y" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var dirty = false;
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    c.stream.nextSlice("copy me now\r\nsecond line\r\n");
    startCopyMode(c, &dirty);
    try std.testing.expect(c.sel.copy_mode);
    tapKey(c, 37, &dirty); // k
    tapKey(c, 37, &dirty); // k: the first row
    tapKey(c, 102, &dirty); // Home
    tapKey(c, 47, &dirty); // v
    for (0..6) |_| tapKey(c, 38, &dirty); // l
    tapKey(c, 21, &dirty); // y
    try std.testing.expect(!c.sel.copy_mode);
    try std.testing.expectEqualStrings("copy me", c.primary.items);
}

test "copy mode: V takes whole lines, w and b move by words, Esc leaves without copying" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var dirty = false;
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    c.stream.nextSlice("one two three\r\nsecond line\r\n");
    startCopyMode(c, &dirty);
    tapKey(c, 37, &dirty);
    tapKey(c, 37, &dirty);
    tapKey(c, 102, &dirty);
    tapKey(c, 17, &dirty); // w
    try std.testing.expectEqual(@as(u16, 4), c.sel.x);
    tapKey(c, 17, &dirty);
    try std.testing.expectEqual(@as(u16, 8), c.sel.x);
    tapKey(c, 48, &dirty); // b
    try std.testing.expectEqual(@as(u16, 4), c.sel.x);
    c.setPrimary("kept");
    c.handleKey(42, 1, &dirty); // Shift
    tapKey(c, 47, &dirty); // V
    c.handleKey(42, 0, &dirty);
    tapKey(c, 36, &dirty); // j: down one row
    tapKey(c, 28, &dirty); // Enter
    try std.testing.expectEqualStrings("one two three\nsecond line", c.primary.items);
    // Esc leaves and leaves the buffer alone.
    startCopyMode(c, &dirty);
    c.setPrimary("kept");
    tapKey(c, 47, &dirty);
    tapKey(c, 1, &dirty);
    try std.testing.expect(!c.sel.copy_mode);
    try std.testing.expectEqualStrings("kept", c.primary.items);
}

test "a program is told which button a drag holds" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    try c.buildLayout();
    c.keymap = kbd.Keymap.init(std.testing.allocator);
    defer c.keymap.deinit();
    c.decoder = kbd.Decoder.init(&c.keymap);
    c.settings.login_program = "/bin/sh";
    c.startLogin();
    // The terminal asks for drag reports in the SGR form; cat then shows what arrives.
    c.send(&.{"stty raw -echo; printf '\\033[?1002h\\033[?1006h'; exec cat -v\r"});
    var dirty = false;
    var tries: u32 = 0;
    while (c.term.flags.mouse_event != .button and tries < 500) : (tries += 1) {
        c.readPty(&dirty);
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10_000_000 }, null);
    }
    c.pointer_x = 2;
    c.pointer_y = 2;
    c.handleButton(evdev.BTN_LEFT, true, &dirty);
    c.pointer_x = 82;
    c.pointerMoved(&dirty);
    c.handleButton(evdev.BTN_LEFT, false, &dirty);
    tries = 0;
    while (!try screenHas(c, "[<0;11;1m") and tries < 500) : (tries += 1) {
        c.readPty(&dirty);
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10_000_000 }, null);
    }
    try std.testing.expect(try screenHas(c, "[<0;1;1M^[[<32;11;1M^[[<0;11;1m"));
}

test "kitty graphics: the z-index puts a picture over the text, under it, or under coloured cells" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 640 * 400 * 4);
    defer a.free(bytes);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 400, .pixels = bytes };
    // A full block of white text, then a cell with a red background, with a blue picture over both.
    c.stream.nextSlice("\x1b[?25l\x1b[38;2;255;255;255m\u{2588}\x1b[48;2;255;0;0m \x1b[0m");
    const Case = struct { z: []const u8, text: u32, coloured: u32 };
    for ([_]Case{
        .{ .z = "0", .text = 0x0000FF, .coloured = 0x0000FF },
        .{ .z = "-1", .text = 0xFFFFFF, .coloured = 0x0000FF },
        .{ .z = "-1073741825", .text = 0xFFFFFF, .coloured = 0xFF0000 },
    }) |case| {
        var seq: [96]u8 = undefined;
        // One blue pixel stretched over two cells, at the top left.
        c.stream.nextSlice(try std.fmt.bufPrint(&seq, "\x1b_Ga=d,d=A,q=2\x1b\\\x1b[H\x1b_Ga=T,f=24,s=1,v=1,c=2,r=1,C=1,z={s},q=2;AAD/\x1b\\", .{case.z}));
        try c.state.update(a, &c.term);
        c.paintScene(&buf);
        const row = buf.row(c.origin_y + 8);
        try std.testing.expectEqual(case.text, row[c.origin_x + 4] & 0xFFFFFF);
        try std.testing.expectEqual(case.coloured, row[c.origin_x + 12] & 0xFFFFFF);
    }
}

test "background-image shows behind the text and not behind coloured cells" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 400);
    try c.buildLayout();
    c.resizeTerminal();
    const png = try @import("png.zig").encodeRgb(a, 1, 1, &.{ 0, 0, 255 });
    defer a.free(png);
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "test-background.png");
    try sys.writeFileAtomic(path, png);
    defer _ = std.c.unlink(path);

    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 640 * 400 * 4);
    defer a.free(bytes);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 400, .pixels = bytes };
    // Nothing, a full block of white text, a cell with a red background.
    c.stream.nextSlice("\x1b[?25l \x1b[38;2;255;255;255m\u{2588}\x1b[48;2;255;0;0m \x1b[0m");
    c.settings.background_image = path;
    c.settings.background_opacity = 100;
    try c.state.update(a, &c.term);
    c.paintScene(&buf);
    const row = buf.row(c.origin_y + 8);
    const at = c.origin_x + 4;
    try std.testing.expectEqual(@as(u32, 0x0000FF), row[at]);
    try std.testing.expectEqual(@as(u32, 0xFFFFFF), row[at + 8]);
    try std.testing.expectEqual(@as(u32, 0xFF0000), row[at + 16]);
    // Repainting one row keeps the picture, as the loop does after typing.
    c.paintGrid(&buf, null, 0);
    try std.testing.expectEqual(@as(u32, 0x0000FF), row[at]);

    // A program's own background colour wins over the picture.
    c.stream.nextSlice("\x1b]11;#102030\x07");
    try c.state.update(a, &c.term);
    c.paintScene(&buf);
    try std.testing.expectEqual(@as(u32, 0x102030), row[at]);

    // A file that is not there leaves the plain colour.
    c.stream.nextSlice("\x1b]111\x07");
    c.settings.background_image = "/tmp/dkconsole-no-such-picture.png";
    try c.state.update(a, &c.term);
    c.paintScene(&buf);
    try std.testing.expectEqual(render.pack(c.state.colors.background), row[at]);
}

test "background-image on a disk that does not answer holds nothing up, and comes when it is read" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    c.out = .arrange(&.{.{ .connector_id = 0, .crtc_id = 0, .mm_width = 0, .mm_height = 0, .mode = std.mem.zeroInit(drm.ModeInfo, .{ .hdisplay = 640, .vdisplay = 400 }) }});
    try c.buildLayout();
    c.resizeTerminal();
    const png = try @import("png.zig").encodeRgb(a, 1, 1, &.{ 0, 0, 255 });
    defer a.free(png);
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "test-slow-background.png");
    try sys.writeFileAtomic(path, png);
    defer _ = std.c.unlink(path);
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 640 * 400 * 4);
    defer a.free(bytes);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 400, .pixels = bytes };
    c.settings.background_image = path;
    c.settings.background_opacity = 100;
    c.stream.nextSlice("\x1b[?25l");
    c.wallpaper_wait = 0;

    wallpaper.stall_for_test = true;
    defer wallpaper.stall_for_test = false;
    try c.state.update(a, &c.term);
    c.paintScene(&buf);
    try std.testing.expect(c.wallpaper.busy());
    try std.testing.expectEqual(render.pack(c.state.colors.background), buf.row(c.origin_y + 8)[c.origin_x + 4]);
    // Taking the setting away calls the reader off.
    c.settings.background_image = "";
    c.paintScene(&buf);
    try std.testing.expect(!c.wallpaper.busy());

    wallpaper.stall_for_test = false;
    c.settings.background_image = path;
    c.paintScene(&buf);
    try std.testing.expect(c.wallpaper.wait(30_000));
    c.takeWallpaper();
    c.paintScene(&buf);
    try std.testing.expectEqual(@as(u32, 0x0000FF), buf.row(c.origin_y + 8)[c.origin_x + 4]);
}

test "what is copied reaches the user's other consoles, and nobody at a login prompt" {
    const a = std.testing.allocator;
    var db: [96]u8 = undefined;
    clipboard.test_dir = sys.testPath(&db, "console-clipboard");
    defer {
        var pb: [128]u8 = undefined;
        for ([_][]const u8{ "clipboard-1000.lock", "clipboard-1000" }) |name| {
            const file = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ clipboard.test_dir, name }, 0) catch continue;
            _ = std.c.unlink(file.ptr);
        }
        const dir = std.fmt.bufPrintSentinel(&pb, "{s}", .{clipboard.test_dir}, 0) catch unreachable;
        _ = std.os.linux.rmdir(dir.ptr);
        clipboard.test_dir = "";
    }
    const one = try testConsole(a);
    defer destroyTestConsole(one);
    const two = try testConsole(a);
    defer destroyTestConsole(two);
    defer one.shared.leave();
    defer two.shared.leave();

    // Nobody logged in: the text stays here.
    one.copyText("at the prompt");
    try std.testing.expect(!one.shared.held());

    one.session_uid = 1000;
    two.session_uid = 1000;
    two.syncClipboard();
    one.copyText("hello");
    const got = two.shared.get(a) orelse return error.NothingShared;
    defer a.free(got);
    try std.testing.expectEqualStrings("hello", got);

    two.settings.shared_clipboard = false;
    two.syncClipboard();
    try std.testing.expect(two.shared.get(a) == null);
}

test "the drop-down is a second terminal: keys go to it while shown, and its end leaves the session" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    defer c.closeDrop();
    c.cols = 80;
    c.rows = 24;
    c.resizeTerminal();
    c.stream.nextSlice("main terminal");
    var dirty = false;

    // Nobody logged in: there is nobody to open it for.
    c.drop_toggle = true;
    c.settleDrop(&dirty);
    try std.testing.expect(c.drop == null and !c.drop_shown);

    try c.startDrop("/bin/cat", &.{"cat"});
    try std.testing.expect(c.drop_shown);
    try std.testing.expectEqual(@as(u16, 12), c.drop.?.rows);
    try std.testing.expectEqual(@as(u16, 24), c.rows);
    try std.testing.expect(!c.login_running);

    c.enterDrop();
    try std.testing.expect(c.in_drop and c.login_running and c.rows == 12);
    c.send(&.{"typed below\n"});
    var i: usize = 0;
    while (i < 500 and !try screenHas(c, "typed below")) : (i += 1) {
        _ = poll(&[0]evdev.PollFd{}, 0, 10);
        c.readPty(&dirty);
    }
    try std.testing.expect(try screenHas(c, "typed below"));
    c.leaveDrop();
    try std.testing.expect(!try screenHas(c, "typed below"));
    try std.testing.expect(try screenHas(c, "main terminal"));

    // Hidden, keys are the console's again, and it is still there.
    c.drop_toggle = true;
    c.settleDrop(&dirty);
    c.enterDrop();
    try std.testing.expect(!c.in_drop and c.drop != null);

    // A new size reaches it.
    c.rows = 40;
    c.resizeTerminal();
    try std.testing.expectEqual(@as(u16, 20), c.drop.?.rows);

    // Its program ending closes it and nothing else.
    c.swapDrop();
    c.loginExited();
    c.swapDrop();
    c.settleDrop(&dirty);
    try std.testing.expect(c.drop == null and !c.in_drop);
    try std.testing.expect(try screenHas(c, "main terminal"));
}

test "blank-power-off sleeps the monitors with a blank screen, and only then" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    c.have_display = true;
    c.blanked = true;
    c.syncPower();
    try std.testing.expect(!c.powered_off);
    c.settings.blank_power_off = true;
    c.flip_pending = true; // the black frame is not up yet
    c.syncPower();
    try std.testing.expect(!c.powered_off);
    c.flip_pending = false;
    c.syncPower();
    try std.testing.expect(c.powered_off);
    c.hotplug_missed = true;
    c.blanked = false;
    c.syncPower();
    try std.testing.expect(!c.powered_off and c.hotplug_at != null);
    c.have_display = false;
}

test "kitty graphics: a picture sized in cells has that size in a new terminal and after logout" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    // No resize: as on a console that has just started.
    for (0..2) |_| {
        c.stream.nextSlice("\x1b_Ga=T,f=24,s=1,v=1,c=6,r=4,C=1,q=2;AAD/\x1b\\");
        try c.state.update(a, &c.term);
        var it = c.state.imagePlacementIterator();
        const p = it.next() orelse return error.NoPlacementFound;
        try std.testing.expectEqual(@as(u32, 6 * 8), p.width);
        try std.testing.expectEqual(@as(u32, 4 * 16), p.height);
        try c.newSession();
    }
}

var test_boot_presses: u32 = 0;

fn countBootKey(_: *Console) void {
    test_boot_presses += 1;
}

test "Ctrl+Alt+Q is not the reboot key, with Boot on Delete and keypad period as in console-setup's keymap" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.keymap = kbd.Keymap.init(c.allocator);
    defer c.keymap.deinit();
    for ([_]usize{ 0, 4, 8, 12 }) |n| {
        const table = try c.allocator.create([256]u16);
        table.* = @splat(0x0200);
        table[29] = 0x0702;
        table[56] = 0x0703;
        c.keymap.tables[n] = table;
    }
    c.keymap.tables[12].?[16] = 0x0800 | 0x11; // Meta_Control_q
    c.keymap.tables[12].?[111] = 0x020C;
    c.keymap.tables[12].?[83] = 0x020C;
    c.decoder = kbd.Decoder.init(&c.keymap);
    c.boot_key = countBootKey;
    test_boot_presses = 0;
    var dirty = false;
    c.handleKey(29, 1, &dirty);
    c.handleKey(56, 1, &dirty);
    c.handleKey(16, 1, &dirty); // Ctrl+Alt+Q
    c.handleKey(16, 0, &dirty);
    try std.testing.expectEqual(@as(u32, 0), test_boot_presses);
    c.handleKey(83, 1, &dirty); // Ctrl+Alt+keypad period is Boot in that keymap
    try std.testing.expectEqual(@as(u32, 1), test_boot_presses);
}

test "Ctrl+Alt+Del reboots when the keymap says so, also over the help box" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.keymap = kbd.Keymap.init(c.allocator);
    defer c.keymap.deinit();
    // Plain table: Ctrl (29) and Alt (56). Ctrl+Alt table (4 | 8): Delete (111) is Boot.
    for ([_]usize{ 0, 4, 8, 12 }) |n| {
        const table = try c.allocator.create([256]u16);
        table.* = @splat(0x0200);
        table[29] = 0x0702;
        table[56] = 0x0703;
        c.keymap.tables[n] = table;
    }
    c.keymap.tables[12].?[111] = 0x020C;
    c.decoder = kbd.Decoder.init(&c.keymap);
    c.boot_key = countBootKey;
    test_boot_presses = 0;
    var dirty = false;
    c.handleKey(111, 1, &dirty); // Delete alone
    c.handleKey(111, 0, &dirty);
    c.handleKey(29, 1, &dirty);
    c.handleKey(111, 1, &dirty); // Ctrl+Delete
    c.handleKey(111, 0, &dirty);
    try std.testing.expectEqual(@as(u32, 0), test_boot_presses);
    c.help_open = true;
    c.handleKey(56, 1, &dirty);
    c.handleKey(111, 1, &dirty);
    c.handleKey(111, 2, &dirty); // held: once is enough
    c.handleKey(111, 0, &dirty);
    try std.testing.expectEqual(@as(u32, 1), test_boot_presses);
}

test "Scroll Lock holds the output, Alt+F keys never reach the program" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.keymap = kbd.Keymap.init(c.allocator);
    defer c.keymap.deinit();
    for ([_]usize{ 0, 8 }) |n| {
        const table = try c.allocator.create([256]u16);
        table.* = @splat(0x0200);
        table[56] = 0x0703; // Alt
        c.keymap.tables[n] = table;
    }
    c.keymap.tables[0].?[70] = 0x0209; // Scroll Lock: Hold
    c.keymap.tables[8].?[60] = 0x0501; // Alt+F2: Console_2
    c.keymap.tables[8].?[105] = 0x0210; // Alt+Left
    c.decoder = kbd.Decoder.init(&c.keymap);
    c.vtdev.fd = -1;
    var dirty = false;
    c.handleKey(70, 1, &dirty);
    c.handleKey(70, 0, &dirty);
    try std.testing.expect(c.output_held);
    c.login_running = true;
    try std.testing.expectEqual(@as(c_int, -1), c.ptyPollFd(nowMs()).fd);
    c.login_running = false;
    c.handleKey(70, 1, &dirty);
    try std.testing.expect(!c.output_held);
    c.handleKey(70, 0, &dirty);
    // Typing ends the hold as well; Shift alone does not.
    c.keymap.tables[0].?[30] = 0x0B61; // a
    c.handleKey(70, 1, &dirty);
    c.handleKey(70, 0, &dirty);
    c.login_running = true;
    c.handleKey(42, 1, &dirty);
    c.handleKey(42, 0, &dirty);
    try std.testing.expect(c.output_held);
    c.handleKey(30, 1, &dirty);
    c.handleKey(30, 0, &dirty);
    try std.testing.expect(!c.output_held);
    c.login_running = false;
    c.handleKey(56, 1, &dirty);
    try std.testing.expectEqual(kbd.ConsoleKey{ .vt = 2 }, c.decoder.consoleKey(60).?);
    try std.testing.expectEqual(kbd.ConsoleKey.previous_vt, c.decoder.consoleKey(105).?);
    try std.testing.expect(c.decoder.consoleKey(30) == null);
}

test "a bell on a hidden VT does not keep the loop spinning" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    c.settings.visual_bell = true;
    c.have_display = false;
    c.stream.nextSlice("\x07");
    c.bell_until = nowMs() - 10_000; // long over
    _ = c.powerDue(nowMs());
    try std.testing.expect(c.timeoutMs() != 0);
}

extern fn pipe2(fds: *[2]c_int, flags: c_int) c_int;

test "a mouse report names the row that was clicked, wherever the status bar is" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    var p: [2]c_int = undefined;
    try std.testing.expect(pipe2(&p, sys.O_NONBLOCK) == 0);
    defer {
        _ = sys.close(p[0]);
        _ = sys.close(p[1]);
        c.pty = .{ .master = -1, .pid = 0 };
    }
    c.pty = .{ .master = p[1], .pid = 0 };
    c.login_running = true;
    defer c.login_running = false;
    c.stream.nextSlice("\x1b[?1000h\x1b[?1006h");
    for ([_][]const u8{ "top", "bottom" }) |where| {
        setTestOutput(c, 640, 400);
        c.settings.status_bar = where;
        try c.buildLayout();
        c.resizeTerminal();
        c.pointer_x = @intCast(c.origin_x + 4);
        c.pointer_y = @intCast(c.origin_y + (c.rows - 1) * c.renderer.cell_h + 8);
        c.sendMouse(.press, .left);
        var got: [64]u8 = undefined;
        const n = sys.read(p[0], &got, got.len);
        var want: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "\x1b[<0;1;{d}M", .{c.rows}), got[0..@intCast(n)]);
    }
}

test "mode 1004: the program is told when the keyboard comes and goes, and only then" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var p: [2]c_int = undefined;
    try std.testing.expect(pipe2(&p, sys.O_NONBLOCK) == 0);
    defer {
        _ = sys.close(p[0]);
        _ = sys.close(p[1]);
        c.pty = .{ .master = -1, .pid = 0 };
    }
    c.pty = .{ .master = p[1], .pid = 0 };
    c.login_running = true;
    defer c.login_running = false;
    var got: [16]u8 = undefined;
    c.setFocused(false, 0);
    try std.testing.expect(sys.read(p[0], &got, got.len) < 0); // mode off: nothing
    c.setFocused(true, 0);
    c.stream.nextSlice("\x1b[?1004h");
    c.setFocused(false, 0);
    c.setFocused(false, 0);
    c.setFocused(true, 0);
    const n = sys.read(p[0], &got, got.len);
    try std.testing.expectEqualStrings("\x1b[O\x1b[I", got[0..@intCast(n)]);
}

test "a modifier alone stays in the scrollback" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    for (0..200) |_| c.stream.nextSlice("line\r\n");
    c.login_running = true;
    defer c.login_running = false;
    var dirty = false;
    c.handleKey(42, 1, &dirty);
    c.handleKey(104, 1, &dirty); // Shift+PageUp
    c.handleKey(104, 0, &dirty);
    c.handleKey(42, 0, &dirty);
    const scrolled = c.term.screens.active.pages.scrollbar().offset;
    c.handleKey(29, 1, &dirty);
    c.handleKey(42, 1, &dirty);
    try std.testing.expectEqual(scrolled, c.term.screens.active.pages.scrollbar().offset);
}

test "a placeholder picture that has not changed is not redrawn again and again" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    try c.buildLayout();
    c.resizeTerminal();
    c.have_display = true;
    defer c.have_display = false;
    c.flip_pending = true; // draw() stops before touching the display
    c.stream.nextSlice("\x1b_Ga=T,U=1,i=1,f=24,s=1,v=1,c=1,r=1,q=2;AAAA\x1b\\\r\n\x1b[38;5;1m\u{10EEEE}\u{305}\u{305}\x1b[39m");
    c.draw(0);
    try std.testing.expect(c.hasPlaceholderImages());
    for (&c.damage) |*d| {
        d.full = false;
        @memset(d.rows.items, false);
    }
    c.draw(0);
    try std.testing.expect(!c.damage[0].full and !c.damage[1].full);
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

test "padding and size limits apply as soon as the settings change" {
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "test-layout.toml");
    _ = sys.unlink(path);
    try sys.writePrivateFile(path, "[console]\n");
    defer _ = sys.unlink(path);
    _ = setenv("DKCONSOLE_CONFIG", path, 1);
    defer _ = unsetenv("DKCONSOLE_CONFIG");
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 480);
    var dirty = false;
    c.reloadConfig(&dirty);
    try c.buildLayout();
    c.resizeTerminal();
    c.have_display = true;
    defer c.have_display = false;
    _ = sys.unlink(path);
    try sys.writePrivateFile(path, "[console]\nmax-columns = 40\nmax-rows = 10\n");
    c.reloadConfig(&dirty);
    try std.testing.expectEqual(@as(u32, 40), c.cols);
    try std.testing.expectEqual(@as(u32, 10), c.rows);
    _ = sys.unlink(path);
    try sys.writePrivateFile(path, "[console]\npadding = 20\n");
    c.reloadConfig(&dirty);
    try std.testing.expectEqual(@as(u32, 20), c.origin_x);
}

test "Shift+F2 stays blank when its keys are let go, and no modifier is stuck or lost" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    var dirty = false;
    c.handleInput(.{ .key = .{ .code = 42, .value = 1 } }, &dirty);
    c.handleInput(.{ .key = .{ .code = 60, .value = 1 } }, &dirty);
    c.handleInput(.{ .key = .{ .code = 60, .value = 2 } }, &dirty); // still held, repeating
    c.handleInput(.{ .key = .{ .code = 42, .value = 0 } }, &dirty);
    c.handleInput(.{ .key = .{ .code = 60, .value = 0 } }, &dirty);
    try std.testing.expect(c.blanked);
    try std.testing.expect(!c.decoder.shiftHeld());
    c.handleInput(.{ .key = .{ .code = 29, .value = 1 } }, &dirty); // Ctrl wakes it and stays held
    try std.testing.expect(!c.blanked);
    try std.testing.expect(c.decoder.ctrlHeld());
}

test "the fallback font list is bounded, and a file named twice is read once" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 1024, 768);
    var path_name: [96]u8 = undefined;
    const path = sys.testPath(&path_name, "test-fallback.psf");
    _ = sys.unlink(path);
    try sys.writePrivateFile(path, psf.builtin_data[0].data);
    defer _ = sys.unlink(path);
    try c.buildLayout();
    const without = c.fonts.fonts.items.len;
    var thrice: [320]u8 = undefined;
    c.settings.fallback_fonts = try std.fmt.bufPrint(&thrice, "{s} {s} {s}", .{ path, path, path });
    try c.buildLayout();
    try std.testing.expectEqual(without + 1, c.fonts.fonts.items.len);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(a);
    for (1..30) |n| {
        for (0..n) |_| try many.append(a, '/'); // thirty spellings of the same file
        try many.appendSlice(a, path[1..]);
        try many.append(a, ' ');
    }
    c.settings.fallback_fonts = many.items;
    try c.buildLayout();
    try std.testing.expectEqual(without + 8, c.fonts.fonts.items.len);
}

extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn rmdir(path: [*:0]const u8) c_int;
extern fn symlink(target: [*:0]const u8, link: [*:0]const u8) c_int;

test "only changes to settings files reload, a linked one is followed, and logout ends the watch" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    var dir_name: [96]u8 = undefined;
    const dir = sys.testPath(&dir_name, "test-watch");
    var real_name: [96]u8 = undefined;
    const real = sys.testPath(&real_name, "test-watch-real");
    var names: [3][128]u8 = undefined;
    const link = try std.fmt.bufPrintSentinel(&names[0], "{s}/config.toml", .{dir}, 0);
    const other = try std.fmt.bufPrintSentinel(&names[1], "{s}/other", .{dir}, 0);
    const mine = try std.fmt.bufPrintSentinel(&names[2], "{s}/mine.toml", .{real}, 0);
    for ([_][*:0]const u8{ link, other, mine }) |p| _ = sys.unlink(p);
    _ = mkdir(dir, 0o700);
    _ = mkdir(real, 0o700);
    defer {
        for ([_][*:0]const u8{ link, other, mine }) |p| _ = sys.unlink(p);
        _ = rmdir(dir);
        _ = rmdir(real);
    }
    try sys.writePrivateFile(mine, "[console]\n");
    try std.testing.expectEqual(@as(c_int, 0), symlink(mine, link));
    c.conf_watch = inotify_init1(sys.O_CLOEXEC | sys.O_NONBLOCK);
    defer _ = sys.close(c.conf_watch);
    c.watchUserFile(link);
    try sys.writePrivateFile(other, "x");
    try std.testing.expect(!c.settingsFilesChanged());
    _ = sys.unlink(mine); // deleted where the link leads
    try std.testing.expect(c.settingsFilesChanged());
    _ = sys.unlink(link);
    try std.testing.expect(c.settingsFilesChanged());
    c.unwatchUser();
    _ = c.settingsFilesChanged(); // the notice that the watches ended
    try sys.writePrivateFile(link, "[console]\n");
    try std.testing.expect(!c.settingsFilesChanged());
}

test "colours a program set stay through a reload of the settings" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 480);
    try c.buildLayout();
    c.stream.nextSlice("\x1b]11;#ff0000\x07");
    var dirty = false;
    c.reloadConfig(&dirty);
    try std.testing.expectEqual(@as(u8, 255), c.term.colors.background.get().?.r);
    try std.testing.expectEqual(@as(u8, 0), c.term.colors.background.get().?.g);
}

test "a scroll bar drag does not survive leaving the VT" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    c.input = evdev.Input.init(c.allocator);
    c.sb_dragging = true;
    c.releaseDisplayResources();
    try std.testing.expect(!c.sb_dragging);
}

test "the cursor shows on the second half of a wide character" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    try c.buildLayout();
    c.resizeTerminal();
    c.stream.nextSlice("\u{4E2D}");
    try c.state.update(c.allocator, &c.term);
    const bytes = try c.allocator.alignedAlloc(u8, .fromByteUnits(4096), 640 * 384 * 4);
    defer c.allocator.free(bytes);
    @memset(bytes, 0);
    const buf: drm.Buffer = .{ .handle = 0, .fb_id = 0, .pitch = 640 * 4, .size = bytes.len, .width = 640, .height = 384, .pixels = bytes };
    c.renderer.drawRow(&buf, 0, 0, &c.state, 0, .{ .x = 1, .y = 0, .style = .block, .color = .{ .r = 1, .g = 2, .b = 3 } });
    var found = false;
    for (0..c.renderer.cell_h) |y| for (buf.row(@intCast(y))) |px| {
        if (px == 0x010203) found = true;
    };
    try std.testing.expect(found);
}

test "pointer movement inside one cell reports once" {
    const c = try testConsole(std.testing.allocator);
    defer destroyTestConsole(c);
    try useShiftCtrlKeymap(c);
    defer c.keymap.deinit();
    var p: [2]c_int = undefined;
    try std.testing.expect(pipe2(&p, sys.O_NONBLOCK) == 0);
    defer {
        _ = sys.close(p[0]);
        _ = sys.close(p[1]);
        c.pty = .{ .master = -1, .pid = 0 };
    }
    c.pty = .{ .master = p[1], .pid = 0 };
    c.login_running = true;
    defer c.login_running = false;
    setTestOutput(c, 640, 384);
    try c.buildLayout();
    c.resizeTerminal();
    c.stream.nextSlice("\x1b[?1003h\x1b[?1006h");
    var got: [256]u8 = undefined;
    c.pointer_x = 1;
    c.pointer_y = 1;
    c.sendMouse(.motion, null);
    try std.testing.expect(sys.read(p[0], &got, got.len) > 0);
    c.pointer_x = 3;
    c.sendMouse(.motion, null);
    try std.testing.expect(sys.read(p[0], &got, got.len) <= 0);
    c.pointer_x = 20;
    c.sendMouse(.motion, null);
    try std.testing.expect(sys.read(p[0], &got, got.len) > 0);
}

test "of too many pictures the topmost are drawn" {
    var list: [2]vt.RenderState.ImagePlacement = undefined;
    var n: usize = 0;
    var p: vt.RenderState.ImagePlacement = undefined; // only the two fields compared are set
    p.layer = .above_text;
    for ([_]i32{ 1, 2, 9, 0 }) |z| {
        p.z = z;
        Console.keepTopmost(&list, &n, p);
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(i32, 11), list[0].z + list[1].z);
}

/// Two frame buffers in memory, so that tests run the real `draw` and its damage tracking.
const TestScreen = struct {
    c: *Console,
    pixels: [2][]align(4096) u8,

    fn init(c: *Console, w: u16, h: u16) !TestScreen {
        const size = @as(usize, w) * h * 4;
        var self: TestScreen = .{ .c = c, .pixels = undefined };
        for (&self.pixels, 0..) |*p, i| {
            p.* = try c.allocator.alignedAlloc(u8, .fromByteUnits(4096), size);
            @memset(p.*, 0);
            c.bufs[i] = .{ .handle = 0, .fb_id = 0, .pitch = @as(u32, w) * 4, .size = size, .width = w, .height = h, .pixels = p.* };
        }
        c.have_display = true;
        c.markAll();
        return self;
    }

    fn deinit(self: *TestScreen) void {
        for (self.pixels) |p| self.c.allocator.free(p);
        self.c.bufs = .{ null, null };
        self.c.have_display = false;
    }

    /// One turn of the loop: draw, and let the flip complete.
    fn frame(self: *TestScreen) void {
        self.c.draw(0);
        if (!self.c.flip_pending) return;
        self.c.flip_pending = false;
        self.c.back ^= 1;
    }

    /// What is on the screen now.
    fn shown(self: *TestScreen) []const u8 {
        return self.pixels[self.c.back ^ 1];
    }

    /// What is shown must be what drawing everything afresh gives.
    fn expectUpToDate(self: *TestScreen) !void {
        const was = try self.c.allocator.dupe(u8, self.shown());
        defer self.c.allocator.free(was);
        self.c.markAll();
        self.frame();
        try std.testing.expectEqualSlices(u8, self.shown(), was);
        self.frame(); // so that neither buffer still owes a full repaint, which would hide a stale row
    }
};

test "drawing: changed rows reach both buffers, and nothing is drawn while nothing changes" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    try c.buildLayout();
    c.resizeTerminal();
    var screen = try TestScreen.init(c, 640, 384);
    defer screen.deinit();
    screen.frame();
    screen.frame();
    for ([_][]const u8{ "one", " two", "\r\nthree", "\x1b[1;1Hover", "\x1b[?25l", "\x1b[?25h", "\x1b7\x1b[9;1Haway\x1b8", "\x1b[2J" }) |step| {
        const before = c.flip_number;
        c.stream.nextSlice(step);
        screen.frame();
        try std.testing.expect(c.flip_number > before);
        screen.frame(); // the other buffer catches up
        try screen.expectUpToDate();
    }
    screen.frame();
    const idle = c.flip_number;
    for (0..5) |_| screen.frame();
    try std.testing.expectEqual(idle, c.flip_number);
}

test "drawing: blanking is black, and the key help comes and goes" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 1024, 768);
    try c.buildLayout();
    c.resizeTerminal();
    var screen = try TestScreen.init(c, 1024, 768);
    defer screen.deinit();
    c.stream.nextSlice("text on the screen");
    screen.frame();
    const plain = try a.dupe(u8, screen.shown());
    defer a.free(plain);
    c.help_open = true;
    c.markAll();
    screen.frame();
    try std.testing.expect(!std.mem.eql(u8, plain, screen.shown()));
    c.help_open = false;
    c.markAll();
    screen.frame();
    try std.testing.expectEqualSlices(u8, plain, screen.shown());
    c.blanked = true;
    c.markAll();
    screen.frame();
    try std.testing.expect(std.mem.allEqual(u8, screen.shown(), 0));
}

test "drawing: typing repaints only the rows that changed" {
    const a = std.testing.allocator;
    const c = try testConsole(a);
    defer destroyTestConsole(c);
    setTestOutput(c, 640, 384);
    try c.buildLayout();
    c.resizeTerminal();
    var screen = try TestScreen.init(c, 640, 384);
    defer screen.deinit();
    screen.frame();
    screen.frame();
    // A mark far from the cursor survives unless its row is painted again.
    const at = (10 * c.renderer.cell_h * 640 + 5) * 4;
    for (screen.pixels) |p| p[at] = 0x5a;
    c.stream.nextSlice("x");
    screen.frame();
    screen.frame();
    try std.testing.expectEqual(@as(u8, 0x5a), screen.shown()[at]);
}

/// A pipe in place of the login's terminal, to see what is typed into it.
const TestPty = struct {
    c: *Console,
    fds: [2]c_int,

    fn init(c: *Console) !TestPty {
        var fds: [2]c_int = undefined;
        if (pipe2(&fds, sys.O_NONBLOCK) != 0) return error.NoPipe;
        c.pty = .{ .master = fds[1], .pid = 0 };
        c.login_running = true;
        return .{ .c = c, .fds = fds };
    }

    fn deinit(self: *TestPty) void {
        _ = sys.close(self.fds[0]);
        _ = sys.close(self.fds[1]);
        self.c.pty = .{ .master = -1, .pid = 0 };
        self.c.login_running = false;
    }

    fn typed(self: *TestPty, buf: []u8) []const u8 {
        const n = sys.read(self.fds[0], buf.ptr, buf.len);
        return if (n > 0) buf[0..@intCast(n)] else "";
    }
};

test "minimal takes away the font, the fallback fonts and the picture, and leaves the rest" {
    var etc = try @import("tomlcfg.zig").Document.parse(std.testing.allocator, "[console]\nminimal = true\nfont = \"/x.ttf\"\nfallback-fonts = \"/y.ttf\"\nbackground-image = \"/z.png\"\nissue-file = \"/etc/issue\"\ncolor-scheme = \"nord\"\n");
    defer etc.deinit();
    var s = config.Settings.resolve(.{ .etc = &etc }, 1);
    try std.testing.expect(s.minimal);
    try std.testing.expectEqualStrings("/x.ttf", s.font);
    Console.withoutFiles(&s);
    try std.testing.expectEqualStrings("", s.font);
    try std.testing.expectEqualStrings("", s.fallback_fonts);
    try std.testing.expectEqualStrings("", s.background_image);
    try std.testing.expectEqualStrings("/etc/issue", s.issue_file);
    try std.testing.expectEqualStrings("nord", s.color_scheme);
    // On unless the administrator says otherwise.
    try std.testing.expect(config.Settings.resolve(.{}, 1).minimal);
    var off = try @import("tomlcfg.zig").Document.parse(std.testing.allocator, "[console]\nminimal = false\n");
    defer off.deinit();
    try std.testing.expect(!config.Settings.resolve(.{ .etc = &off }, 1).minimal);
}
