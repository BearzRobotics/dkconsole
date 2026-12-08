// SPDX-License-Identifier: GPL-2.0-or-later
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Drop debug information (default: all builds but Debug)") orelse (optimize != .debug);

    // simd=false leaves out simdutf and highway, which are C++ (spec: Dependencies).
    const dkterm = b.dependency("dkterm", .{ .target = target, .optimize = optimize, .simd = false });
    const toml = b.dependency("toml", .{ .target = target, .optimize = optimize });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", @import("build.zig.zon").version);
    mod.addOptions("build_options", opts);
    mod.addImport("termcore", dkterm.module("termcore"));
    mod.addImport("toml", toml.module("toml"));
    const zigimg = b.dependency("zigimg", .{ .target = target, .optimize = optimize });
    mod.addImport("zigimg", zigimg.module("zigimg"));
    mod.addImport("ghostty-vt", dkterm.module("ghostty-vt"));
    mod.addAnonymousImport("spleen16", .{ .root_source_file = b.path("third_party/spleen/spleen-8x16.psfu") });
    mod.addAnonymousImport("spleen24", .{ .root_source_file = b.path("third_party/spleen/spleen-12x24.psfu") });
    mod.addAnonymousImport("spleen32", .{ .root_source_file = b.path("third_party/spleen/spleen-16x32.psfu") });
    mod.addAnonymousImport("spleen64", .{ .root_source_file = b.path("third_party/spleen/spleen-32x64.psfu") });
    const truetype = b.createModule(.{ .root_source_file = b.path("src/truetype.zig"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addImport("truetype", truetype);

    // The drawing, fonts and settings for another program (src/ui.zig says how to take it).
    const ui = b.addModule("dkconsole-ui", .{ .root_source_file = b.path("src/ui.zig"), .target = target, .optimize = optimize, .link_libc = true });
    ui.addImport("ghostty-vt", dkterm.module("ghostty-vt"));
    ui.addImport("termcore", dkterm.module("termcore"));
    ui.addImport("toml", toml.module("toml"));
    ui.addImport("truetype", truetype);
    for ([_][]const u8{ "16", "24", "32", "64" }, [_][]const u8{ "8x16", "12x24", "16x32", "32x64" }) |height, size| {
        ui.addAnonymousImport(b.fmt("spleen{s}", .{height}), .{ .root_source_file = b.path(b.fmt("third_party/spleen/spleen-{s}.psfu", .{size})) });
    }

    const exe = b.addExecutable(.{ .name = "dkconsole", .root_module = mod });
    // A rescue system must not need a dynamic loader.
    if (target.result.abi.isMusl()) exe.linkage = .static;
    b.installArtifact(exe);
    b.installFile("data/config.example.toml", "share/dkconsole/config.example.toml");
    b.installFile("man/dkconsole.1", "share/man/man1/dkconsole.1");
    b.installFile("man/dkconsole.toml.5", "share/man/man5/dkconsole.toml.5");

    // Service files, so a package does not have to write its own: dinit services dktty1 to dktty9
    // and systemd units dktty1.service to dktty9.service, each set made from one source file.
    // None is enabled; the distribution picks the VTs. Paths are relative to the install prefix: a
    // package that wants /etc/dinit.d with prefix /usr passes -Ddinit-dir=../etc/dinit.d.
    const dinit_dir = b.option([]const u8, "dinit-dir", "Where to install the dinit services (default: etc/dinit.d)") orelse "etc/dinit.d";
    const systemd_dir = b.option([]const u8, "systemd-dir", "Where to install the systemd unit (default: lib/systemd/system)") orelse "lib/systemd/system";
    const dktty_in = @embedFile("data/dinit.d/dktty.in");
    const dktty_service_in = @embedFile("data/systemd/dktty.service.in");
    const dinit_files = b.addWriteFiles();
    var vt: u8 = 1;
    while (vt <= 9) : (vt += 1) {
        const name = b.fmt("dktty{d}", .{vt});
        const text = std.mem.replaceOwned(u8, b.allocator, dktty_in, "@VT@", b.fmt("{d}", .{vt})) catch @panic("OOM");
        b.getInstallStep().dependOn(&b.addInstallFile(dinit_files.add(name, text), b.fmt("{s}/{s}", .{ dinit_dir, name })).step);
        const unit = b.fmt("dktty{d}.service", .{vt});
        const unit_text = std.mem.replaceOwned(u8, b.allocator, dktty_service_in, "@VT@", b.fmt("{d}", .{vt})) catch @panic("OOM");
        b.getInstallStep().dependOn(&b.addInstallFile(dinit_files.add(unit, unit_text), b.fmt("{s}/{s}", .{ systemd_dir, unit })).step);
    }

    const tests = b.step("test", "Run the tests");
    // `zig build test -Dtest-filter=text` runs only the tests whose name has `text`.
    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this") orelse &.{};
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod, .filters = filters })).step);
    // A module runs only its own tests.
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = truetype, .filters = filters })).step);
    const as_consumer = b.createModule(.{ .root_source_file = b.path("src/ui_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    as_consumer.addImport("dkconsole-ui", ui);
    as_consumer.addImport("ghostty-vt", dkterm.module("ghostty-vt"));
    as_consumer.addImport("termcore", dkterm.module("termcore"));
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = as_consumer, .filters = filters })).step);
}
