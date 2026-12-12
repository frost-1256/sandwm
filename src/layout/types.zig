//! Shared geometry and option types for the layout engine.
//!
//! This module is intentionally dependency-free (std only) so both the layout
//! backends and the script engine interface can use `Rect` without pulling in
//! the compositor or configuration modules.

const std = @import("std");

/// Axis-aligned rectangle in compositor layout coordinates.
pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
};

/// Window metadata exposed to layout functions (built-in and Lua).
pub const WindowInfo = struct {
    app_id: []const u8 = "",
    title: []const u8 = "",
    floating: bool = false,
    /// True for the active workspace's keyboard-focused window. Used by the
    /// `stage` layout to pick the window shown on the central stage.
    focused: bool = false,
};

/// Layout tuning knobs, taken from the active workspace and style config.
pub const Options = struct {
    gaps_in: i32 = 0,
    gaps_out: i32 = 0,
    master_ratio: f32 = default_master_ratio,
    master_count: u32 = default_master_count,
};

pub const layout_dwindle = "dwindle";
pub const layout_master = "master";
pub const layout_stage = "stage";
pub const layout_floating = "floating";

pub const min_master_ratio: f32 = 0.15;
pub const max_master_ratio: f32 = 0.85;
pub const default_master_ratio: f32 = 0.55;
pub const default_master_count: u32 = 1;
pub const max_master_count: u32 = 16;

pub fn clampMasterRatio(ratio: f32) f32 {
    if (std.math.isNan(ratio)) return default_master_ratio;
    return std.math.clamp(ratio, min_master_ratio, max_master_ratio);
}

pub fn clampMasterCount(count: u32) u32 {
    return std.math.clamp(count, default_master_count, max_master_count);
}

fn clampI32(value: i64) i32 {
    return @intCast(std.math.clamp(
        value,
        @as(i64, std.math.minInt(i32)),
        @as(i64, std.math.maxInt(i32)),
    ));
}

/// Shrink `area` by `by` pixels on every side. Negative gaps are treated as 0
/// and oversized gaps collapse the rectangle to the inset origin.
pub fn inset(area: Rect, by: i32) Rect {
    const gap: i64 = @max(by, 0);
    return .{
        .x = clampI32(@as(i64, area.x) + gap),
        .y = clampI32(@as(i64, area.y) + gap),
        .width = clampI32(@max(@as(i64, area.width) - 2 * gap, 0)),
        .height = clampI32(@max(@as(i64, area.height) - 2 * gap, 0)),
    };
}

/// Split `area` into `count` equal-width columns separated by `gaps_in`.
/// The last column absorbs integer-rounding remainder so the row always
/// covers the full area width.
pub fn splitColumns(area: Rect, count: usize, gaps_in: i32, out: []Rect) void {
    if (count == 0 or out.len < count) return;

    const gaps: i64 = @max(gaps_in, 0);
    const area_x: i64 = area.x;
    const area_w: i64 = @max(area.width, 0);
    const area_h = clampI32(@max(area.height, 0));
    const total_gaps: i64 = gaps * @as(i64, @intCast(count - 1));
    const usable: i64 = @max(area_w - total_gaps, 0);
    const base: i64 = @divTrunc(usable, @as(i64, @intCast(count)));

    var x: i64 = area_x;
    for (0..count) |i| {
        const width: i64 = if (i + 1 == count)
            area_x + area_w - x
        else
            base;
        out[i] = .{
            .x = clampI32(x),
            .y = area.y,
            .width = clampI32(@max(width, 0)),
            .height = area_h,
        };
        x += width + gaps;
    }
}

/// Split `area` into `count` equal-height rows separated by `gaps_in`.
pub fn splitRows(area: Rect, count: usize, gaps_in: i32, out: []Rect) void {
    if (count == 0 or out.len < count) return;

    const gaps: i64 = @max(gaps_in, 0);
    const area_y: i64 = area.y;
    const area_h: i64 = @max(area.height, 0);
    const area_w = clampI32(@max(area.width, 0));
    const total_gaps: i64 = gaps * @as(i64, @intCast(count - 1));
    const usable: i64 = @max(area_h - total_gaps, 0);
    const base: i64 = @divTrunc(usable, @as(i64, @intCast(count)));

    var y: i64 = area_y;
    for (0..count) |i| {
        const height: i64 = if (i + 1 == count)
            area_y + area_h - y
        else
            base;
        out[i] = .{
            .x = area.x,
            .y = clampI32(y),
            .width = area_w,
            .height = clampI32(@max(height, 0)),
        };
        y += height + gaps;
    }
}
