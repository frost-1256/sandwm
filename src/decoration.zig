//! Programmable window decoration data model, draw commands, hit regions,
//! and per-toplevel evaluation cache.

const std = @import("std");
const config_mod = @import("config.zig");
const engine_mod = @import("script/engine.zig");

pub const Color = config_mod.Color;
pub const BorderColor = config_mod.BorderColor;
pub const Insets = config_mod.Insets;
pub const CallbackRef = engine_mod.CallbackRef;
pub const ScriptEngine = engine_mod.ScriptEngine;

pub const DrawCmd = union(enum) {
    blur: BlurCmd,
    rect: RectCmd,
    border: BorderCmd,
    line: LineCmd,
    shader: ShaderCmd,
    text: TextCmd,

    pub const BlurCmd = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32 = 0.0,
        passes: u32 = 2,
    };

    pub const RectCmd = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32 = 0.0,
        fill: BorderColor,
    };

    pub const BorderCmd = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        width: f32 = 1.0,
        radius: f32 = 0.0,
        fill: BorderColor,
    };

    pub const LineCmd = struct {
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        thickness: f32 = 1.0,
        color: Color,
    };

    pub const ShaderCmd = struct {
        name: []const u8,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32 = 0.0,
        params: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    };

    pub const TextCmd = struct {
        text: []const u8,
        x: f32,
        y: f32,
        max_w: f32 = 0.0,
        color: Color = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 },
        shadow: bool = false,
        shadow_color: Color = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.6 },
        scale: f32 = 1.0,
    };
};

pub const HitRegion = struct {
    id: []const u8,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    drag: bool = false,
    on_click: ?CallbackRef = null,
    on_double_click: ?CallbackRef = null,

    pub fn contains(self: HitRegion, lx: f32, ly: f32) bool {
        if (self.w <= 0.0 or self.h <= 0.0) return false;
        return lx >= self.x and lx < self.x + self.w and
            ly >= self.y and ly < self.y + self.h;
    }
};

pub const CacheKey = struct {
    w: i32 = 0,
    h: i32 = 0,
    focused: bool = false,
    floating: bool = false,
    fullscreen: bool = false,
    maximized: bool = false,
    title_hash: u64 = 0,
    config_gen: u64 = 0,
    valid: bool = false,

    pub fn eql(a: CacheKey, b: CacheKey) bool {
        if (!a.valid or !b.valid) return false;
        return a.w == b.w and
            a.h == b.h and
            a.focused == b.focused and
            a.floating == b.floating and
            a.fullscreen == b.fullscreen and
            a.maximized == b.maximized and
            a.title_hash == b.title_hash and
            a.config_gen == b.config_gen;
    }
};

pub const InsetsCacheKey = struct {
    focused: bool = false,
    floating: bool = false,
    fullscreen: bool = false,
    maximized: bool = false,
    title_hash: u64 = 0,
    config_gen: u64 = 0,
    valid: bool = false,

    pub fn eql(a: InsetsCacheKey, b: InsetsCacheKey) bool {
        if (!a.valid or !b.valid) return false;
        return a.focused == b.focused and
            a.floating == b.floating and
            a.fullscreen == b.fullscreen and
            a.maximized == b.maximized and
            a.title_hash == b.title_hash and
            a.config_gen == b.config_gen;
    }
};

pub fn hashTitle(title: []const u8) u64 {
    return std.hash.Wyhash.hash(0, title);
}

/// Grabbable border thickness for edge/corner resize, in output pixels.
pub const RESIZE_BORDER_PX: i32 = 8;
/// Minimum outer size enforced while dragging a resize edge.
pub const min_resize_width: i32 = 120;
pub const min_resize_height: i32 = 80;

/// Eight-way resize edge under the pointer.
pub const ResizeEdge = enum {
    none,
    top,
    bottom,
    left,
    right,
    top_left,
    top_right,
    bottom_left,
    bottom_right,

    pub fn isActive(self: ResizeEdge) bool {
        return self != .none;
    }
};

/// wlroots `WLR_EDGE_*` bits (see wlr/types/wlr_pointer.h).
pub const wlr_edge_top: u32 = 1;
pub const wlr_edge_bottom: u32 = 2;
pub const wlr_edge_left: u32 = 4;
pub const wlr_edge_right: u32 = 8;

pub fn toWlrEdges(edge: ResizeEdge) u32 {
    return switch (edge) {
        .none => 0,
        .top => wlr_edge_top,
        .bottom => wlr_edge_bottom,
        .left => wlr_edge_left,
        .right => wlr_edge_right,
        .top_left => wlr_edge_top | wlr_edge_left,
        .top_right => wlr_edge_top | wlr_edge_right,
        .bottom_left => wlr_edge_bottom | wlr_edge_left,
        .bottom_right => wlr_edge_bottom | wlr_edge_right,
    };
}

/// xcursor name used while hovering/grabbing a resize edge.
pub fn cursorNameForEdge(edge: ResizeEdge) [:0]const u8 {
    return switch (edge) {
        .none => "default",
        .top => "top_side",
        .bottom => "bottom_side",
        .left => "left_side",
        .right => "right_side",
        .top_left => "top_left_corner",
        .top_right => "top_right_corner",
        .bottom_left => "bottom_left_corner",
        .bottom_right => "bottom_right_corner",
    };
}

/// Interactive decoration regions (caption buttons with click handlers) take
/// precedence over edge resizing. Drag-only titlebars do not.
pub fn regionBlocksResize(hit: HitRegion) bool {
    return hit.on_click != null;
}

/// Classifies a point in outer-window-local coordinates as one of the eight
/// resize edges. The top band is always `border` thick (so the titlebar below it
/// stays draggable); left/right/bottom bands use `max(inset, border)` so a thick
/// Aero frame is fully grabbable.
pub fn hitTestResizeEdge(
    lx: f64,
    ly: f64,
    width: i32,
    height: i32,
    insets: Insets,
    border: i32,
) ResizeEdge {
    if (width <= 0 or height <= 0) return .none;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    if (lx < 0.0 or ly < 0.0 or lx >= w or ly >= h) return .none;

    const fallback: i32 = @max(border, 1);
    const top_b: f64 = @floatFromInt(fallback);
    const bottom_b: f64 = @floatFromInt(@max(@max(insets.bottom, 0), fallback));
    const left_b: f64 = @floatFromInt(@max(@max(insets.left, 0), fallback));
    const right_b: f64 = @floatFromInt(@max(@max(insets.right, 0), fallback));

    const on_top = ly < top_b;
    const on_bottom = ly >= h - bottom_b;
    const on_left = lx < left_b;
    const on_right = lx >= w - right_b;

    if (on_top) {
        if (on_left) return .top_left;
        if (on_right) return .top_right;
        return .top;
    }
    if (on_bottom) {
        if (on_left) return .bottom_left;
        if (on_right) return .bottom_right;
        return .bottom;
    }
    if (on_left) return .left;
    if (on_right) return .right;
    return .none;
}

pub const DecorationState = struct {
    insets: Insets = .{},
    insets_key: InsetsCacheKey = .{},
    hovered_id: ?[]u8 = null,
    pressed_id: ?[]u8 = null,
    key: CacheKey = .{},
    cmds: std.ArrayListUnmanaged(DrawCmd) = .{},
    hits: std.ArrayListUnmanaged(HitRegion) = .{},
    hits_config_gen: u64 = 0,
    eval_count: u64 = 0,

    pub fn deinit(
        self: *DecorationState,
        gpa: std.mem.Allocator,
        maybe_engine: ?ScriptEngine,
        current_config_gen: u64,
    ) void {
        self.clearCmdsAndHits(gpa, maybe_engine, current_config_gen);
        self.cmds.deinit(gpa);
        self.hits.deinit(gpa);
        if (self.hovered_id) |id| {
            gpa.free(id);
            self.hovered_id = null;
        }
        if (self.pressed_id) |id| {
            gpa.free(id);
            self.pressed_id = null;
        }
        self.* = .{};
    }

    pub fn invalidate(self: *DecorationState) void {
        self.key.valid = false;
        self.insets_key.valid = false;
    }

    pub fn invalidateDraw(self: *DecorationState) void {
        self.key.valid = false;
    }

    pub fn clearCmdsAndHits(
        self: *DecorationState,
        gpa: std.mem.Allocator,
        maybe_engine: ?ScriptEngine,
        current_config_gen: u64,
    ) void {
        for (self.cmds.items) |cmd| {
            switch (cmd) {
                .shader => |s| gpa.free(s.name),
                .text => |t| gpa.free(t.text),
                else => {},
            }
        }
        self.cmds.clearRetainingCapacity();

        const can_unref = maybe_engine != null and self.hits_config_gen == current_config_gen;
        for (self.hits.items) |hit| {
            if (can_unref) {
                if (hit.on_click) |ref| maybe_engine.?.unrefCallback(ref);
                if (hit.on_double_click) |ref| maybe_engine.?.unrefCallback(ref);
            }
            gpa.free(hit.id);
        }
        self.hits.clearRetainingCapacity();
    }

    /// Updates `hovered_id`. Returns `true` if the hovered region changed
    /// (invalidating the draw cache).
    pub fn setHovered(self: *DecorationState, gpa: std.mem.Allocator, maybe_id: ?[]const u8) bool {
        if (optStrEql(self.hovered_id, maybe_id)) return false;
        if (self.hovered_id) |old| {
            gpa.free(old);
            self.hovered_id = null;
        }
        if (maybe_id) |id| {
            self.hovered_id = gpa.dupe(u8, id) catch null;
        }
        self.key.valid = false;
        return true;
    }

    /// Updates `pressed_id`. Returns `true` if the pressed region changed
    /// (invalidating the draw cache).
    pub fn setPressed(self: *DecorationState, gpa: std.mem.Allocator, maybe_id: ?[]const u8) bool {
        if (optStrEql(self.pressed_id, maybe_id)) return false;
        if (self.pressed_id) |old| {
            gpa.free(old);
            self.pressed_id = null;
        }
        if (maybe_id) |id| {
            self.pressed_id = gpa.dupe(u8, id) catch null;
        }
        self.key.valid = false;
        return true;
    }

    /// Returns the topmost hit region (reverse iteration, last added wins) at
    /// outer-window-local coordinates `(lx, ly)`.
    pub fn hitTest(self: *const DecorationState, lx: f32, ly: f32) ?HitRegion {
        var i = self.hits.items.len;
        while (i > 0) {
            i -= 1;
            const hit = self.hits.items[i];
            if (hit.contains(lx, ly)) return hit;
        }
        return null;
    }

    pub fn hasBlurCmd(self: *const DecorationState) ?u32 {
        var max_passes: ?u32 = null;
        for (self.cmds.items) |cmd| {
            if (cmd == .blur) {
                const p = @max(cmd.blur.passes, 1);
                max_passes = if (max_passes) |cur| @max(cur, p) else p;
            }
        }
        return max_passes;
    }
};

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

pub fn freeCmdsAndHitsSlice(
    gpa: std.mem.Allocator,
    cmds: *std.ArrayListUnmanaged(DrawCmd),
    hits: *std.ArrayListUnmanaged(HitRegion),
    maybe_engine: ?ScriptEngine,
) void {
    for (cmds.items) |cmd| {
        switch (cmd) {
            .shader => |s| gpa.free(s.name),
            .text => |t| gpa.free(t.text),
            else => {},
        }
    }
    cmds.deinit(gpa);

    for (hits.items) |hit| {
        if (maybe_engine) |eng| {
            if (hit.on_click) |ref| eng.unrefCallback(ref);
            if (hit.on_double_click) |ref| eng.unrefCallback(ref);
        }
        gpa.free(hit.id);
    }
    hits.deinit(gpa);
}
