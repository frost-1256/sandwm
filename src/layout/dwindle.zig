//! Dwindle layout (Hyprland-style): the area is recursively halved.
//!
//! Each step gives the current window one half of the remaining region and
//! keeps the other half for the following windows. The split direction follows
//! the region aspect: split left/right when `width >= height`, top/bottom
//! otherwise.

const std = @import("std");
const types = @import("types.zig");

const Rect = types.Rect;
const Options = types.Options;

/// Writes exactly `min(count, out.len)` rectangles to `out` and returns the
/// number written.
pub fn compute(area: Rect, count: usize, opts: Options, out: []Rect) usize {
    if (count == 0 or out.len == 0) return 0;
    const n = @min(count, out.len);

    const gaps: i32 = @max(opts.gaps_in, 0);
    var region = types.inset(area, opts.gaps_out);

    for (0..n) |i| {
        if (i + 1 == n) {
            out[i] = region;
            break;
        }

        if (region.width >= region.height) {
            const left_width = @max(@divTrunc(region.width - gaps, 2), 0);
            out[i] = .{
                .x = region.x,
                .y = region.y,
                .width = left_width,
                .height = region.height,
            };
            const right_width = @max(region.width - left_width - gaps, 0);
            region = .{
                .x = region.x +| left_width +| gaps,
                .y = region.y,
                .width = right_width,
                .height = region.height,
            };
        } else {
            const top_height = @max(@divTrunc(region.height - gaps, 2), 0);
            out[i] = .{
                .x = region.x,
                .y = region.y,
                .width = region.width,
                .height = top_height,
            };
            const bottom_height = @max(region.height - top_height - gaps, 0);
            region = .{
                .x = region.x,
                .y = region.y +| top_height +| gaps,
                .width = region.width,
                .height = bottom_height,
            };
        }
    }

    return n;
}
