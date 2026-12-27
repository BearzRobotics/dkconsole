// SPDX-License-Identifier: GPL-2.0-or-later
//! What another program can use of dkconsole to look and behave like it: the drawing code, the
//! fonts and the settings. Nothing here touches a display, an input device or a login. The build
//! offers it as the module `dkconsole-ui`.
//!
//! The module imports `ghostty-vt`, `termcore`, `toml` and `truetype`. A program with its own
//! DKTermCore must put its `ghostty-vt` and `termcore` in place of the module's, or the terminal
//! types it passes in will not be the ones the renderer expects:
//!
//!     const ui = b.dependency("dkconsole", .{ .target = target, .optimize = optimize }).module("dkconsole-ui");
//!     ui.addImport("ghostty-vt", dkterm.module("ghostty-vt"));
//!     ui.addImport("termcore", dkterm.module("termcore"));
//!
//! Not yet a stable interface.

pub const canvas = @import("canvas.zig");
pub const view = @import("view.zig");
pub const boxes = @import("boxes.zig");
pub const select = @import("select.zig");
pub const render = @import("render.zig");
pub const psf = @import("psf.zig");
pub const ttf = @import("ttf.zig");
pub const png = @import("png.zig");
pub const status = @import("status.zig");
pub const binds = @import("binds.zig");
pub const commands = @import("commands.zig");
pub const config = @import("config.zig");
pub const settings = @import("tomlcfg.zig");
