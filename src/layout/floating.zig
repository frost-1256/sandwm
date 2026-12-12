//! Floating layout (Windows / KDE style free placement).
//!
//! Windows are never tiled: each one keeps its own free geometry
//! (`Toplevel.floating_geo`). New windows get a natural size (the client's
//! current/preferred size, or 65% x 70% of the usable area) and are placed in a
//! cascade that is offset by 32 px per window. When the cascade would leave the
//! usable area it wraps back to the first slot, so windows never march off the
//! screen.
//!
//! Geometry is preserved across layout switches: switching to `dwindle` or
//! `stage` and back to `floating` restores the exact free position and size.
//! The layout is stateful per workspace only through the cascade counter; the
//! per-window geometry lives on the toplevel.

const std = @import("std");
const types = @import("types.zig");

const Rect = types.Rect;
const Options = types.Options;

pub const cascade_step: i32 = 32;
pub const min_width: i32 = 120;
pub const min_height: i32 = 80;

/// Per-window input for `compute`.
pub const Input = struct {
    /// Saved free geometry. When non-null (and valid) it is restored verbatim.
    geo: ?Rect = null,
    /// Client's current/preferred size; 0 falls back to 65% x 70% of `area`.
    natural_width: i32 = 0,
    natural_height: i32 = 0,
};

pub const Result = struct {
    written: usize = 0,
    /// Cascade counter to store back on the workspace.
    next_cascade: u32 = 0,
    /// Number of windows that received a freshly cascaded rectangle.
    placed: usize = 0,
};

fn clampSize(value: i32, min_value: i32, max_value: i32) i32 {
    const hi = @max(max_value, 1);
    const lo = @min(@max(min_value, 1), hi);
    return std.math.clamp(value, lo, hi);
}

/// Natural size for a first-time floating window.
pub fn naturalSize(inner: Rect, natural_width: i32, natural_height: i32) struct { w: i32, h: i32 } {
    const width = if (natural_width > 0)
        natural_width
    else
        @max(@divTrunc(@max(inner.width, 0) * 65, 100), 1);
    const height = if (natural_height > 0)
        natural_height
    else
        @max(@divTrunc(@max(inner.height, 0) * 70, 100), 1);
    return .{
        .w = clampSize(width, min_width, @max(inner.width, 0)),
        .h = clampSize(height, min_height, @max(inner.height, 0)),
    };
}

/// Cascaded position for slot `index` inside `inner` for a `w` x `h` window.
pub fn cascadeRect(inner: Rect, w: i32, h: i32, index: u32) Rect {
    const avail_x: i64 = @max(@as(i64, inner.width) - w, 0);
    const avail_y: i64 = @max(@as(i64, inner.height) - h, 0);
    const step: i64 = cascade_step;

    const cols: i64 = @divTrunc(avail_x, step) + 1;
    const rows: i64 = @divTrunc(avail_y, step) + 1;
    const slots: i64 = @max(cols * rows, 1);
    const slot: i64 = @mod(@as(i64, index), slots);

    const dx: i64 = @mod(slot, cols) * step;
    const dy: i64 = @divTrunc(slot, cols) * step;
    return .{
        .x = std.math.cast(i32, @as(i64, inner.x) + dx) orelse inner.x,
        .y = std.math.cast(i32, @as(i64, inner.y) + dy) orelse inner.y,
        .width = w,
        .height = h,
    };
}

/// Computes free geometry for `windows`, writing up to `out.len` rectangles.
///
/// Windows with a saved `geo` keep it exactly; the rest get a natural size and
/// the next cascade slot. `cascade_start` is the workspace's cascade counter and
/// `result.next_cascade` must be stored back so newly opened windows continue
/// the cascade.
pub fn compute(
    area: Rect,
    opts: Options,
    windows: []const Input,
    cascade_start: u32,
    out: []Rect,
) Result {
    if (windows.len == 0 or out.len == 0) return .{};
    const n = @min(windows.len, out.len);

    const inner = types.inset(area, opts.gaps_out);
    var result = Result{ .next_cascade = cascade_start };

    for (windows[0..n], 0..) |window, i| {
        if (window.geo) |geo| {
            if (geo.width > 0 and geo.height > 0) {
                out[i] = geo;
                continue;
            }
        }

        const size = naturalSize(inner, window.natural_width, window.natural_height);
        out[i] = cascadeRect(inner, size.w, size.h, result.next_cascade);
        result.next_cascade +%= 1;
        result.placed += 1;
    }

    result.written = n;
    return result;
}
