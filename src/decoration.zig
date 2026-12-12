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
            a.title_hash == b.title_hash and
            a.config_gen == b.config_gen;
    }
};

pub const InsetsCacheKey = struct {
    focused: bool = false,
    floating: bool = false,
    fullscreen: bool = false,
    title_hash: u64 = 0,
    config_gen: u64 = 0,
    valid: bool = false,

    pub fn eql(a: InsetsCacheKey, b: InsetsCacheKey) bool {
        if (!a.valid or !b.valid) return false;
        return a.focused == b.focused and
            a.floating == b.floating and
            a.fullscreen == b.fullscreen and
            a.title_hash == b.title_hash and
            a.config_gen == b.config_gen;
    }
};

pub fn hashTitle(title: []const u8) u64 {
    return std.hash.Wyhash.hash(0, title);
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
