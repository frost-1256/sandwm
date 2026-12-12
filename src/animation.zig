//! Frame-rate independent window geometry & opacity animation engine.
//!
//! Pure Zig / std implementation (no wlroots dependency) so all interpolation,
//! built-in curves, Lua custom easing callbacks and idle convergence can be
//! verified directly in unit tests.

const std = @import("std");
const config_mod = @import("config.zig");
const layout_types = @import("layout/types.zig");
const runtime_mod = @import("script/runtime.zig");

pub const AnimationConfig = config_mod.AnimationConfig;
pub const BuiltinEasing = config_mod.BuiltinEasing;
pub const ConfigRuntime = runtime_mod.ConfigRuntime;
pub const Rect = layout_types.Rect;

/// Floating-point rectangle used for sub-pixel smooth animation interpolation.
pub const RectF = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    width: f32 = 0.0,
    height: f32 = 0.0,

    pub fn fromRect(r: Rect) RectF {
        return .{
            .x = @floatFromInt(r.x),
            .y = @floatFromInt(r.y),
            .width = @floatFromInt(@max(r.width, 0)),
            .height = @floatFromInt(@max(r.height, 0)),
        };
    }

    pub fn toRect(self: RectF) Rect {
        return .{
            .x = @intFromFloat(@round(self.x)),
            .y = @intFromFloat(@round(self.y)),
            .width = @max(@as(i32, @intFromFloat(@round(self.width))), 0),
            .height = @max(@as(i32, @intFromFloat(@round(self.height))), 0),
        };
    }

    pub fn lerp(a: RectF, b: RectF, t: f32) RectF {
        return .{
            .x = a.x + (b.x - a.x) * t,
            .y = a.y + (b.y - a.y) * t,
            .width = @max(a.width + (b.width - a.width) * t, 0.0),
            .height = @max(a.height + (b.height - a.height) * t, 0.0),
        };
    }

    pub fn approxEql(a: RectF, b: RectF, eps: f32) bool {
        return @abs(a.x - b.x) <= eps and
            @abs(a.y - b.y) <= eps and
            @abs(a.width - b.width) <= eps and
            @abs(a.height - b.height) <= eps;
    }
};

/// Per-toplevel animation state covering geometry and opacity transitions.
pub const WindowAnim = struct {
    current_geo: RectF = .{},
    start_geo: RectF = .{},
    target_geo: RectF = .{},

    current_opacity: f32 = 1.0,
    start_opacity: f32 = 1.0,
    target_opacity: f32 = 1.0,

    start_ns: u64 = 0,
    duration_ns: u64 = 0,
    active: bool = false,
    initialized: bool = false,

    /// Immediately snaps both geometry and opacity to their target values and
    /// marks the window as initially placed.
    pub fn snap(self: *WindowAnim, geo: RectF, opacity: f32) void {
        const op = std.math.clamp(opacity, 0.0, 1.0);
        self.current_geo = geo;
        self.start_geo = geo;
        self.target_geo = geo;
        self.current_opacity = op;
        self.start_opacity = op;
        self.target_opacity = op;
        self.start_ns = 0;
        self.duration_ns = 0;
        self.active = false;
        self.initialized = true;
    }

    /// Starts or updates an animation towards `new_geo` and `new_opacity`.
    /// On initial placement (when `initialized == false`) or when animations
    /// are disabled, geometry snaps immediately; when enabled on initial map,
    /// opacity fades in smoothly from 0.
    /// Returns `true` if the animation is active after this call.
    pub fn animateTo(
        self: *WindowAnim,
        new_geo: RectF,
        new_opacity: f32,
        cfg: AnimationConfig,
        now_ns: u64,
    ) bool {
        const op = std.math.clamp(new_opacity, 0.0, 1.0);
        const duration_ns = @as(u64, cfg.duration_ms) * std.time.ns_per_ms;

        if (!cfg.enabled or duration_ns == 0) {
            self.snap(new_geo, op);
            return false;
        }

        if (!self.initialized) {
            self.current_geo = new_geo;
            self.start_geo = new_geo;
            self.target_geo = new_geo;
            self.start_opacity = 0.0;
            self.current_opacity = 0.0;
            self.target_opacity = op;
            self.start_ns = now_ns;
            self.duration_ns = duration_ns;
            self.active = op > 0.0005;
            self.initialized = true;
            return self.active;
        }

        const geo_changed = !RectF.approxEql(self.target_geo, new_geo, 0.01);
        const opacity_changed = @abs(self.target_opacity - op) > 0.0005;
        if (!geo_changed and !opacity_changed) {
            return self.active;
        }

        self.start_geo = self.current_geo;
        self.target_geo = new_geo;
        self.start_opacity = self.current_opacity;
        self.target_opacity = op;
        self.start_ns = now_ns;
        self.duration_ns = duration_ns;
        self.active = true;
        return true;
    }

    /// Animates only opacity towards `new_opacity`, keeping the current
    /// target geometry unchanged.
    pub fn animateOpacity(
        self: *WindowAnim,
        new_opacity: f32,
        cfg: AnimationConfig,
        now_ns: u64,
    ) bool {
        if (!self.initialized) return false;
        return self.animateTo(self.target_geo, new_opacity, cfg, now_ns);
    }

    /// Advances this animation to `now_ns`. Returns `true` while still running.
    pub fn step(self: *WindowAnim, now_ns: u64, runtime: *ConfigRuntime) bool {
        if (!self.active) return false;

        if (self.duration_ns == 0 or now_ns >= self.start_ns +| self.duration_ns) {
            self.current_geo = self.target_geo;
            self.current_opacity = self.target_opacity;
            self.active = false;
            return false;
        }

        const elapsed_ns = now_ns -| self.start_ns;
        const raw_t: f32 = @as(f32, @floatFromInt(elapsed_ns)) /
            @as(f32, @floatFromInt(self.duration_ns));
        const clamped_t = std.math.clamp(raw_t, 0.0, 1.0);
        var eased = runtime.evalEasing(clamped_t);
        if (std.math.isNan(eased) or std.math.isInf(eased)) {
            eased = BuiltinEasing.ease_out_cubic.eval(clamped_t);
        }

        self.current_geo = RectF.lerp(self.start_geo, self.target_geo, eased);
        self.current_opacity = std.math.clamp(
            self.start_opacity + (self.target_opacity - self.start_opacity) * eased,
            0.0,
            1.0,
        );
        return true;
    }
};

/// Coordinates frame ticks across all tracked window animations so the
/// compositor can stop scheduling frames once `any_active` drops to `false`.
pub const Engine = struct {
    any_active: bool = false,
    /// Number of animations that were still running after the last tick.
    /// `tick()` returns immediately (O(1)) while this is zero, so an idle
    /// compositor never walks the window list just to find nothing to step.
    active_count: usize = 0,

    pub fn markActive(self: *Engine) void {
        self.any_active = true;
        if (self.active_count == 0) self.active_count = 1;
    }

    pub fn tick(
        self: *Engine,
        now_ns: u64,
        anims: []const *WindowAnim,
        runtime: *ConfigRuntime,
    ) bool {
        if (!self.any_active) {
            self.active_count = 0;
            return false;
        }

        var still_active: usize = 0;
        for (anims) |anim| {
            if (anim.step(now_ns, runtime)) {
                still_active += 1;
            }
        }
        self.active_count = still_active;
        self.any_active = still_active > 0;
        return self.any_active;
    }
};

pub fn monotonicNowNs() u64 {
    const ts = std.posix.clock_gettime(.MONOTONIC) catch return 0;
    const sec: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
    const nsec: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
    return sec * std.time.ns_per_s + nsec;
}
