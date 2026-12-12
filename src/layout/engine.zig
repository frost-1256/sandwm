//! Layout engine dispatch.
//!
//! Built-in layouts (`dwindle`, `master`, `stage`) are pure Zig functions. The
//! `floating` layout is dispatched by the compositor itself because it needs
//! per-toplevel free geometry (`floating_geo`) and the workspace cascade
//! counter. Any other name is looked up among layouts registered from Lua via
//! `sand.register_layout(name, fn)`. Custom layouts are sandboxed: a Lua error
//! or a malformed return value is logged and the engine falls back to
//! `dwindle` so the compositor can never be crashed by a bad layout script.

const std = @import("std");
const config_mod = @import("../config.zig");
const types = @import("types.zig");
const master = @import("master.zig");
const dwindle = @import("dwindle.zig");
const stage = @import("stage.zig");

pub const Rect = types.Rect;
pub const WindowInfo = types.WindowInfo;
pub const Options = types.Options;

pub const LAYOUT_DWINDLE = types.layout_dwindle;
pub const LAYOUT_MASTER = types.layout_master;
pub const LAYOUT_STAGE = types.layout_stage;
pub const LAYOUT_FLOATING = types.layout_floating;

pub const default_master_ratio = types.default_master_ratio;
pub const min_master_ratio = types.min_master_ratio;
pub const max_master_ratio = types.max_master_ratio;
pub const default_master_count = types.default_master_count;
pub const max_master_count = types.max_master_count;

pub const clampMasterRatio = types.clampMasterRatio;
pub const clampMasterCount = types.clampMasterCount;

/// Returns true for every layout the compositor implements without Lua.
pub fn isBuiltin(name: []const u8) bool {
    return std.mem.eql(u8, name, LAYOUT_DWINDLE) or
        std.mem.eql(u8, name, LAYOUT_MASTER) or
        std.mem.eql(u8, name, LAYOUT_STAGE) or
        std.mem.eql(u8, name, LAYOUT_FLOATING);
}

/// Built-in `cycle_layout` order: `dwindle` -> `stage` -> `floating` ->
/// registered custom layouts -> `dwindle`.
///
/// `master` is deliberately not part of the cycle (it remains available through
/// `set_layout("master")`); an unknown/stale layout name restarts the cycle at
/// `dwindle`.
pub fn nextLayout(current: []const u8, custom_layouts: []const config_mod.CustomLayout) []const u8 {
    if (std.mem.eql(u8, current, LAYOUT_DWINDLE)) return LAYOUT_STAGE;
    if (std.mem.eql(u8, current, LAYOUT_STAGE)) return LAYOUT_FLOATING;

    if (std.mem.eql(u8, current, LAYOUT_FLOATING)) {
        return if (custom_layouts.len > 0) custom_layouts[0].name else LAYOUT_DWINDLE;
    }

    for (custom_layouts, 0..) |custom, i| {
        if (!std.mem.eql(u8, custom.name, current)) continue;
        return if (i + 1 < custom_layouts.len)
            custom_layouts[i + 1].name
        else
            LAYOUT_DWINDLE;
    }

    // `master` and unknown names rejoin the built-in cycle at its start.
    return LAYOUT_DWINDLE;
}

/// Computes geometry for `windows`, writing up to `out.len` rectangles.
///
/// Returns the number of rectangles written. Unknown layouts and failing
/// custom layouts transparently fall back to the built-in `dwindle` layout.
/// `floating` is handled by the server (it needs free-geometry state); calling
/// it here falls back to `dwindle`.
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
    if (std.mem.eql(u8, layout_name, LAYOUT_STAGE)) {
        return stage.compute(area, windows[0..n], opts, out[0..n]);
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
