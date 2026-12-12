//! Master-stack layout.
//!
//! The first `master_count` windows form a row of master columns occupying
//! `master_ratio` of the usable width; the remaining windows are stacked
//! vertically in the space to the right. When there are no more windows than
//! master slots the whole area is split into equal columns.

const std = @import("std");
const types = @import("types.zig");

const Rect = types.Rect;
const Options = types.Options;

/// Writes exactly `min(count, out.len)` rectangles to `out` and returns the
/// number written.
pub fn compute(area: Rect, count: usize, opts: Options, out: []Rect) usize {
    if (count == 0 or out.len == 0) return 0;
    const n = @min(count, out.len);

    const inner = types.inset(area, opts.gaps_out);
    const gaps = @max(opts.gaps_in, 0);
    const master_count: usize = @max(1, @as(usize, opts.master_count));

    // Not enough windows to fill the master row: distribute them evenly.
    if (n <= master_count) {
        types.splitColumns(inner, n, gaps, out[0..n]);
        return n;
    }

    const ratio = types.clampMasterRatio(opts.master_ratio);
    const scaled: f64 = @floor(
        @as(f64, @floatFromInt(@max(inner.width, 0))) * @as(f64, ratio),
    );
    const master_width: i32 = @intFromFloat(std.math.clamp(
        scaled,
        0.0,
        @as(f64, @floatFromInt(@max(inner.width, 0))),
    ));

    const stack_x = @as(i64, inner.x) + master_width + gaps;
    const stack_width: i32 = @intCast(std.math.clamp(
        @as(i64, inner.width) - master_width - gaps,
        0,
        @as(i64, std.math.maxInt(i32)),
    ));

    const master_area = Rect{
        .x = inner.x,
        .y = inner.y,
        .width = master_width,
        .height = inner.height,
    };
    types.splitColumns(master_area, master_count, gaps, out[0..master_count]);

    const stack_count = n - master_count;
    const stack_area = Rect{
        .x = @intCast(std.math.clamp(
            stack_x,
            @as(i64, std.math.minInt(i32)),
            @as(i64, std.math.maxInt(i32)),
        )),
        .y = inner.y,
        .width = stack_width,
        .height = inner.height,
    };
    types.splitRows(stack_area, stack_count, gaps, out[master_count..n]);

    return n;
}
