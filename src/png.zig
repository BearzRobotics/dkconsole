// SPDX-License-Identifier: GPL-2.0-or-later
//! A PNG writer for screenshots: 8-bit RGB, no filtering, and "stored" (uncompressed) deflate
//! blocks. The files are large (a 1920x1080 screen is about 6 MB) but every viewer reads
//! them, and writing needs no compressor.

const std = @import("std");

const signature = "\x89PNG\r\n\x1a\n";
const max_block = 65535;

fn chunk(out: *std.ArrayList(u8), gpa: std.mem.Allocator, kind: *const [4]u8, body: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(body.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, body);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(body);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(gpa, &c);
}

/// `rgb` is `width * height * 3` bytes, rows from the top. The caller frees the result.
pub fn encodeRgb(gpa: std.mem.Allocator, width: u32, height: u32, rgb: []const u8) ![]u8 {
    if (width == 0 or height == 0 or rgb.len != @as(usize, width) * height * 3) return error.InvalidSize;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bits per channel
    ihdr[9] = 2; // truecolour
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(&out, gpa, "IHDR", &ihdr);

    // The scanlines, each led by filter type 0, inside a zlib stream of stored blocks.
    const row_bytes = @as(usize, width) * 3;
    const raw_len = (row_bytes + 1) * height;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    try idat.ensureTotalCapacity(gpa, raw_len + raw_len / max_block * 5 + 16);
    idat.appendSliceAssumeCapacity(&.{ 0x78, 0x01 });
    var adler: std.hash.Adler32 = .{};
    var block: [max_block]u8 = undefined;
    var filled: usize = 0;
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row = rgb[y * row_bytes ..][0..row_bytes];
        var line_start: usize = 0;
        var first = true;
        while (first or line_start < row.len) {
            // A scanline can straddle blocks: the filter byte, then the pixels.
            if (first) {
                if (filled == max_block) try flushBlock(&idat, gpa, block[0..filled], false, &adler, &filled);
                block[filled] = 0;
                filled += 1;
                first = false;
            }
            const room = max_block - filled;
            const take = @min(room, row.len - line_start);
            @memcpy(block[filled..][0..take], row[line_start..][0..take]);
            filled += take;
            line_start += take;
            if (line_start < row.len) try flushBlock(&idat, gpa, block[0..filled], false, &adler, &filled);
        }
    }
    try flushBlock(&idat, gpa, block[0..filled], true, &adler, &filled);
    var a: [4]u8 = undefined;
    std.mem.writeInt(u32, &a, adler.adler, .big);
    try idat.appendSlice(gpa, &a);
    try chunk(&out, gpa, "IDAT", idat.items);
    try chunk(&out, gpa, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn flushBlock(idat: *std.ArrayList(u8), gpa: std.mem.Allocator, data: []const u8, last: bool, adler: *std.hash.Adler32, filled: *usize) !void {
    var head: [5]u8 = undefined;
    head[0] = @intFromBool(last);
    std.mem.writeInt(u16, head[1..3], @intCast(data.len), .little);
    std.mem.writeInt(u16, head[3..5], ~@as(u16, @intCast(data.len)), .little);
    try idat.appendSlice(gpa, &head);
    try idat.appendSlice(gpa, data);
    adler.update(data);
    filled.* = 0;
}

test "a PNG has a valid signature, header, checksums and the pixels back" {
    const a = std.testing.allocator;
    // 300 x 100 spans several stored blocks (300 * 3 + 1 = 901 bytes a row, 90,100 in all).
    const w = 300;
    const h = 100;
    const rgb = try a.alloc(u8, w * h * 3);
    defer a.free(rgb);
    for (rgb, 0..) |*b, i| b.* = @truncate(i * 7 + i / 251);
    const png = try encodeRgb(a, w, h, rgb);
    defer a.free(png);
    try std.testing.expectEqualStrings(signature, png[0..8]);
    try std.testing.expectEqual(@as(u32, w), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, h), std.mem.readInt(u32, png[20..24], .big));

    // Walk the chunks, check each CRC, and gather the IDAT body.
    var pos: usize = 8;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(a);
    var saw_end = false;
    while (pos < png.len) {
        const len = std.mem.readInt(u32, png[pos..][0..4], .big);
        const kind = png[pos + 4 ..][0..4];
        const body = png[pos + 8 ..][0..len];
        var crc = std.hash.Crc32.init();
        crc.update(kind);
        crc.update(body);
        try std.testing.expectEqual(crc.final(), std.mem.readInt(u32, png[pos + 8 + len ..][0..4], .big));
        if (std.mem.eql(u8, kind, "IDAT")) try idat.appendSlice(a, body);
        if (std.mem.eql(u8, kind, "IEND")) saw_end = true;
        pos += 12 + len;
    }
    try std.testing.expect(saw_end);

    // Un-store the zlib stream and compare with the scanlines.
    try std.testing.expectEqual(@as(u8, 0x78), idat.items[0]);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    var p: usize = 2;
    while (true) {
        const last = idat.items[p] & 1 == 1;
        const n = std.mem.readInt(u16, idat.items[p + 1 ..][0..2], .little);
        try std.testing.expectEqual(~n, std.mem.readInt(u16, idat.items[p + 3 ..][0..2], .little));
        try raw.appendSlice(a, idat.items[p + 5 ..][0..n]);
        p += 5 + @as(usize, n);
        if (last) break;
    }
    try std.testing.expectEqual(std.hash.Adler32.hash(raw.items), std.mem.readInt(u32, idat.items[p..][0..4], .big));
    try std.testing.expectEqual(@as(usize, (w * 3 + 1) * h), raw.items.len);
    for (0..h) |y| {
        try std.testing.expectEqual(@as(u8, 0), raw.items[y * (w * 3 + 1)]);
        try std.testing.expectEqualSlices(u8, rgb[y * w * 3 ..][0 .. w * 3], raw.items[y * (w * 3 + 1) + 1 ..][0 .. w * 3]);
    }
}

test "a size that does not match the pixels is refused" {
    try std.testing.expectError(error.InvalidSize, encodeRgb(std.testing.allocator, 2, 2, &.{ 1, 2, 3 }));
    try std.testing.expectError(error.InvalidSize, encodeRgb(std.testing.allocator, 0, 2, &.{}));
}
