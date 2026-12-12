//! Layout engine dispatch.
//!
//! Built-in layouts (`dwindle`, `master`) are pure Zig functions. Any other
//! name is looked up among layouts registered from Lua via
//! `sand.register_layout(name, fn)`. Custom layouts are sandboxed: a Lua error
//! or a malformed return value is logged and the engine falls back to
//! `dwindle` so the compositor can never be crashed by a bad layout script.

const std = @import("std");
const config_mod = @import("../config.zig");
const types = @import("types.zig");
const master = @import("master.zig");
const dwindle = @import("dwindle.zig");

pub const Rect = types.Rect;
pub const WindowInfo = types.WindowInfo;
pub const Options = types.Options;

pub const LAYOUT_DWINDLE = types.layout_dwindle;
pub const LAYOUT_MASTER = types.layout_master;

pub const default_master_ratio = types.default_master_ratio;
pub const min_master_ratio = types.min_master_ratio;
pub const max_master_ratio = types.max_master_ratio;
pub const default_master_count = types.default_master_count;
pub const max_master_count = types.max_master_count;

pub const clampMasterRatio = types.clampMasterRatio;
pub const clampMasterCount = types.clampMasterCount;

/// Computes geometry for `windows`, writing up to `out.len` rectangles.
///
/// Returns the number of rectangles written. Unknown layouts and failing
/// custom layouts transparently fall back to the built-in `dwindle` layout.
pub fn compute(
    config: *const config_mod.Config,
    layout_name: []const u8,
    area: Rect,
    windows: []const WindowInfo,
    opts: Options,
    out: []Rect,
) usize {
    const n = @min(windows.len, out.len);
    if (n == 0) return 0;

    if (std.mem.eql(u8, layout_name, LAYOUT_MASTER)) {
        return master.compute(area, n, opts, out[0..n]);
    }
    if (std.mem.eql(u8, layout_name, LAYOUT_DWINDLE)) {
        return dwindle.compute(area, n, opts, out[0..n]);
    }

    if (config.layout.findCustom(layout_name)) |callback| {
        if (config.engine) |engine| {
            if (engine.callLayout(callback, area, windows[0..n], opts, out[0..n])) |written| {
                if (written == n) return written;
                std.log.warn(
                    "sandwm: custom layout '{s}' returned {d} rects for {d} windows; falling back to dwindle",
                    .{ layout_name, written, n },
                );
            } else |err| {
                std.log.warn(
                    "sandwm: custom layout '{s}' failed ({s}); falling back to dwindle",
                    .{ layout_name, @errorName(err) },
                );
            }
            return dwindle.compute(area, n, opts, out[0..n]);
        }
    }

    std.log.warn(
        "sandwm: unknown layout '{s}'; falling back to dwindle",
        .{layout_name},
    );
    return dwindle.compute(area, n, opts, out[0..n]);
}
