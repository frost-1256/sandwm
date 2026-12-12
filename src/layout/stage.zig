//! Stage Manager layout (macOS Stage Manager style).
//!
//! The focused window owns the large central stage on the right; every other
//! window is parked in a narrow vertical strip along the left edge (like macOS
//! Stage Manager's recent-app thumbnails). When focus moves between windows the
//! layout is recomputed, so the newly focused window slides into the stage and
//! the previous one shrinks into the strip with the normal window animation.
//!
//! The strip width is `clamp(inner_w * (1 - stage_ratio), 180, 360)` where
//! `stage_ratio` reuses the workspace `master_ratio` (so `adjust_master_ratio`
//! tunes the stage/strip split as well). The strip is intentionally clamped so
//! it stays usable on very wide outputs and still leaves room for the stage on
//! narrow ones.

const std = @import("std");
const types = @import("types.zig");

const Rect = types.Rect;
const WindowInfo = types.WindowInfo;
const Options = types.Options;

pub const min_strip_width: i32 = 180;
pub const max_strip_width: i32 = 360;

/// Width of the left strip for an inner (already `gaps_out`-inset) region.
pub fn stripWidth(inner_width: i32, ratio: f32) i32 {
    const usable: i64 = @max(inner_width, 0);
    const clamped_ratio = types.clampMasterRatio(ratio);
    const scaled = @floor(
        @as(f64, @floatFromInt(usable)) * (1.0 - @as(f64, clamped_ratio)),
    );
    const clamped: i32 = @intFromFloat(std.math.clamp(
        scaled,
        @as(f64, @floatFromInt(min_strip_width)),
        @as(f64, @floatFromInt(max_strip_width)),
    ));
    // Never let the strip consume the whole inner area on tiny outputs.
    return @min(clamped, @as(i32, @intCast(usable)));
}

/// Rectangle of row `index` in a `count`-row stack, matching `types.splitRows`.
fn stripSlotRect(area: Rect, count: usize, gaps: i32, index: usize) Rect {
    const gap: i64 = @max(gaps, 0);
    const total_gaps: i64 = gap * @as(i64, @intCast(count - 1));
    const usable: i64 = @max(@as(i64, area.height) - total_gaps, 0);
    const base: i64 = @divTrunc(usable, @as(i64, @intCast(count)));
    const area_y: i64 = area.y;
    const area_h: i64 = @max(area.height, 0);

    const y: i64 = area_y + @as(i64, @intCast(index)) * (base + gap);
    const height: i64 = if (index + 1 == count)
        area_y + area_h - y
    else
        base;
    return .{
        .x = area.x,
        .y = std.math.cast(i32, y) orelse if (y < 0) std.math.minInt(i32) else std.math.maxInt(i32),
        .width = area.width,
        .height = std.math.cast(i32, @max(height, 0)) orelse std.math.maxInt(i32),
    };
}

/// Writes exactly `min(windows.len, out.len)` rectangles and returns the number
/// written. `windows[i].focused` selects the window placed on the stage; when no
/// window is focused the first one takes the stage.
pub fn compute(area: Rect, windows: []const WindowInfo, opts: Options, out: []Rect) usize {
    if (windows.len == 0 or out.len == 0) return 0;
    const n = @min(windows.len, out.len);

    const inner = types.inset(area, opts.gaps_out);
    const gaps: i32 = @max(opts.gaps_in, 0);

    // A single window takes the whole stage area (outer gaps only).
    if (n == 1) {
        out[0] = inner;
        return 1;
    }

    var active_index: usize = 0;
    for (windows[0..n], 0..) |window, i| {
        if (window.focused) {
            active_index = i;
            break;
        }
    }

    var strip_w = stripWidth(inner.width, opts.master_ratio);
    var stage_w = @max(inner.width - strip_w - gaps, 0);
    // Degenerate narrow areas: keep both regions non-empty.
    if (stage_w < 2 * min_strip_width) {
        strip_w = @max(@divTrunc(inner.width - gaps, 2), 0);
        stage_w = @max(inner.width - strip_w - gaps, 0);
    }

    const strip_area = Rect{
        .x = inner.x,
        .y = inner.y,
        .width = strip_w,
        .height = inner.height,
    };
    const stage_area = Rect{
        .x = inner.x + strip_w + gaps,
        .y = inner.y,
        .width = stage_w,
        .height = inner.height,
    };

    const strip_count = n - 1;
    var strip_index: usize = 0;
    for (0..n) |i| {
        if (i == active_index) {
            out[i] = stage_area;
        } else {
            out[i] = stripSlotRect(strip_area, strip_count, gaps, strip_index);
            strip_index += 1;
        }
    }

    return n;
}
