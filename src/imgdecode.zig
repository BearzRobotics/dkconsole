// SPDX-License-Identifier: GPL-2.0-or-later
//! Image decoding to 8-bit RGBA, on the vendored zigimg (third_party/zigimg). A copy of
//! util-terminal's src/media/image/decode.zig, unchanged but for this note.
//! Knows nothing about terminals (ai/SPEC.md §9).
//!
//! Safety measures, taken over from dkde's `src/imgcodec` (same author and
//! project family), which found by mutation testing that zigimg can panic or
//! over-allocate on hostile files:
//!   - only formats on an allowlist reach zigimg (`trusted`);
//!   - the pixel count the header claims is checked before anything is
//!     allocated for it (`headerPixels`, `max_pixels`).
//!   - on Linux the decoder runs in a forked child, so a panic or a runaway
//!     decode ends the child, not the program (`runIsolated`).

const std = @import("std");
const builtin = @import("builtin");
const zigimg = @import("zigimg");

pub const Error = error{ Unsupported, TooBig, OutOfMemory, Busy };

/// 8-bit RGBA, straight (not premultiplied) alpha, rows top to bottom.
pub const Decoded = struct {
    width: usize,
    height: usize,
    rgba: []u8,

    pub fn deinit(self: Decoded, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
    }
};

/// Largest picture accepted (width * height). The console sets it from `image-max-megapixels`; the
/// default is 50 million, which takes in an 8K screen (33) and a phone's photo. 4 bytes each, so the
/// biggest is 200 MB of RGBA, and decoding one takes a second or so, during which the console waits.
pub var max_pixels: usize = 50 * 1000 * 1000;

/// Whether decoding runs in a child process (see `runIsolated`). Tests of
/// the decoder itself may turn it off; programs should leave it on.
pub var isolate_decoding: bool = true;

/// Decode any allowlisted format. For animated files this is the first frame.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    if (!trusted(bytes)) return error.Unsupported;
    // The console waits while a picture decodes, so it does not take long ones back to back.
    const began = nowMs();
    if (began < not_before_ms) return error.Busy;
    defer if (restAfter(began, nowMs())) |until| {
        not_before_ms = until;
    };
    // zigimg takes its memory as the header asks, so the header is read first:
    // a file of a few bytes can claim a picture of gigabytes.
    const claimed = headerPixels(bytes) orelse return error.Unsupported;
    if (claimed > max_pixels) return error.TooBig;
    return run(allocator, claimed, bytes, decodeWork);
}

/// `decode` for a picture named in the settings: the same checks, but no waiting after a slow one,
/// which is there to hold back what programs send.
pub fn decodeConfigured(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    const wait = not_before_ms;
    not_before_ms = 0;
    defer not_before_ms = wait;
    return decode(allocator, bytes);
}

/// A decode that takes this long (milliseconds) makes the next ones wait `rest_factor` times as long,
/// so that pictures cannot keep the console busy more than a quarter of the time.
const slow_decode_ms = 100;

/// Until when pictures wait after one that was decoded from `began` to `ended`, if they have to.
fn restAfter(began: i64, ended: i64) ?i64 {
    const took = ended - began;
    return if (took >= slow_decode_ms) ended + took * rest_factor else null;
}
const rest_factor = 3;
var not_before_ms: i64 = 0;

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// Width and height of a decoded picture.
const Dim = struct { width: usize, height: usize };

/// zigimg's decoding, writing RGBA into `dest`. Its memory comes from a pool
/// of its own that is thrown away whole: on some damaged files zigimg does not
/// free what it took. `error.TooBig` if the picture does not fit `dest`.
fn decodeWork(bytes: []const u8, dest: []u8) Error!Dim {
    var pool: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer pool.deinit();
    const scratch = pool.allocator();
    var img = zigimg.Image.fromMemory(scratch, bytes) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unsupported,
    };
    if (img.width * img.height > max_pixels) return error.TooBig;
    img.convert(scratch, .rgba32) catch return error.Unsupported;
    const px = img.pixels.rgba32;
    if (dest.len < px.len * 4) return error.TooBig;
    for (px, 0..) |p, i| {
        dest[i * 4] = p.r;
        dest[i * 4 + 1] = p.g;
        dest[i * 4 + 2] = p.b;
        dest[i * 4 + 3] = p.a;
    }
    return .{ .width = img.width, .height = img.height };
}

/// Run `work` (in a child process when possible) and return its pixels in
/// memory from `allocator`.
fn run(allocator: std.mem.Allocator, claimed: u64, input: []const u8, comptime work: fn ([]const u8, []u8) Error!Dim) Error!Decoded {
    const pixel_bytes = std.math.mul(usize, std.math.cast(usize, claimed) orelse return error.TooBig, 4) catch return error.TooBig;
    if (isolate_decoding and can_isolate) {
        // With no child (no memory, no processes) the picture is refused: its bytes come from whatever
        // is running, and are not to be parsed inside the console itself.
        return runIsolated(allocator, pixel_bytes, input, work) catch |e| switch (e) {
            error.NoChild => error.OutOfMemory,
            else => |real| real,
        };
    }
    const buf = try allocator.alloc(u8, pixel_bytes);
    defer allocator.free(buf);
    const dim = try work(input, buf);
    return finish(allocator, dim, buf);
}

/// Copy the `dim` picture out of `buf` into its own allocation.
fn finish(allocator: std.mem.Allocator, dim: Dim, buf: []const u8) Error!Decoded {
    const len = std.math.mul(usize, std.math.mul(usize, dim.width, dim.height) catch return error.Unsupported, 4) catch return error.Unsupported;
    if (len > buf.len) return error.Unsupported;
    return .{ .width = dim.width, .height = dim.height, .rgba = try allocator.dupe(u8, buf[0..len]) };
}

const can_isolate = builtin.os.tag == .linux;
const linux = std.os.linux;
const vt = @import("vt.zig");

/// What a decoding child leaves for its parent, in shared memory, ahead of the
/// pixels. `state` is written last.
const Shared = extern struct { state: u32, width: u64, height: u64 };
const State = enum(u32) { pending = 0, ok = 1, too_big = 2, out_of_memory = 3, unsupported = 4 };

/// Longest a decoding child may use the CPU, in seconds; the kernel then kills
/// it (RLIMIT_CPU).
const child_cpu_seconds = 5;

/// What the decoder child may be: nobody, with no files open and no way to gain rights.
const unprivileged_id = 65534;

/// Everything a decoding child gives up before it touches the data. Returns false if it could not give
/// up what it should, in which case it must not decode: it would be running as root.
fn dropRights(address_space: usize) bool {
    _ = linux.setrlimit(.CPU, &.{ .cur = child_cpu_seconds, .max = child_cpu_seconds });
    // Every descriptor the console has (the display, the session's terminal, the logs) is closed;
    // the shared memory with the pixels stays, it is not a descriptor.
    if (linux.errno(linux.close_range(0, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) {
        var fd: linux.fd_t = 0;
        while (fd < 1024) : (fd += 1) _ = linux.close(fd);
    }
    // No more memory than the picture and the work on it can need, and no new processes.
    _ = linux.setrlimit(.AS, &.{ .cur = address_space, .max = address_space });
    _ = linux.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 });
    if (linux.errno(linux.prctl(38, 1, 0, 0, 0)) != .SUCCESS) return false; // PR_SET_NO_NEW_PRIVS
    if (linux.geteuid() == 0) {
        const none: [0]linux.gid_t = .{};
        if (linux.errno(linux.setgroups(0, &none)) != .SUCCESS) return false;
        if (linux.errno(linux.setresgid(unprivileged_id, unprivileged_id, unprivileged_id)) != .SUCCESS) return false;
        if (linux.errno(linux.setresuid(unprivileged_id, unprivileged_id, unprivileged_id)) != .SUCCESS) return false;
    }
    return true;
}

/// The address space this process has mapped, in bytes; 0 if the kernel will not say.
fn mappedBytes() usize {
    const fd = linux.open("/proc/self/statm", .{}, 0);
    if (linux.errno(fd) != .SUCCESS) return 0;
    defer _ = linux.close(@intCast(fd));
    var buf: [128]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return 0;
    var words = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    const pages = std.fmt.parseInt(usize, words.next() orelse "", 10) catch return 0;
    return pages *| std.heap.pageSize();
}

/// zigimg can panic (ending the whole program) on damaged files, for example a
/// PNG chunk length near 2^32 or JPEG run lengths past a block (dkde notes
/// PARSE-014 and R2-IMG-001). None of that is visible from the header, so the
/// decoding runs in a forked child: if it dies, the file is reported as
/// `error.Unsupported` and the caller carries on. The pixels come back through
/// anonymous memory the two share. Linux only; other systems decode in-process.
fn runIsolated(allocator: std.mem.Allocator, pixel_bytes: usize, input: []const u8, comptime work: fn ([]const u8, []u8) Error!Dim) (Error || error{NoChild})!Decoded {
    const total = std.math.add(usize, @sizeOf(Shared), pixel_bytes) catch return error.TooBig;
    const m = linux.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (linux.errno(m) != .SUCCESS) return error.NoChild;
    const base: [*]u8 = @ptrFromInt(m);
    defer _ = linux.munmap(base, total);
    const shared: *volatile Shared = @ptrCast(@alignCast(base));
    shared.state = @backingInt(State.pending);
    const pixels = base[@sizeOf(Shared)..total];

    // The child inherits everything the program has mapped, and its memory limit counts that too.
    const inherited = mappedBytes();
    // libc's fork, not the system call: musl must learn the child's thread id, or abort() there
    // signals the parent.
    const forked = std.c.fork();
    if (forked < 0) return error.NoChild;
    if (forked == 0) {
        vt.forgetTaken();
        // The child. Nothing here returns: exit_group skips every handler the
        // parent installed. Its stderr is closed so a panic's trace is not
        // shown; the parent reports what happened.
        // Memory beyond that: several times the pixels for the work on them, and some headroom.
        const room = std.math.mul(usize, total, 6) catch std.math.maxInt(usize);
        if (!dropRights(inherited +| room +| (256 << 20))) linux.exit_group(1);
        if (work(input, pixels)) |dim| {
            shared.width = dim.width;
            shared.height = dim.height;
            shared.state = @backingInt(State.ok);
        } else |e| shared.state = @backingInt(switch (e) {
            error.TooBig => State.too_big,
            error.OutOfMemory => State.out_of_memory,
            error.Unsupported, error.Busy => State.unsupported,
        });
        linux.exit_group(0);
    }

    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(@intCast(forked), &status, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Unsupported,
        }
    }
    const raw: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(raw) or linux.W.EXITSTATUS(raw) != 0) {
        // Panicked, killed or ran out of CPU time: damaged in a way the decoder cannot take. (Exit status
        // 1 is the child failing to give up its rights; there is nobody to tell but the log.)
        std.log.scoped(.imgdecode).warn("decoder child ended abnormally: wait status 0x{x}", .{raw});
        return error.Unsupported;
    }
    switch (@as(State, @fromBackingInt(@intCast(shared.state)))) {
        .ok => {},
        .too_big => return error.TooBig,
        .out_of_memory => return error.OutOfMemory,
        .pending, .unsupported => return error.Unsupported,
    }
    const width = std.math.cast(usize, shared.width) orelse return error.Unsupported;
    const height = std.math.cast(usize, shared.height) orelse return error.Unsupported;
    return finish(allocator, .{ .width = width, .height = height }, pixels);
}

fn big16(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

/// How many pixels a file of a trusted format will take to decode, by its own
/// account; null when that cannot be read. For a GIF, every frame's.
pub fn headerPixels(b: []const u8) ?u64 {
    if (std.mem.startsWith(u8, b, "\x89PNG")) {
        if (b.len < 24 or !std.mem.eql(u8, b[12..16], "IHDR")) return null;
        return @as(u64, std.mem.readInt(u32, b[16..20], .big)) *| std.mem.readInt(u32, b[20..24], .big);
    }
    if (std.mem.startsWith(u8, b, "\xff\xd8")) {
        var i: usize = 2;
        while (i + 4 <= b.len) {
            if (b[i] != 0xFF) return null;
            const marker = b[i + 1];
            if (marker == 0xFF) {
                i += 1;
                continue;
            }
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
                if (i + 9 > b.len) return null;
                return big16(b, i + 5) * big16(b, i + 7);
            }
            if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
                i += 2;
                continue;
            }
            i += 2 + @as(usize, @intCast(big16(b, i + 2)));
        }
        return null;
    }
    if (std.mem.startsWith(u8, b, "GIF8")) return gifPixels(b);
    if (std.mem.startsWith(u8, b, "BM")) {
        if (b.len < 26) return null;
        const header = std.mem.readInt(u32, b[14..18], .little);
        if (header == 12) return @as(u64, std.mem.readInt(u16, b[18..20], .little)) * std.mem.readInt(u16, b[20..22], .little);
        const width = std.mem.readInt(i32, b[18..22], .little);
        const height = std.mem.readInt(i32, b[22..26], .little);
        return @as(u64, @abs(width)) *| @abs(height);
    }
    if (std.mem.startsWith(u8, b, "qoif")) {
        if (b.len < 12) return null;
        return @as(u64, std.mem.readInt(u32, b[4..8], .big)) *| std.mem.readInt(u32, b[8..12], .big);
    }
    return netpbmPixels(b);
}

/// The screen times the number of frames: all of them are decoded.
fn gifPixels(b: []const u8) ?u64 {
    if (b.len < 13) return null;
    const screen = @as(u64, std.mem.readInt(u16, b[6..8], .little)) * std.mem.readInt(u16, b[8..10], .little);
    var largest = screen;
    var frames: u64 = 0;
    var i: usize = 13;
    if (b[10] & 0x80 != 0) i += @as(usize, 3) << @intCast((b[10] & 7) + 1);
    while (i < b.len) {
        const kind = b[i];
        i += 1;
        if (kind == 0x21) {
            i += 1; // the extension's label
        } else if (kind == 0x2C) {
            if (i + 9 > b.len) break;
            largest = @max(largest, @as(u64, std.mem.readInt(u16, b[i + 4 ..][0..2], .little)) * std.mem.readInt(u16, b[i + 6 ..][0..2], .little));
            frames += 1;
            const flags = b[i + 8];
            i += 9;
            if (flags & 0x80 != 0) i += @as(usize, 3) << @intCast((flags & 7) + 1);
            i += 1; // the smallest code size
        } else break;
        // Data in blocks, ended by an empty one.
        while (i < b.len and b[i] != 0) i += @as(usize, b[i]) + 1;
        i += 1;
    }
    return largest *| @max(frames, 1);
}

fn netpbmPixels(b: []const u8) ?u64 {
    if (b.len < 3 or b[0] != 'P') return null;
    const pam = b[1] == '7';
    var words = std.mem.tokenizeAny(u8, b[2..@min(b.len, 4096)], " \t\r\n");
    var width: ?u64 = null;
    var height: ?u64 = null;
    while (words.next()) |word| {
        if (word[0] == '#') {
            // A comment runs to the end of its line.
            const rest = words.buffer[words.index - word.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
            words.index = words.index - word.len + end;
            continue;
        }
        if (pam) {
            if (std.mem.eql(u8, word, "WIDTH")) width = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
            if (std.mem.eql(u8, word, "HEIGHT")) height = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
            if (std.mem.eql(u8, word, "ENDHDR")) break;
        } else {
            const n = std.fmt.parseInt(u64, word, 10) catch return null;
            if (width == null) width = n else {
                height = n;
                break;
            }
        }
    }
    return (width orelse return null) *| (height orelse return null);
}

/// Whether `bytes` start as a format zigimg may be given.
fn trusted(bytes: []const u8) bool {
    const starts = [_][]const u8{ "\x89PNG\r\n\x1a\n", "\xff\xd8\xff", "GIF87a", "GIF89a", "BM", "qoif" };
    for (starts) |s| if (std.mem.startsWith(u8, bytes, s)) return true;
    // PBM, PGM, PPM and PAM: "P1" to "P7" and white space.
    return bytes.len > 2 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '7' and std.ascii.isWhitespace(bytes[2]);
}

test "a picture too large is refused from its header, before anything is taken for it" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const huge = [_][]const u8{
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\xff\xff\x00\x00\xff\xff\x08\x06\x00\x00\x00",
        "\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\xff\xff\xff\xff\x03",
        "GIF89a\xff\xff\xff\xff\x00\x00\x00",
        "BM\x00\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00\x00\x00\x01\x00\x00\x00\xff\xff",
        "qoif\x00\x00\xff\xff\x00\x00\xff\xff\x04\x00",
        "P6\n# 5 5\n65535 65535\n255\n",
        "P7\nWIDTH 65535\nHEIGHT 65535\nDEPTH 4\nENDHDR\n",
    };
    for (huge) |bytes| try std.testing.expectError(error.TooBig, decode(failing.allocator(), bytes));
    // Sizes that cannot be read are not handed on.
    try std.testing.expectError(error.Unsupported, decode(failing.allocator(), "P6\n"));
    try std.testing.expectError(error.Unsupported, decode(failing.allocator(), "\xff\xd8\xff\xd9"));
    try std.testing.expectEqual(@as(?u64, 6), headerPixels("P5\n# note\n3 2\n255\n"));
    // Three frames of a 10 by 10 screen are 300 pixels.
    const frame = "\x2c\x00\x00\x00\x00\x0a\x00\x0a\x00\x00\x02\x01\x00\x00";
    try std.testing.expectEqual(@as(?u64, 300), headerPixels("GIF89a\x0a\x00\x0a\x00\x00\x00\x00" ++ frame ++ frame ++ frame ++ "\x3b"));
}

/// 2x2 RGBA PNG: red, green / blue, white at alpha 128.
pub const test_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x02\x08\x06\x00\x00\x00\x72\xb6\x0d\x24\x00\x00\x00\x13\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x0c\x81\x34\x08\x34\x00\x00\x49\x49\x09\x78\x28\xa0\xdb\x77\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

test "decodes a small PNG to RGBA" {
    const t = std.testing;
    const d = try decode(t.allocator, test_png);
    defer d.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), d.width);
    try t.expectEqual(@as(usize, 2), d.height);
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 128 }, d.rgba);
}

test "unlisted and damaged input is refused, not decoded" {
    const t = std.testing;
    try t.expectError(error.Unsupported, decode(t.allocator, "II*\x00junk")); // TIFF: not on the allowlist
    try t.expectError(error.Unsupported, decode(t.allocator, ""));
    try t.expectError(error.Unsupported, decode(t.allocator, test_png[0..20])); // header cut short
    // Cut inside the pixel data: an error, never pixels.
    if (decode(t.allocator, test_png[0 .. test_png.len - 20])) |d| {
        d.deinit(t.allocator);
        return error.TestUnexpectedResult;
    } else |_| {}
}

// ---- isolation ----------------------------------------------------------

fn okWork(_: []const u8, dest: []u8) Error!Dim {
    @memset(dest[0..8], 7);
    return .{ .width = 2, .height = 1 };
}
fn panicWork(_: []const u8, _: []u8) Error!Dim {
    @panic("simulated decoder panic");
}
fn bigWork(_: []const u8, _: []u8) Error!Dim {
    return error.TooBig;
}
fn lyingWork(_: []const u8, dest: []u8) Error!Dim {
    @memset(dest, 1);
    return .{ .width = 1 << 40, .height = 1 << 40 }; // claims more than it wrote
}

test "a child that returns pixels delivers them" {
    if (!can_isolate) return error.SkipZigTest;
    const d = try run(std.testing.allocator, 2, "", okWork);
    defer d.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), d.width);
    try std.testing.expectEqualSlices(u8, &.{ 7, 7, 7, 7, 7, 7, 7, 7 }, d.rgba);
}

test "a panic in the child is an error here, not the end of the program" {
    if (!can_isolate) return error.SkipZigTest;
    try std.testing.expectError(error.Unsupported, run(std.testing.allocator, 2, "", panicWork));
    // And the parent keeps working afterwards.
    const d = try run(std.testing.allocator, 2, "", okWork);
    d.deinit(std.testing.allocator);
}

test "the child's error kinds reach the caller" {
    if (!can_isolate) return error.SkipZigTest;
    try std.testing.expectError(error.TooBig, run(std.testing.allocator, 2, "", bigWork));
    try std.testing.expectError(error.Unsupported, run(std.testing.allocator, 2, "", lyingWork));
}

test "without isolation the same work runs here" {
    const old = isolate_decoding;
    isolate_decoding = false;
    defer isolate_decoding = old;
    const d = try run(std.testing.allocator, 2, "", okWork);
    defer d.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), d.width);
}

/// What the decoder child is like: its user id, how many files it has open, and whether it can gain rights.
fn probeWork(_: []const u8, dest: []u8) Error!Dim {
    @memset(dest, 0);
    var fds: usize = 0;
    if (std.c.opendir("/proc/self/fd")) |d| {
        // The directory itself takes one descriptor.
        while (std.c.readdir(d)) |e| {
            if (e.name[0] != '.') fds += 1;
        }
        _ = std.c.closedir(d);
    }
    var no_new_privs: usize = 0;
    if (linux.errno(linux.prctl(39, 0, 0, 0, 0)) == .SUCCESS) no_new_privs = linux.prctl(39, 0, 0, 0, 0); // PR_GET_NO_NEW_PRIVS
    // Handed back as three 32-bit numbers in the pixels: user id, descriptors, no_new_privs.
    std.mem.writeInt(u32, dest[0..4], linux.geteuid(), .little);
    std.mem.writeInt(u32, dest[4..8], @intCast(fds), .little);
    std.mem.writeInt(u32, dest[8..12], @intCast(no_new_privs), .little);
    return .{ .width = 3, .height = 1 };
}

test "the decoding child has no files open, cannot gain rights, and is nobody when it started as root" {
    if (!can_isolate) return error.SkipZigTest;
    const d = try run(std.testing.allocator, 3, "", probeWork);
    defer d.deinit(std.testing.allocator);
    const uid: usize = std.mem.readInt(u32, d.rgba[0..4], .little);
    const fds: usize = std.mem.readInt(u32, d.rgba[4..8], .little);
    const nnp: usize = std.mem.readInt(u32, d.rgba[8..12], .little);
    try std.testing.expectEqual(@as(usize, 1), nnp);
    // Only the directory being listed.
    try std.testing.expect(fds <= 1);
    if (linux.geteuid() == 0) {
        try std.testing.expectEqual(@as(usize, unprivileged_id), uid);
    } else {
        // Not root: nothing to give up, the user stays what it was. (Run the tests as root to check the drop.)
        try std.testing.expectEqual(@as(usize, linux.geteuid()), uid);
    }
}

test "pictures that keep the console busy are made to wait, short ones are not" {
    const old = not_before_ms;
    defer not_before_ms = old;
    not_before_ms = 0;
    if (decode(std.testing.allocator, test_png)) |d| d.deinit(std.testing.allocator) else |_| {}
    try std.testing.expect(not_before_ms == 0 or nowMs() >= not_before_ms - 50); // a quick one sets no rest
    try std.testing.expectEqual(@as(?i64, null), restAfter(1000, 1099));
    try std.testing.expectEqual(@as(?i64, 1200 + 600), restAfter(1000, 1200));
    not_before_ms = nowMs() + 10_000;
    try std.testing.expectError(error.Busy, decode(std.testing.allocator, test_png));
    not_before_ms = 0;
}

test "the largest accepted picture is the setting's, and a larger one is refused from the header" {
    const old = max_pixels;
    defer max_pixels = old;
    max_pixels = 3; // test_png has 4 pixels
    try std.testing.expectError(error.TooBig, decode(std.testing.allocator, test_png));
    max_pixels = 4;
    const d = try decode(std.testing.allocator, test_png);
    d.deinit(std.testing.allocator);
}

test "a program that has much memory mapped can still decode in the child" {
    // More than the child's whole allowance for a small picture, mapped and never touched.
    const size = 1 << 30;
    const m = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (linux.errno(m) != .SUCCESS) return error.SkipZigTest;
    defer _ = linux.munmap(@ptrFromInt(m), size);
    const img = try decodeConfigured(std.testing.allocator, test_png);
    img.deinit(std.testing.allocator);
}

test "with no child for the decoder the picture is refused, not parsed here" {
    if (!can_isolate or linux.geteuid() == 0) return error.SkipZigTest; // root is not held to the limit
    var old: linux.rlimit = undefined;
    _ = linux.getrlimit(.NPROC, &old);
    _ = linux.setrlimit(.NPROC, &.{ .cur = 1, .max = old.max });
    defer _ = linux.setrlimit(.NPROC, &old);
    const Work = struct {
        fn one(_: []const u8, dest: []u8) Error!Dim {
            @memset(dest, 0);
            return .{ .width = 1, .height = 1 };
        }
    };
    try std.testing.expectError(error.OutOfMemory, run(std.testing.allocator, 1, "", Work.one));
}

fn takenWork(_: []const u8, _: []u8) Error!Dim {
    return if (vt.hasTaken()) error.Unsupported else error.TooBig;
}

test "the child has no VT to hand back when it crashes" {
    if (!can_isolate) return error.SkipZigTest;
    vt.pretendTaken(1000);
    defer vt.forgetTaken();
    try std.testing.expectError(error.TooBig, run(std.testing.allocator, 2, "", takenWork));
}
