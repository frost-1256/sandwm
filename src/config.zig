//! Compositor configuration data model, color/key parsers, easing evaluation,
//! and config file path discovery.

const std = @import("std");
const c = @import("c.zig").c;
const engine_mod = @import("script/engine.zig");
const CallbackRef = engine_mod.CallbackRef;
const HookEvent = engine_mod.HookEvent;
const ScriptEngine = engine_mod.ScriptEngine;

/// Normalized RGBA color with channels in [0.0, 1.0].
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1.0,

    pub const ParseError = error{
        InvalidColorFormat,
        InvalidHexDigit,
    };

    /// Parses `"#rrggbb"` or `"#rrggbbaa"` into normalized RGBA floats.
    pub fn fromHex(hex: []const u8) ParseError!Color {
        if (hex.len != 7 and hex.len != 9) return error.InvalidColorFormat;
        if (hex[0] != '#') return error.InvalidColorFormat;

        const r = try parseHexByte(hex[1..3]);
        const g = try parseHexByte(hex[3..5]);
        const b = try parseHexByte(hex[5..7]);
        const a: u8 = if (hex.len == 9) try parseHexByte(hex[7..9]) else 0xff;

        return .{
            .r = @as(f32, @floatFromInt(r)) / 255.0,
            .g = @as(f32, @floatFromInt(g)) / 255.0,
            .b = @as(f32, @floatFromInt(b)) / 255.0,
            .a = @as(f32, @floatFromInt(a)) / 255.0,
        };
    }

    fn parseHexByte(pair: []const u8) ParseError!u8 {
        const hi = hexNibble(pair[0]) orelse return error.InvalidHexDigit;
        const lo = hexNibble(pair[1]) orelse return error.InvalidHexDigit;
        return (hi << 4) | lo;
    }

    fn hexNibble(ch: u8) ?u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => null,
        };
    }
};

pub const BorderColor = union(enum) {
    solid: Color,
    gradient: Gradient,

    pub const Gradient = struct {
        colors: [2]Color,
        angle_deg: f32 = 0.0,
    };
};

pub const Insets = struct {
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
    left: i32 = 0,

    pub fn eql(a: Insets, b: Insets) bool {
        return a.top == b.top and a.right == b.right and a.bottom == b.bottom and a.left == b.left;
    }
};

pub const NamedShader = struct {
    name: []const u8,
    source: []const u8,
};

pub const InsetsSpec = union(enum) {
    none,
    fixed: Insets,
    callback: CallbackRef,
};

pub const DecorationConfig = struct {
    enabled: bool = false,
    insets: InsetsSpec = .none,
    draw: ?CallbackRef = null,
};

pub const BlurConfig = struct {
    enabled: bool = false,
    radius: f32 = 8.0,
    passes: u32 = 2,
};

pub const DEFAULT_XWAYLAND_BINARY = "xwayland-satellite";

/// Xwayland integration (`xwayland-satellite`).
///
/// `binary` and `display` are owned only when they were replaced through the
/// setters; the defaults are string literals and must never be freed.
pub const XwaylandConfig = struct {
    enabled: bool = false,
    binary: []const u8 = DEFAULT_XWAYLAND_BINARY,
    display: ?[]const u8 = null,
    binary_owned: bool = false,
    display_owned: bool = false,

    pub fn deinit(self: *XwaylandConfig, gpa: std.mem.Allocator) void {
        if (self.binary_owned) gpa.free(self.binary);
        if (self.display_owned) {
            if (self.display) |value| gpa.free(value);
        }
        self.* = .{};
    }

    pub fn setBinary(self: *XwaylandConfig, gpa: std.mem.Allocator, value: []const u8) !void {
        const duped = try gpa.dupe(u8, value);
        if (self.binary_owned) gpa.free(self.binary);
        self.binary = duped;
        self.binary_owned = true;
    }

    pub fn resetBinary(self: *XwaylandConfig, gpa: std.mem.Allocator) void {
        if (self.binary_owned) gpa.free(self.binary);
        self.binary = DEFAULT_XWAYLAND_BINARY;
        self.binary_owned = false;
    }

    pub fn setDisplay(self: *XwaylandConfig, gpa: std.mem.Allocator, maybe_value: ?[]const u8) !void {
        const duped: ?[]u8 = if (maybe_value) |value| try gpa.dupe(u8, value) else null;
        if (self.display_owned) {
            if (self.display) |old| gpa.free(old);
        }
        self.display = duped;
        self.display_owned = duped != null;
    }

    pub fn eql(a: XwaylandConfig, b: XwaylandConfig) bool {
        if (a.enabled != b.enabled) return false;
        if (!std.mem.eql(u8, a.binary, b.binary)) return false;
        if (a.display == null and b.display == null) return true;
        if (a.display == null or b.display == null) return false;
        return std.mem.eql(u8, a.display.?, b.display.?);
    }
};

pub const ShadowConfig = struct {
    enabled: bool = true,
    range: f32 = 16.0,
    offset_x: f32 = 0.0,
    offset_y: f32 = 4.0,
    color: Color = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.45 },
};

pub const StyleConfig = struct {
    gaps_in: i32 = 6,
    gaps_out: i32 = 12,
    border_width: i32 = 2,
    border_radius: f32 = 8.0,
    background: BorderColor = .{
        .gradient = .{
            .colors = .{
                .{ .r = @as(f32, 0x0f) / 255.0, .g = @as(f32, 0x17) / 255.0, .b = @as(f32, 0x2a) / 255.0, .a = 1.0 },
                .{ .r = @as(f32, 0x1e) / 255.0, .g = @as(f32, 0x29) / 255.0, .b = @as(f32, 0x3b) / 255.0, .a = 1.0 },
            },
            .angle_deg = 135.0,
        },
    },
    border_active: BorderColor = .{
        .solid = .{
            .r = @as(f32, 0x89) / 255.0,
            .g = @as(f32, 0xb4) / 255.0,
            .b = @as(f32, 0xfa) / 255.0,
            .a = 1.0,
        },
    },
    border_inactive: BorderColor = .{
        .solid = .{
            .r = @as(f32, 0x45) / 255.0,
            .g = @as(f32, 0x47) / 255.0,
            .b = @as(f32, 0x5a) / 255.0,
            .a = 1.0,
        },
    },
    opacity_active: f32 = 1.0,
    opacity_inactive: f32 = 0.95,
    blur: BlurConfig = .{},
    shadow: ShadowConfig = .{},
    custom_shader: ?[]const u8 = null,

    pub fn deinit(self: *StyleConfig, gpa: std.mem.Allocator) void {
        if (self.custom_shader) |src| {
            gpa.free(src);
            self.custom_shader = null;
        }
    }

    pub fn setCustomShader(self: *StyleConfig, gpa: std.mem.Allocator, maybe_src: ?[]const u8) !void {
        if (maybe_src) |src| {
            const duped = try gpa.dupe(u8, src);
            if (self.custom_shader) |old| gpa.free(old);
            self.custom_shader = duped;
        } else {
            if (self.custom_shader) |old| gpa.free(old);
            self.custom_shader = null;
        }
    }
};

pub const BuiltinEasing = enum {
    linear,
    ease_out_cubic,
    ease_in_out_cubic,
    ease_out_quad,
    ease_out_expo,
    spring,

    pub fn fromString(name: []const u8) ?BuiltinEasing {
        if (std.mem.eql(u8, name, "linear")) return .linear;
        if (std.mem.eql(u8, name, "ease_out_cubic")) return .ease_out_cubic;
        if (std.mem.eql(u8, name, "ease_in_out_cubic")) return .ease_in_out_cubic;
        if (std.mem.eql(u8, name, "ease_out_quad")) return .ease_out_quad;
        if (std.mem.eql(u8, name, "ease_out_expo")) return .ease_out_expo;
        if (std.mem.eql(u8, name, "spring")) return .spring;
        return null;
    }

    pub fn eval(self: BuiltinEasing, raw_t: f32) f32 {
        const t = std.math.clamp(raw_t, 0.0, 1.0);
        if (t <= 0.0) return 0.0;
        if (t >= 1.0) return 1.0;

        return switch (self) {
            .linear => t,
            .ease_out_cubic => blk: {
                const inv = 1.0 - t;
                break :blk 1.0 - inv * inv * inv;
            },
            .ease_in_out_cubic => if (t < 0.5)
                4.0 * t * t * t
            else blk: {
                const f = -2.0 * t + 2.0;
                break :blk 1.0 - (f * f * f) / 2.0;
            },
            .ease_out_quad => blk: {
                const inv = 1.0 - t;
                break :blk 1.0 - inv * inv;
            },
            .ease_out_expo => 1.0 - @exp2(-10.0 * t),
            .spring => blk: {
                // Critically-ish underdamped spring curve anchored cleanly at (0,0) and (1,1).
                const decay = @exp(-6.5 * t);
                const osc = @cos(11.0 * t) + 0.45 * @sin(11.0 * t);
                break :blk 1.0 - decay * osc;
            },
        };
    }
};

pub const Easing = union(enum) {
    builtin: BuiltinEasing,
    custom: CallbackRef,
};

pub const FocusFollowsMouse = union(enum) {
    disabled,
    always,
    custom: CallbackRef,
};

pub const AnimationConfig = struct {
    enabled: bool = true,
    duration_ms: u32 = 220,
    easing: Easing = .{ .builtin = .ease_out_cubic },

    pub fn evalEasing(self: AnimationConfig, maybe_engine: ?ScriptEngine, t: f32) f32 {
        const clamped_t = std.math.clamp(t, 0.0, 1.0);
        return switch (self.easing) {
            .builtin => |b| b.eval(clamped_t),
            .custom => |ref| blk: {
                const eng = maybe_engine orelse break :blk BuiltinEasing.ease_out_cubic.eval(clamped_t);
                const val = eng.callEasing(ref, clamped_t) catch
                    break :blk BuiltinEasing.ease_out_cubic.eval(clamped_t);
                if (std.math.isNan(val) or std.math.isInf(val)) {
                    break :blk BuiltinEasing.ease_out_cubic.eval(clamped_t);
                }
                break :blk val;
            },
        };
    }
};

pub const CustomLayout = struct {
    name: []const u8,
    callback: CallbackRef,
};

pub const LayoutConfig = struct {
    default_layout: []const u8,
    custom_layouts: std.ArrayListUnmanaged(CustomLayout) = .{},

    pub fn init(gpa: std.mem.Allocator) !LayoutConfig {
        return .{
            .default_layout = try gpa.dupe(u8, "dwindle"),
        };
    }

    pub fn deinit(self: *LayoutConfig, gpa: std.mem.Allocator) void {
        gpa.free(self.default_layout);
        for (self.custom_layouts.items) |item| {
            gpa.free(item.name);
        }
        self.custom_layouts.deinit(gpa);
    }

    pub fn setDefaultLayout(self: *LayoutConfig, gpa: std.mem.Allocator, name: []const u8) !void {
        const duped = try gpa.dupe(u8, name);
        gpa.free(self.default_layout);
        self.default_layout = duped;
    }

    pub fn registerCustom(
        self: *LayoutConfig,
        gpa: std.mem.Allocator,
        name: []const u8,
        callback: CallbackRef,
    ) !void {
        for (self.custom_layouts.items) |*item| {
            if (std.mem.eql(u8, item.name, name)) {
                item.callback = callback;
                return;
            }
        }
        const duped = try gpa.dupe(u8, name);
        errdefer gpa.free(duped);
        try self.custom_layouts.append(gpa, .{
            .name = duped,
            .callback = callback,
        });
    }

    pub fn findCustom(self: *const LayoutConfig, name: []const u8) ?CallbackRef {
        for (self.custom_layouts.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.callback;
        }
        return null;
    }
};

pub const BuiltinAction = enum {
    quit,
    reload,
    focus_next,
    focus_prev,
    close_focused,
    spawn_terminal,
};

pub const KeybindAction = union(enum) {
    builtin: BuiltinAction,
    script_callback: CallbackRef,
};

pub const Keybind = struct {
    mods: u32,
    keysym: c.xkb_keysym_t,
    action: KeybindAction,
};

pub const Hooks = struct {
    window_open: std.ArrayListUnmanaged(CallbackRef) = .{},
    window_close: std.ArrayListUnmanaged(CallbackRef) = .{},
    window_focus: std.ArrayListUnmanaged(CallbackRef) = .{},
    config_reload: std.ArrayListUnmanaged(CallbackRef) = .{},

    pub fn listFor(self: *const Hooks, event: HookEvent) []const CallbackRef {
        return switch (event) {
            .window_open => self.window_open.items,
            .window_close => self.window_close.items,
            .window_focus => self.window_focus.items,
            .config_reload => self.config_reload.items,
        };
    }

    pub fn add(self: *Hooks, gpa: std.mem.Allocator, event: HookEvent, ref: CallbackRef) !void {
        const list = switch (event) {
            .window_open => &self.window_open,
            .window_close => &self.window_close,
            .window_focus => &self.window_focus,
            .config_reload => &self.config_reload,
        };
        try list.append(gpa, ref);
    }

    pub fn deinit(self: *Hooks, gpa: std.mem.Allocator) void {
        self.window_open.deinit(gpa);
        self.window_close.deinit(gpa);
        self.window_focus.deinit(gpa);
        self.config_reload.deinit(gpa);
    }
};

/// Active modifier bits used when matching keybindings (ignores CapsLock / NumLock).
pub const MODIFIER_MASK: u32 =
    @as(u32, @intCast(c.WLR_MODIFIER_SHIFT)) |
    @as(u32, @intCast(c.WLR_MODIFIER_CTRL)) |
    @as(u32, @intCast(c.WLR_MODIFIER_ALT)) |
    @as(u32, @intCast(c.WLR_MODIFIER_MOD3)) |
    @as(u32, @intCast(c.WLR_MODIFIER_LOGO)) |
    @as(u32, @intCast(c.WLR_MODIFIER_MOD5));

pub const Config = struct {
    gpa: std.mem.Allocator,
    style: StyleConfig = .{},
    animations: AnimationConfig = .{},
    layout: LayoutConfig,
    keybinds: std.ArrayListUnmanaged(Keybind) = .{},
    hooks: Hooks = .{},
    xwayland: XwaylandConfig = .{},
    focus_follows_mouse: FocusFollowsMouse = .disabled,
    decoration: DecorationConfig = .{},
    named_shaders: std.ArrayListUnmanaged(NamedShader) = .{},
    /// Non-owning handle to the engine whose callbacks/custom easings are stored here.
    engine: ?ScriptEngine = null,

    /// Initializes an empty configuration with default style/animation/layout settings
    /// and no keybinds (ready to be populated by a script engine).
    pub fn initEmpty(gpa: std.mem.Allocator) !Config {
        return .{
            .gpa = gpa,
            .layout = try LayoutConfig.init(gpa),
        };
    }

    /// Initializes the built-in fallback configuration including Phase 1 default keybindings.
    pub fn initDefault(gpa: std.mem.Allocator) !Config {
        var cfg = try initEmpty(gpa);
        errdefer cfg.deinit();

        const alt: u32 = @intCast(c.WLR_MODIFIER_ALT);
        try cfg.addKeybind(alt, @intCast(c.XKB_KEY_Return), .{ .builtin = .spawn_terminal });
        try cfg.addKeybind(alt, @intCast(c.XKB_KEY_Escape), .{ .builtin = .quit });
        try cfg.addKeybind(alt, @intCast(c.XKB_KEY_q), .{ .builtin = .close_focused });
        try cfg.addKeybind(alt, @intCast(c.XKB_KEY_Tab), .{ .builtin = .focus_next });
        return cfg;
    }

    pub fn deinit(self: *Config) void {
        self.style.deinit(self.gpa);
        self.layout.deinit(self.gpa);
        self.keybinds.deinit(self.gpa);
        self.hooks.deinit(self.gpa);
        self.xwayland.deinit(self.gpa);
        for (self.named_shaders.items) |shader| {
            self.gpa.free(shader.name);
            self.gpa.free(shader.source);
        }
        self.named_shaders.deinit(self.gpa);
    }

    pub fn registerShader(self: *Config, name: []const u8, source: []const u8) !void {
        for (self.named_shaders.items) |*item| {
            if (std.mem.eql(u8, item.name, name)) {
                const new_src = try self.gpa.dupe(u8, source);
                self.gpa.free(item.source);
                item.source = new_src;
                return;
            }
        }
        const duped_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(duped_name);
        const duped_src = try self.gpa.dupe(u8, source);
        errdefer self.gpa.free(duped_src);
        try self.named_shaders.append(self.gpa, .{
            .name = duped_name,
            .source = duped_src,
        });
    }

    pub fn findShader(self: *const Config, name: []const u8) ?[]const u8 {
        for (self.named_shaders.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.source;
        }
        return null;
    }

    pub fn addKeybind(
        self: *Config,
        mods: u32,
        keysym: c.xkb_keysym_t,
        action: KeybindAction,
    ) !void {
        // Replace existing binding with identical (mods, keysym) so user overrides win cleanly.
        const norm_sym = c.xkb_keysym_to_lower(keysym);
        for (self.keybinds.items) |*kb| {
            if (kb.mods == mods and c.xkb_keysym_to_lower(kb.keysym) == norm_sym) {
                kb.keysym = keysym;
                kb.action = action;
                return;
            }
        }
        try self.keybinds.append(self.gpa, .{
            .mods = mods,
            .keysym = keysym,
            .action = action,
        });
    }

    /// Evaluates the configured animation easing curve at normalized time `t`.
    pub fn evalEasing(self: *const Config, t: f32) f32 {
        return self.animations.evalEasing(self.engine, t);
    }
};

pub fn parseModifierToken(token: []const u8) !u32 {
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "none")) return 0;
    if (std.ascii.eqlIgnoreCase(trimmed, "shift")) return @intCast(c.WLR_MODIFIER_SHIFT);
    if (std.ascii.eqlIgnoreCase(trimmed, "ctrl") or std.ascii.eqlIgnoreCase(trimmed, "control")) {
        return @intCast(c.WLR_MODIFIER_CTRL);
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "alt") or std.ascii.eqlIgnoreCase(trimmed, "mod1")) {
        return @intCast(c.WLR_MODIFIER_ALT);
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "mod2")) return @intCast(c.WLR_MODIFIER_MOD2);
    if (std.ascii.eqlIgnoreCase(trimmed, "mod3")) return @intCast(c.WLR_MODIFIER_MOD3);
    if (std.ascii.eqlIgnoreCase(trimmed, "super") or
        std.ascii.eqlIgnoreCase(trimmed, "logo") or
        std.ascii.eqlIgnoreCase(trimmed, "mod4") or
        std.ascii.eqlIgnoreCase(trimmed, "win") or
        std.ascii.eqlIgnoreCase(trimmed, "meta"))
    {
        return @intCast(c.WLR_MODIFIER_LOGO);
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "mod5")) return @intCast(c.WLR_MODIFIER_MOD5);
    return error.UnknownModifier;
}

pub fn parseModifierString(spec: []const u8) !u32 {
    const trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "none")) return 0;

    var mask: u32 = 0;
    var it = std.mem.splitScalar(u8, trimmed, '+');
    while (it.next()) |part| {
        const part_trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (part_trimmed.len == 0) return error.UnknownModifier;
        mask |= try parseModifierToken(part_trimmed);
    }
    return mask;
}

pub fn parseKeysym(name: []const u8) !c.xkb_keysym_t {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) {
        return error.InvalidKeysym;
    }
    var stack_buf: [128]u8 = undefined;
    if (name.len >= stack_buf.len) return error.InvalidKeysym;
    @memcpy(stack_buf[0..name.len], name);
    stack_buf[name.len] = 0;
    const zname: [*:0]const u8 = @ptrCast(stack_buf[0..name.len :0]);

    var sym = c.xkb_keysym_from_name(zname, @intCast(c.XKB_KEYSYM_NO_FLAGS));
    if (sym == c.XKB_KEY_NoSymbol) {
        sym = c.xkb_keysym_from_name(zname, @intCast(c.XKB_KEYSYM_CASE_INSENSITIVE));
    }
    if (sym == c.XKB_KEY_NoSymbol) return error.InvalidKeysym;
    return sym;
}

pub const ResolvedConfigPath = struct {
    path: []u8,
    explicit: bool,
};

/// Resolves the configuration file path using the priority order:
/// 1. CLI `-c <path>`
/// 2. `$XDG_CONFIG_HOME/sandwm/init.lua` (if file exists)
/// 3. `$HOME/.config/sandwm/init.lua` (if file exists)
pub fn resolveConfigPath(
    gpa: std.mem.Allocator,
    cli_path: ?[]const u8,
) !?ResolvedConfigPath {
    if (cli_path) |p| {
        return .{
            .path = try gpa.dupe(u8, p),
            .explicit = true,
        };
    }

    if (std.posix.getenv("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) {
            const candidate = try std.fs.path.join(gpa, &.{ xdg, "sandwm", "init.lua" });
            if (fileExists(candidate)) {
                return .{ .path = candidate, .explicit = false };
            }
            gpa.free(candidate);
        }
    }

    if (std.posix.getenv("HOME")) |home| {
        if (home.len > 0) {
            const candidate = try std.fs.path.join(gpa, &.{ home, ".config", "sandwm", "init.lua" });
            if (fileExists(candidate)) {
                return .{ .path = candidate, .explicit = false };
            }
            gpa.free(candidate);
        }
    }

    return null;
}

pub fn fileExists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}
