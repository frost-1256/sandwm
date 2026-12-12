//! Unit tests for Phase 2: config parsing, LuaJIT engine, custom easing,
//! hot reload, and safe rollback on error.

const std = @import("std");
const c = @import("c.zig").c;
const animation = @import("animation.zig");
const config_mod = @import("config.zig");
const decoration_mod = @import("decoration.zig");
const engine_mod = @import("script/engine.zig");
const font_mod = @import("render/font.zig");
const gles2_mod = @import("render/gles2.zig");
const ipc_mod = @import("ipc.zig");
const layer_mod = @import("layer.zig");
const layout_mod = @import("layout/engine.zig");
const dwindle_mod = @import("layout/dwindle.zig");
const floating_mod = @import("layout/floating.zig");
const master_mod = @import("layout/master.zig");
const stage_mod = @import("layout/stage.zig");
const luajit_mod = @import("script/luajit.zig");
const protocols_mod = @import("protocols.zig");
const runtime_mod = @import("script/runtime.zig");
const shaders = @import("render/shaders.zig");
const toplevel_mod = @import("toplevel.zig");
const workspace_mod = @import("workspace.zig");
const xwayland_mod = @import("xwayland.zig");

const Color = config_mod.Color;
const Config = config_mod.Config;
const BuiltinEasing = config_mod.BuiltinEasing;
const ConfigRuntime = runtime_mod.ConfigRuntime;
const HostApi = engine_mod.HostApi;
const LogLevel = engine_mod.LogLevel;
const LuaJitEngine = luajit_mod.LuaJitEngine;
const Rect = layout_mod.Rect;
const WindowInfo = layout_mod.WindowInfo;
const LayoutOptions = layout_mod.Options;

fn expectRect(actual: Rect, expected: Rect) !void {
    try std.testing.expectEqual(expected.x, actual.x);
    try std.testing.expectEqual(expected.y, actual.y);
    try std.testing.expectEqual(expected.width, actual.width);
    try std.testing.expectEqual(expected.height, actual.height);
}

fn expectRects(actual: []const Rect, expected: []const Rect) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |a, e| try expectRect(a, e);
}

const MockHost = struct {
    quit_calls: u32 = 0,
    reload_calls: u32 = 0,
    focus_next_calls: u32 = 0,
    focus_prev_calls: u32 = 0,
    close_focused_calls: u32 = 0,
    last_spawn_shell: [128]u8 = undefined,
    last_spawn_shell_len: usize = 0,
    last_error_log: [256]u8 = undefined,
    last_error_log_len: usize = 0,
    win_id: u64 = 42,
    win_app_id: []const u8 = "foot",
    win_title: []const u8 = "sandwm-term",
    win_opacity: f32 = 1.0,
    win_closed: bool = false,
    win_focused: bool = true,
    win_floating: bool = false,
    win_fullscreen: bool = false,
    win_maximized: bool = false,
    win_workspace: u32 = 1,
    toggle_fullscreen_calls: u32 = 0,
    toggle_maximized_calls: u32 = 0,
    runtime: ?*ConfigRuntime = null,
    spawn_once_calls: u32 = 0,
    spawn_once_seen: [8][128]u8 = undefined,
    spawn_once_seen_len: [8]usize = .{0} ** 8,
    spawn_once_seen_count: usize = 0,
    setenv_calls: u32 = 0,
    setenv_has_value: bool = false,
    last_setenv_key: [64]u8 = undefined,
    last_setenv_key_len: usize = 0,
    last_setenv_value: [128]u8 = undefined,
    last_setenv_value_len: usize = 0,

    set_layout_name: [64]u8 = undefined,
    set_layout_name_len: usize = 0,
    cycle_layout_calls: u32 = 0,
    workspace_calls: [8]u32 = .{0} ** 8,
    workspace_call_count: usize = 0,
    move_to_workspace_calls: [8]u32 = .{0} ** 8,
    move_to_workspace_call_count: usize = 0,
    master_ratio_delta: f32 = 0.0,
    master_ratio_calls: u32 = 0,
    master_count_delta: i32 = 0,
    master_count_calls: u32 = 0,
    swap_next_calls: u32 = 0,
    swap_prev_calls: u32 = 0,
    swap_master_calls: u32 = 0,
    toggle_floating_calls: u32 = 0,
    active_layout: []const u8 = "dwindle",
    active_workspace: u32 = 1,

    fn hostApi(self: *MockHost) HostApi {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = HostApi.VTable{
        .quit = onQuit,
        .reload = onReload,
        .spawnShell = onSpawnShell,
        .spawnArgv = onSpawnArgv,
        .spawnOnceShell = onSpawnOnceShell,
        .spawnOnceArgv = onSpawnOnceArgv,
        .setenv = onSetenv,
        .focusNext = onFocusNext,
        .focusPrev = onFocusPrev,
        .closeFocused = onCloseFocused,
        .getWindowAppId = onGetAppId,
        .getWindowTitle = onGetTitle,
        .isWindowFocused = onIsWindowFocused,
        .isWindowFloating = onIsWindowFloating,
        .isWindowFullscreen = onIsWindowFullscreen,
        .isWindowMaximized = onIsWindowMaximized,
        .getWindowWorkspace = onGetWindowWorkspace,
        .closeWindow = onCloseWindow,
        .setWindowOpacity = onSetOpacity,
        .setWindowFloating = onSetWindowFloating,
        .setWindowFullscreen = onSetWindowFullscreen,
        .setWindowMaximized = onSetWindowMaximized,
        .toggleWindowFloating = onToggleWindowFloating,
        .toggleWindowFullscreen = onToggleWindowFullscreen,
        .toggleWindowMaximized = onToggleWindowMaximized,
        .toggleFullscreen = onToggleFullscreen,
        .toggleMaximized = onToggleMaximized,
        .log = onLog,
        .setLayout = onSetLayout,
        .cycleLayout = onCycleLayout,
        .switchWorkspace = onSwitchWorkspace,
        .moveToWorkspace = onMoveToWorkspace,
        .adjustMasterRatio = onAdjustMasterRatio,
        .adjustMasterCount = onAdjustMasterCount,
        .swapNext = onSwapNext,
        .swapPrev = onSwapPrev,
        .swapMaster = onSwapMaster,
        .toggleFloating = onToggleFloating,
        .getLayout = onGetLayout,
        .getWorkspace = onGetWorkspace,
    };

    fn onQuit(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.quit_calls += 1;
    }

    fn onReload(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.reload_calls += 1;
        if (self.runtime) |rt| rt.requestReload();
    }

    fn onSpawnShell(ctx: *anyopaque, cmd: []const u8) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        const n = @min(self.last_spawn_shell.len, cmd.len);
        @memcpy(self.last_spawn_shell[0..n], cmd[0..n]);
        self.last_spawn_shell_len = n;
    }

    fn onSpawnArgv(ctx: *anyopaque, argv: []const []const u8) void {
        _ = ctx;
        _ = argv;
    }

    fn onSpawnOnceShell(ctx: *anyopaque, cmd: []const u8) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        for (self.spawn_once_seen[0..self.spawn_once_seen_count], 0..) |seen, i| {
            if (std.mem.eql(u8, seen[0..self.spawn_once_seen_len[i]], cmd)) return;
        }
        if (self.spawn_once_seen_count < self.spawn_once_seen.len) {
            const idx = self.spawn_once_seen_count;
            const n = @min(self.spawn_once_seen[idx].len, cmd.len);
            @memcpy(self.spawn_once_seen[idx][0..n], cmd[0..n]);
            self.spawn_once_seen_len[idx] = n;
            self.spawn_once_seen_count += 1;
        }
        self.spawn_once_calls += 1;
        const n = @min(self.last_spawn_shell.len, cmd.len);
        @memcpy(self.last_spawn_shell[0..n], cmd[0..n]);
        self.last_spawn_shell_len = n;
    }

    fn onSpawnOnceArgv(ctx: *anyopaque, argv: []const []const u8) void {
        _ = ctx;
        _ = argv;
    }

    fn onSetenv(ctx: *anyopaque, key: []const u8, value: ?[]const u8) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.setenv_calls += 1;
        const n = @min(self.last_setenv_key.len, key.len);
        @memcpy(self.last_setenv_key[0..n], key[0..n]);
        self.last_setenv_key_len = n;
        self.setenv_has_value = value != null;
        if (value) |v| {
            const vn = @min(self.last_setenv_value.len, v.len);
            @memcpy(self.last_setenv_value[0..vn], v[0..vn]);
            self.last_setenv_value_len = vn;
        } else {
            self.last_setenv_value_len = 0;
        }
    }

    fn onFocusNext(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.focus_next_calls += 1;
    }

    fn onFocusPrev(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.focus_prev_calls += 1;
    }

    fn onCloseFocused(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.close_focused_calls += 1;
    }

    fn onGetAppId(ctx: *anyopaque, window_id: u64) []const u8 {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) return self.win_app_id;
        return "";
    }

    fn onGetTitle(ctx: *anyopaque, window_id: u64) []const u8 {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) return self.win_title;
        return "";
    }

    fn onIsWindowFocused(ctx: *anyopaque, window_id: u64) bool {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        return window_id == self.win_id and self.win_focused;
    }

    fn onIsWindowFloating(ctx: *anyopaque, window_id: u64) bool {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        return window_id == self.win_id and self.win_floating;
    }

    fn onIsWindowFullscreen(ctx: *anyopaque, window_id: u64) bool {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        return window_id == self.win_id and self.win_fullscreen;
    }

    fn onIsWindowMaximized(ctx: *anyopaque, window_id: u64) bool {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        return window_id == self.win_id and self.win_maximized;
    }

    fn onGetWindowWorkspace(ctx: *anyopaque, window_id: u64) u32 {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) return self.win_workspace;
        return 0;
    }

    fn onCloseWindow(ctx: *anyopaque, window_id: u64) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_closed = true;
    }

    fn onSetOpacity(ctx: *anyopaque, window_id: u64, alpha: f32) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_opacity = alpha;
    }

    fn onSetWindowFloating(ctx: *anyopaque, window_id: u64, floating: bool) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_floating = floating;
    }

    fn onSetWindowFullscreen(ctx: *anyopaque, window_id: u64, fullscreen: bool) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_fullscreen = fullscreen;
    }

    fn onSetWindowMaximized(ctx: *anyopaque, window_id: u64, maximized: bool) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_maximized = maximized;
    }

    fn onToggleWindowFloating(ctx: *anyopaque, window_id: u64) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_floating = !self.win_floating;
    }

    fn onToggleWindowFullscreen(ctx: *anyopaque, window_id: u64) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_fullscreen = !self.win_fullscreen;
    }

    fn onToggleWindowMaximized(ctx: *anyopaque, window_id: u64) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_maximized = !self.win_maximized;
    }

    fn onToggleFullscreen(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.win_fullscreen = !self.win_fullscreen;
        self.toggle_fullscreen_calls += 1;
    }

    fn onToggleMaximized(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.win_maximized = !self.win_maximized;
        self.toggle_maximized_calls += 1;
    }

    fn onLog(ctx: *anyopaque, level: LogLevel, msg: []const u8) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (level == .err) {
            const n = @min(self.last_error_log.len, msg.len);
            @memcpy(self.last_error_log[0..n], msg[0..n]);
            self.last_error_log_len = n;
        }
    }

    fn onSetLayout(ctx: *anyopaque, name: []const u8) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        const n = @min(self.set_layout_name.len, name.len);
        @memcpy(self.set_layout_name[0..n], name[0..n]);
        self.set_layout_name_len = n;
    }

    fn onCycleLayout(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.cycle_layout_calls += 1;
    }

    fn onSwitchWorkspace(ctx: *anyopaque, workspace: u32) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (self.workspace_call_count < self.workspace_calls.len) {
            self.workspace_calls[self.workspace_call_count] = workspace;
            self.workspace_call_count += 1;
        }
    }

    fn onMoveToWorkspace(ctx: *anyopaque, workspace: u32) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (self.move_to_workspace_call_count < self.move_to_workspace_calls.len) {
            self.move_to_workspace_calls[self.move_to_workspace_call_count] = workspace;
            self.move_to_workspace_call_count += 1;
        }
    }

    fn onAdjustMasterRatio(ctx: *anyopaque, delta: f32) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.master_ratio_delta = delta;
        self.master_ratio_calls += 1;
    }

    fn onAdjustMasterCount(ctx: *anyopaque, delta: i32) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.master_count_delta = delta;
        self.master_count_calls += 1;
    }

    fn onSwapNext(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.swap_next_calls += 1;
    }

    fn onSwapPrev(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.swap_prev_calls += 1;
    }

    fn onSwapMaster(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.swap_master_calls += 1;
    }

    fn onToggleFloating(ctx: *anyopaque) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.toggle_floating_calls += 1;
    }

    fn onGetLayout(ctx: *anyopaque) []const u8 {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        return self.active_layout;
    }

    fn onGetWorkspace(ctx: *anyopaque) u32 {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        return self.active_workspace;
    }
};

test "1a. Color hex parser (#rrggbb and #rrggbbaa)" {
    const rgb = try Color.fromHex("#89b4fa");
    try std.testing.expectApproxEqAbs(@as(f32, 0x89) / 255.0, rgb.r, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0xb4) / 255.0, rgb.g, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0xfa) / 255.0, rgb.b, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rgb.a, 0.0001);

    const rgba = try Color.fromHex("#1e1e2e80");
    try std.testing.expectApproxEqAbs(@as(f32, 0x1e) / 255.0, rgba.r, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0x2e) / 255.0, rgba.b, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0x80) / 255.0, rgba.a, 0.0001);

    try std.testing.expectError(error.InvalidColorFormat, Color.fromHex("89b4fa"));
    try std.testing.expectError(error.InvalidColorFormat, Color.fromHex("#fff"));
    try std.testing.expectError(error.InvalidHexDigit, Color.fromHex("#zzzzzz"));
}

test "1b. Modifier, keysym, and default config parsing" {
    const mods = try config_mod.parseModifierString("alt + shift");
    try std.testing.expectEqual(
        @as(u32, @intCast(c.WLR_MODIFIER_ALT)) | @as(u32, @intCast(c.WLR_MODIFIER_SHIFT)),
        mods,
    );

    const sym = try config_mod.parseKeysym("Return");
    try std.testing.expectEqual(@as(c.xkb_keysym_t, @intCast(c.XKB_KEY_Return)), sym);

    var cfg = try Config.initDefault(std.testing.allocator);
    defer cfg.deinit();

    // Default config includes Phase 1 keybindings: Alt+Escape, Alt+Q, Alt+Tab
    try std.testing.expectEqual(@as(usize, 4), cfg.keybinds.items.len);
    try std.testing.expectEqualStrings("dwindle", cfg.layout.default_layout);
}

test "1c. Style gradient and nested style parsing via Lua" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    const lua_src =
        \\sand.setup({
        \\  layout = "master",
        \\  style = {
        \\    gaps_in = 4,
        \\    gaps_out = 10,
        \\    border_width = 3,
        \\    border_radius = 12.5,
        \\    border_active = { colors = { "#ff0000", "#0000ff" }, angle_deg = 90 },
        \\    border_inactive = "#222222cc",
        \\    opacity_active = 0.98,
        \\    opacity_inactive = 0.85,
        \\    blur = { enabled = true, radius = 6.5, passes = 3 },
        \\    shadow = { enabled = true, range = 24, offset_x = -2, offset_y = 8, color = "#00000066" },
        \\  },
        \\  animations = {
        \\    enabled = true,
        \\    duration_ms = 180,
        \\    easing = "spring",
        \\  },
        \\})
    ;
    try rt.loadString(lua_src, "test_style");

    try std.testing.expectEqualStrings("master", rt.config.layout.default_layout);
    try std.testing.expectEqual(@as(i32, 4), rt.config.style.gaps_in);
    try std.testing.expectEqual(@as(i32, 10), rt.config.style.gaps_out);
    try std.testing.expectEqual(@as(i32, 3), rt.config.style.border_width);
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), rt.config.style.border_radius, 0.001);

    switch (rt.config.style.border_active) {
        .gradient => |g| {
            try std.testing.expectApproxEqAbs(@as(f32, 1.0), g.colors[0].r, 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, 1.0), g.colors[1].b, 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, 90.0), g.angle_deg, 0.001);
        },
        .solid => return error.TestUnexpectedResult,
    }
    switch (rt.config.style.border_inactive) {
        .solid => |col| try std.testing.expectApproxEqAbs(@as(f32, 0xcc) / 255.0, col.a, 0.001),
        .gradient => return error.TestUnexpectedResult,
    }
    try std.testing.expect(rt.config.style.blur.enabled);
    try std.testing.expectEqual(@as(u32, 3), rt.config.style.blur.passes);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), rt.config.style.shadow.offset_x, 0.001);
    try std.testing.expectEqual(BuiltinEasing.spring, rt.config.animations.easing.builtin);
}

test "2. Load examples/init.lua with LuaJIT engine and verify hooks/keybinds/layouts" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile("examples/init.lua");

    try std.testing.expectEqualStrings("dwindle", rt.config.layout.default_layout);
    try std.testing.expectEqual(@as(i32, 6), rt.config.style.gaps_in);
    try std.testing.expectEqual(@as(i32, 12), rt.config.style.gaps_out);
    try std.testing.expectEqual(@as(u32, 220), rt.config.animations.duration_ms);
    try std.testing.expect(rt.config.layout.findCustom("centered_master") != null);
    try std.testing.expect(rt.config.layout.findCustom("monocle") != null);
    // Phase 3 adds layout/workspace bindings (1..9 workspace + move + layout actions).
    try std.testing.expect(rt.config.keybinds.items.len >= 30);

    // Trigger window_open hook on mock "foot" window -> examples/init.lua sets opacity 0.95
    rt.fireHook(.window_open, host.win_id);
    try std.testing.expectApproxEqAbs(@as(f32, 0.95), host.win_opacity, 0.001);

    // Trigger Alt+Return keybind -> examples/init.lua calls sand.spawn("odango")
    const alt_return_mods: u32 = @intCast(c.WLR_MODIFIER_ALT);
    const return_sym: c.xkb_keysym_t = @intCast(c.XKB_KEY_Return);
    var invoked = false;
    for (rt.config.keybinds.items) |kb| {
        if (kb.mods == alt_return_mods and kb.keysym == return_sym) {
            rt.callKeybind(kb.action.script_callback);
            invoked = true;
            break;
        }
    }
    try std.testing.expect(invoked);
    try std.testing.expectEqualStrings("odango", host.last_spawn_shell[0..host.last_spawn_shell_len]);
}

test "3. Custom Lua easing function evalEasing(t)" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 200,
        \\  easing = function(t)
        \\    return t * t
        \\  end
        \\}
    , "custom_easing");

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), rt.evalEasing(0.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), rt.evalEasing(0.5), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5625), rt.evalEasing(0.75), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rt.evalEasing(1.0), 0.0001);
}

test "4. Successful hot reload updates configuration and fires config_reload hook" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cfg_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(cfg_path);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ cfg_path, "init.lua" });
    defer std.testing.allocator.free(file_path);

    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.layout = "dwindle"
        \\sand.style = { gaps_in = 6, border_active = "#112233" }
        \\sand.animations = { easing = function(t) return t end }
        ,
    });

    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile(file_path);
    try std.testing.expectEqual(@as(i32, 6), rt.config.style.gaps_in);
    try std.testing.expectEqualStrings("dwindle", rt.config.layout.default_layout);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), rt.evalEasing(0.5), 0.0001);

    // Update file on disk and trigger reload
    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.layout = "master"
        \\sand.style = { gaps_in = 14, border_active = "#aabbcc" }
        \\sand.animations = { easing = function(t) return t * t * t end }
        \\sand.on("config_reload", function() sand.focus_next() end)
        ,
    });

    rt.requestReload();

    try std.testing.expectEqual(@as(i32, 14), rt.config.style.gaps_in);
    try std.testing.expectEqualStrings("master", rt.config.layout.default_layout);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), rt.evalEasing(0.5), 0.0001);
    try std.testing.expectEqual(@as(u32, 1), host.focus_next_calls);
}

test "5. Hot reload with Lua syntax/runtime errors rolls back safely to previous config" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dir_abs = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_abs);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ dir_abs, "init.lua" });
    defer std.testing.allocator.free(file_path);

    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.layout = "dwindle"
        \\sand.style = { gaps_in = 8, border_width = 3 }
        \\sand.animations = { easing = function(t) return t * 0.5 end }
        \\sand.bind("alt", "q", function() sand.close_focused() end)
        ,
    });

    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile(file_path);
    const original_engine = rt.engine;

    // 5a. Syntax error in updated file -> must keep original config & Lua state
    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data = "sand.style = { gaps_in = 999\nfunction broken(((",
    });
    try std.testing.expectError(error.ConfigLoadFailed, rt.loadFile(file_path));
    try std.testing.expectEqual(original_engine, rt.engine);
    try std.testing.expectEqual(@as(i32, 8), rt.config.style.gaps_in);
    try std.testing.expectEqual(@as(i32, 3), rt.config.style.border_width);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), rt.evalEasing(0.5), 0.0001);

    // 5b. Runtime / validation error (bad color) after partial mutations -> must roll back cleanly
    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.layout = "master"
        \\sand.style = { gaps_in = 99, border_active = "invalid-color" }
        ,
    });
    try std.testing.expectError(error.ConfigLoadFailed, rt.loadFile(file_path));
    try std.testing.expectEqualStrings("dwindle", rt.config.layout.default_layout);
    try std.testing.expectEqual(@as(i32, 8), rt.config.style.gaps_in);
    try std.testing.expect(host.last_error_log_len > 0);

    // Existing keybind callback in the preserved Lua state still works
    try std.testing.expectEqual(@as(usize, 1), rt.config.keybinds.items.len);
    rt.callKeybind(rt.config.keybinds.items[0].action.script_callback);
    try std.testing.expectEqual(@as(u32, 1), host.close_focused_calls);
}

test "6. Re-entrant sand.reload() from inside a Lua keybind defers safely" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dir_abs = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_abs);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ dir_abs, "init.lua" });
    defer std.testing.allocator.free(file_path);

    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.style = { gaps_in = 5 }
        \\sand.bind("alt+shift", "r", function()
        \\  sand.reload()
        \\end)
        ,
    });

    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();
    host.runtime = &rt;

    try rt.loadFile(file_path);
    try std.testing.expectEqual(@as(i32, 5), rt.config.style.gaps_in);

    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data = "sand.style = { gaps_in = 22 }",
    });

    // Calling the keybind runs `sand.reload()` while the old lua_State is active;
    // ConfigRuntime must defer state teardown until `callKeybind` unwinds.
    rt.callKeybind(rt.config.keybinds.items[0].action.script_callback);
    try std.testing.expectEqual(@as(u32, 1), host.reload_calls);
    try std.testing.expectEqual(@as(i32, 22), rt.config.style.gaps_in);
}

// ============================================================================
// Phase 3: layout engine and workspaces
// ============================================================================

test "7a. Master layout: 1/2/3 windows, gaps, master_ratio and master_count" {
    const area = Rect{ .x = 0, .y = 0, .width = 1000, .height = 600 };
    var out: [4]Rect = undefined;

    const opts = LayoutOptions{
        .gaps_in = 0,
        .gaps_out = 0,
        .master_ratio = 0.6,
        .master_count = 1,
    };

    try std.testing.expectEqual(@as(usize, 1), master_mod.compute(area, 1, opts, out[0..1]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 1000, .height = 600 });

    try std.testing.expectEqual(@as(usize, 2), master_mod.compute(area, 2, opts, out[0..2]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 600, .height = 600 });
    try expectRect(out[1], .{ .x = 600, .y = 0, .width = 400, .height = 600 });

    try std.testing.expectEqual(@as(usize, 3), master_mod.compute(area, 3, opts, out[0..3]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 600, .height = 600 });
    try expectRect(out[1], .{ .x = 600, .y = 0, .width = 400, .height = 300 });
    try expectRect(out[2], .{ .x = 600, .y = 300, .width = 400, .height = 300 });

    // gaps_out shrinks the outer area, gaps_in separates master and stack.
    const gapped = LayoutOptions{
        .gaps_in = 5,
        .gaps_out = 10,
        .master_ratio = 0.5,
        .master_count = 1,
    };
    try std.testing.expectEqual(@as(usize, 2), master_mod.compute(area, 2, gapped, out[0..2]));
    try expectRect(out[0], .{ .x = 10, .y = 10, .width = 490, .height = 580 });
    try expectRect(out[1], .{ .x = 505, .y = 10, .width = 485, .height = 580 });

    try std.testing.expectEqual(@as(usize, 3), master_mod.compute(area, 3, gapped, out[0..3]));
    try expectRect(out[1], .{ .x = 505, .y = 10, .width = 485, .height = 287 });
    try expectRect(out[2], .{ .x = 505, .y = 302, .width = 485, .height = 288 });

    // More master slots than windows: equal columns, full height.
    const two_masters = LayoutOptions{
        .gaps_in = 0,
        .gaps_out = 0,
        .master_ratio = 0.6,
        .master_count = 2,
    };
    _ = master_mod.compute(area, 2, two_masters, out[0..2]);
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 500, .height = 600 });
    try expectRect(out[1], .{ .x = 500, .y = 0, .width = 500, .height = 600 });

    _ = master_mod.compute(area, 3, two_masters, out[0..3]);
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 300, .height = 600 });
    try expectRect(out[1], .{ .x = 300, .y = 0, .width = 300, .height = 600 });
    try expectRect(out[2], .{ .x = 600, .y = 0, .width = 400, .height = 600 });

    // Out-of-range ratio is clamped to 0.85 before computing.
    const extreme = LayoutOptions{
        .gaps_in = 0,
        .gaps_out = 0,
        .master_ratio = 0.99,
        .master_count = 1,
    };
    _ = master_mod.compute(area, 2, extreme, out[0..2]);
    try std.testing.expectEqual(@as(i32, 850), out[0].width);
}

test "7b. Dwindle layout: 1/2/3/4 windows, gaps and rounding" {
    const area = Rect{ .x = 0, .y = 0, .width = 1000, .height = 600 };
    var out: [4]Rect = undefined;

    const opts = LayoutOptions{
        .gaps_in = 0,
        .gaps_out = 0,
        .master_ratio = 0.55,
        .master_count = 1,
    };

    try std.testing.expectEqual(@as(usize, 1), dwindle_mod.compute(area, 1, opts, out[0..1]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 1000, .height = 600 });

    try std.testing.expectEqual(@as(usize, 2), dwindle_mod.compute(area, 2, opts, out[0..2]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 500, .height = 600 });
    try expectRect(out[1], .{ .x = 500, .y = 0, .width = 500, .height = 600 });

    try std.testing.expectEqual(@as(usize, 3), dwindle_mod.compute(area, 3, opts, out[0..3]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 500, .height = 600 });
    try expectRect(out[1], .{ .x = 500, .y = 0, .width = 500, .height = 300 });
    try expectRect(out[2], .{ .x = 500, .y = 300, .width = 500, .height = 300 });

    try std.testing.expectEqual(@as(usize, 4), dwindle_mod.compute(area, 4, opts, out[0..4]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 500, .height = 600 });
    try expectRect(out[1], .{ .x = 500, .y = 0, .width = 500, .height = 300 });
    try expectRect(out[2], .{ .x = 500, .y = 300, .width = 250, .height = 300 });
    try expectRect(out[3], .{ .x = 750, .y = 300, .width = 250, .height = 300 });

    // gaps_out shrinks the root area, gaps_in separates both halves.
    const gapped = LayoutOptions{
        .gaps_in = 6,
        .gaps_out = 10,
        .master_ratio = 0.55,
        .master_count = 1,
    };
    _ = dwindle_mod.compute(area, 2, gapped, out[0..2]);
    try expectRect(out[0], .{ .x = 10, .y = 10, .width = 487, .height = 580 });
    try expectRect(out[1], .{ .x = 503, .y = 10, .width = 487, .height = 580 });

    // Odd widths leave the rounding remainder to the trailing window.
    const odd_area = Rect{ .x = 0, .y = 0, .width = 999, .height = 600 };
    _ = dwindle_mod.compute(odd_area, 2, opts, out[0..2]);
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 499, .height = 600 });
    try expectRect(out[1], .{ .x = 499, .y = 0, .width = 500, .height = 600 });
}

test "7c. Stage layout: single window, left strip, and focus swap" {
    const area = Rect{ .x = 0, .y = 0, .width = 1000, .height = 600 };
    const opts = LayoutOptions{
        .gaps_in = 0,
        .gaps_out = 0,
        .master_ratio = 0.6,
        .master_count = 1,
    };
    var out: [4]Rect = undefined;

    var one = [_]WindowInfo{.{ .focused = true }};
    try std.testing.expectEqual(@as(usize, 1), stage_mod.compute(area, &one, opts, out[0..1]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 1000, .height = 600 });

    // Two windows: focus on the first one keeps it on the stage.
    var two = [_]WindowInfo{ .{ .focused = true }, .{} };
    try std.testing.expectEqual(@as(usize, 2), stage_mod.compute(area, &two, opts, out[0..2]));
    // strip = clamp(1000 * (1 - 0.6), 180, 360) = 360
    try expectRect(out[0], .{ .x = 360, .y = 0, .width = 640, .height = 600 });
    try expectRect(out[1], .{ .x = 0, .y = 0, .width = 360, .height = 600 });

    // Focus swaps: the previously staged window drops into the strip and the
    // newly focused window takes the stage (inputs keep their order).
    var two_swapped = [_]WindowInfo{ .{}, .{ .focused = true } };
    try std.testing.expectEqual(@as(usize, 2), stage_mod.compute(area, &two_swapped, opts, out[0..2]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 360, .height = 600 });
    try expectRect(out[1], .{ .x = 360, .y = 0, .width = 640, .height = 600 });

    // Three windows: the two parked windows split the strip vertically.
    var three = [_]WindowInfo{ .{ .focused = true }, .{}, .{} };
    try std.testing.expectEqual(@as(usize, 3), stage_mod.compute(area, &three, opts, out[0..3]));
    try expectRect(out[0], .{ .x = 360, .y = 0, .width = 640, .height = 600 });
    try expectRect(out[1], .{ .x = 0, .y = 0, .width = 360, .height = 300 });
    try expectRect(out[2], .{ .x = 0, .y = 300, .width = 360, .height = 300 });

    // Focusing the middle window moves it to the stage and re-stacks the strip
    // in the original window order.
    var three_middle = [_]WindowInfo{ .{}, .{ .focused = true }, .{} };
    try std.testing.expectEqual(@as(usize, 3), stage_mod.compute(area, &three_middle, opts, out[0..3]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 360, .height = 300 });
    try expectRect(out[1], .{ .x = 360, .y = 0, .width = 640, .height = 600 });
    try expectRect(out[2], .{ .x = 0, .y = 300, .width = 360, .height = 300 });

    // Default-ish ratio 0.76 -> strip = 240 px on this area.
    const ratio76 = LayoutOptions{
        .gaps_in = 0,
        .gaps_out = 0,
        .master_ratio = 0.76,
        .master_count = 1,
    };
    try std.testing.expectEqual(@as(usize, 2), stage_mod.compute(area, &two_swapped, ratio76, out[0..2]));
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 240, .height = 600 });
    try expectRect(out[1], .{ .x = 240, .y = 0, .width = 760, .height = 600 });

    // No focused window: the first window still takes the stage.
    var none_focused = [_]WindowInfo{ .{}, .{} };
    _ = stage_mod.compute(area, &none_focused, ratio76, out[0..2]);
    try expectRect(out[0], .{ .x = 240, .y = 0, .width = 760, .height = 600 });

    // gaps_out insets the stage/strip; gaps_in separates strip rows.
    const gapped = LayoutOptions{
        .gaps_in = 6,
        .gaps_out = 10,
        .master_ratio = 0.6,
        .master_count = 1,
    };
    try std.testing.expectEqual(@as(usize, 1), stage_mod.compute(area, &one, gapped, out[0..1]));
    try expectRect(out[0], .{ .x = 10, .y = 10, .width = 980, .height = 580 });

    try std.testing.expectEqual(@as(usize, 3), stage_mod.compute(area, &three, gapped, out[0..3]));
    try expectRect(out[0], .{ .x = 376, .y = 10, .width = 614, .height = 580 });
    try expectRect(out[1], .{ .x = 10, .y = 10, .width = 360, .height = 287 });
    try expectRect(out[2], .{ .x = 10, .y = 303, .width = 360, .height = 287 });

    // The engine dispatches "stage" as a built-in and forwards focus flags.
    var cfg = try Config.initEmpty(std.testing.allocator);
    defer cfg.deinit();
    const written = layout_mod.compute(&cfg, "stage", area, &three_middle, opts, out[0..3]);
    try std.testing.expectEqual(@as(usize, 3), written);
    try expectRect(out[1], .{ .x = 360, .y = 0, .width = 640, .height = 600 });

    // Strip width honours the documented 180..360 px clamp.
    try std.testing.expectEqual(@as(i32, 360), stage_mod.stripWidth(1920, 0.55));
    try std.testing.expectEqual(@as(i32, 180), stage_mod.stripWidth(1000, 0.9));
}

test "7d. Floating layout: cascade placement and saved floating_geo preservation" {
    const area = Rect{ .x = 0, .y = 0, .width = 1000, .height = 600 };
    const opts = LayoutOptions{ .gaps_in = 0, .gaps_out = 0 };
    var out: [3]Rect = undefined;

    const inputs = [_]floating_mod.Input{
        .{ .geo = null, .natural_width = 400, .natural_height = 300 },
        .{ .geo = null },
        .{ .geo = Rect{ .x = 100, .y = 120, .width = 500, .height = 350 } },
    };

    const result = floating_mod.compute(area, opts, &inputs, 5, out[0..3]);
    try std.testing.expectEqual(@as(usize, 3), result.written);
    try std.testing.expectEqual(@as(usize, 2), result.placed);
    try std.testing.expectEqual(@as(u32, 7), result.next_cascade);

    // Slot 5: 400x300 window -> 32 px cascade step from the top-left.
    try expectRect(out[0], .{ .x = 160, .y = 0, .width = 400, .height = 300 });
    // Natural fallback is 65% x 70% of the usable area (650x420 here).
    try expectRect(out[1], .{ .x = 192, .y = 0, .width = 650, .height = 420 });
    // Saved geometry is restored verbatim.
    try expectRect(out[2], .{ .x = 100, .y = 120, .width = 500, .height = 350 });

    // Returning to `floating` after another layout: all geos are preserved and
    // no cascade slot is consumed.
    const restored = [_]floating_mod.Input{
        .{ .geo = out[0] },
        .{ .geo = out[1] },
        .{ .geo = out[2] },
    };
    const restored_result = floating_mod.compute(area, opts, &restored, 7, out[0..3]);
    try std.testing.expectEqual(@as(usize, 0), restored_result.placed);
    try std.testing.expectEqual(@as(u32, 7), restored_result.next_cascade);
    try expectRect(out[0], .{ .x = 160, .y = 0, .width = 400, .height = 300 });
    try expectRect(out[1], .{ .x = 192, .y = 0, .width = 650, .height = 420 });
    try expectRect(out[2], .{ .x = 100, .y = 120, .width = 500, .height = 350 });

    // Cascade wraps back to the first slot when it would leave the area.
    const wrapped = floating_mod.compute(area, opts, &inputs, 1000, out[0..1]);
    try std.testing.expectEqual(@as(u32, 1001), wrapped.next_cascade);
    try std.testing.expect(out[0].x >= area.x and out[0].x + out[0].width <= area.x + area.width);
    try std.testing.expect(out[0].y >= area.y and out[0].y + out[0].height <= area.y + area.height);

    // Tiny areas clamp to the minimum size instead of overflowing.
    var tiny_out: [1]Rect = undefined;
    const tiny = Rect{ .x = 0, .y = 0, .width = 200, .height = 100 };
    _ = floating_mod.compute(tiny, opts, &.{floating_mod.Input{}}, 0, tiny_out[0..1]);
    try expectRect(tiny_out[0], .{ .x = 0, .y = 0, .width = 130, .height = 80 });
}

test "7e. cycle_layout order: dwindle -> stage -> floating -> custom -> dwindle" {
    const no_custom = [_]config_mod.CustomLayout{};

    try std.testing.expectEqualStrings("stage", layout_mod.nextLayout("dwindle", &no_custom));
    try std.testing.expectEqualStrings("floating", layout_mod.nextLayout("stage", &no_custom));
    try std.testing.expectEqualStrings("dwindle", layout_mod.nextLayout("floating", &no_custom));
    // `master` stays available via set_layout() but is outside the cycle.
    try std.testing.expectEqualStrings("dwindle", layout_mod.nextLayout("master", &no_custom));
    try std.testing.expectEqualStrings("dwindle", layout_mod.nextLayout("stale-layout", &no_custom));

    var customs = [_]config_mod.CustomLayout{
        .{ .name = "centered_master", .callback = .{ .id = 1 } },
        .{ .name = "monocle", .callback = .{ .id = 2 } },
    };
    try std.testing.expectEqualStrings("centered_master", layout_mod.nextLayout("floating", &customs));
    try std.testing.expectEqualStrings("monocle", layout_mod.nextLayout("centered_master", &customs));
    try std.testing.expectEqualStrings("dwindle", layout_mod.nextLayout("monocle", &customs));

    try std.testing.expect(layout_mod.isBuiltin("dwindle"));
    try std.testing.expect(layout_mod.isBuiltin("stage"));
    try std.testing.expect(layout_mod.isBuiltin("floating"));
    try std.testing.expect(layout_mod.isBuiltin("master"));
    try std.testing.expect(!layout_mod.isBuiltin("monocle"));
}

test "7f. Eight-way resize edge hit testing, cursor names, and button priority" {
    const w: i32 = 800;
    const h: i32 = 600;
    const insets = config_mod.Insets{ .top = 28, .right = 6, .bottom = 6, .left = 6 };
    const border = decoration_mod.RESIZE_BORDER_PX;

    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.top_left,
        decoration_mod.hitTestResizeEdge(2.0, 3.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.top,
        decoration_mod.hitTestResizeEdge(400.0, 3.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.top_right,
        decoration_mod.hitTestResizeEdge(797.0, 3.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.left,
        decoration_mod.hitTestResizeEdge(2.0, 300.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.right,
        decoration_mod.hitTestResizeEdge(797.0, 300.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.bottom_left,
        decoration_mod.hitTestResizeEdge(2.0, 597.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.bottom,
        decoration_mod.hitTestResizeEdge(400.0, 597.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.bottom_right,
        decoration_mod.hitTestResizeEdge(797.0, 597.0, w, h, insets, border),
    );

    // Titlebar area below the top 8 px band is not a resize edge.
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.none,
        decoration_mod.hitTestResizeEdge(400.0, 20.0, w, h, insets, border),
    );
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.none,
        decoration_mod.hitTestResizeEdge(400.0, 300.0, w, h, insets, border),
    );
    // Outside the window is never a resize edge.
    try std.testing.expectEqual(
        decoration_mod.ResizeEdge.none,
        decoration_mod.hitTestResizeEdge(-1.0, 300.0, w, h, insets, border),
    );

    // Every edge maps to the documented xcursor name and wlroots edge bits.
    try std.testing.expectEqualStrings("top_side", decoration_mod.cursorNameForEdge(.top));
    try std.testing.expectEqualStrings("bottom_side", decoration_mod.cursorNameForEdge(.bottom));
    try std.testing.expectEqualStrings("left_side", decoration_mod.cursorNameForEdge(.left));
    try std.testing.expectEqualStrings("right_side", decoration_mod.cursorNameForEdge(.right));
    try std.testing.expectEqualStrings("top_left_corner", decoration_mod.cursorNameForEdge(.top_left));
    try std.testing.expectEqualStrings("top_right_corner", decoration_mod.cursorNameForEdge(.top_right));
    try std.testing.expectEqualStrings("bottom_left_corner", decoration_mod.cursorNameForEdge(.bottom_left));
    try std.testing.expectEqualStrings("bottom_right_corner", decoration_mod.cursorNameForEdge(.bottom_right));
    try std.testing.expectEqualStrings("default", decoration_mod.cursorNameForEdge(.none));

    try std.testing.expectEqual(
        @as(u32, 1 | 4),
        decoration_mod.toWlrEdges(.top_left),
    );
    try std.testing.expectEqual(@as(u32, 2 | 8), decoration_mod.toWlrEdges(.bottom_right));

    // Caption buttons block edge resizing; drag-only titlebars do not.
    const button = decoration_mod.HitRegion{
        .id = "btn_close",
        .x = 700,
        .y = 4,
        .w = 42,
        .h = 20,
        .on_click = .{ .id = 7 },
    };
    const titlebar = decoration_mod.HitRegion{
        .id = "titlebar",
        .x = 0,
        .y = 0,
        .w = 800,
        .h = 28,
        .drag = true,
        .on_double_click = .{ .id = 8 },
    };
    try std.testing.expect(decoration_mod.regionBlocksResize(button));
    try std.testing.expect(!decoration_mod.regionBlocksResize(titlebar));
}

test "7g. Lua custom layout receives area/windows/opts and returned rects are used" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.register_layout("probe", function(area, windows, opts)
        \\  local ok = windows[1].app_id == "foot"
        \\    and windows[1].title == "term one"
        \\    and windows[1].floating == false
        \\    and windows[2].app_id == "kitty"
        \\    and opts.gaps_in == 4
        \\    and opts.gaps_out == 8
        \\    and math.abs(opts.master_ratio - 0.55) < 0.001
        \\    and opts.master_count == 1
        \\  local rects = {}
        \\  for i = 1, #windows do
        \\    rects[i] = {
        \\      x = area.x + area.width - (ok and 100 or 1),
        \\      y = area.y,
        \\      width = math.floor((ok and area.width or 1) / #windows),
        \\      height = area.height,
        \\    }
        \\  end
        \\  return rects
        \\end)
    , "custom_layout_probe");

    const windows = [_]WindowInfo{
        .{ .app_id = "foot", .title = "term one", .floating = false },
        .{ .app_id = "kitty", .title = "term two", .floating = false },
    };
    const area = Rect{ .x = 0, .y = 0, .width = 800, .height = 600 };
    const opts = LayoutOptions{
        .gaps_in = 4,
        .gaps_out = 8,
        .master_ratio = 0.55,
        .master_count = 1,
    };
    var out: [2]Rect = undefined;

    const written = layout_mod.compute(&rt.config, "probe", area, windows[0..], opts, out[0..]);
    try std.testing.expectEqual(@as(usize, 2), written);
    try expectRect(out[0], .{ .x = 700, .y = 0, .width = 400, .height = 600 });
    try expectRect(out[1], .{ .x = 700, .y = 0, .width = 400, .height = 600 });
    try std.testing.expectEqual(@as(usize, 0), host.last_error_log_len);
}

test "7h. Lua errors and malformed layout results fall back to dwindle safely" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.register_layout("explode", function(area, windows)
        \\  error("layout exploded")
        \\end)
        \\
        \\sand.register_layout("wrong_count", function(area, windows)
        \\  return { { x = area.x, y = area.y, width = area.width, height = area.height } }
        \\end)
        \\
        \\sand.register_layout("wrong_type", function(area, windows)
        \\  local rects = {}
        \\  for i = 1, #windows do
        \\    rects[i] = { x = "nope", y = 0, width = 10, height = 10 }
        \\  end
        \\  return rects
        \\end)
        \\
        \\sand.register_layout("missing_fields", function(area, windows)
        \\  local rects = {}
        \\  for i = 1, #windows do
        \\    rects[i] = { x = area.x, y = area.y }
        \\  end
        \\  return rects
        \\end)
    , "custom_layout_failures");

    const windows = [_]WindowInfo{
        .{ .app_id = "foot", .title = "a", .floating = false },
        .{ .app_id = "foot", .title = "b", .floating = false },
    };
    const area = Rect{ .x = 0, .y = 0, .width = 1000, .height = 600 };
    const opts = LayoutOptions{
        .gaps_in = 5,
        .gaps_out = 10,
        .master_ratio = 0.55,
        .master_count = 1,
    };

    var expected: [2]Rect = undefined;
    _ = dwindle_mod.compute(area, 2, opts, expected[0..]);

    const failing_layouts = [_][]const u8{
        "explode",
        "wrong_count",
        "wrong_type",
        "missing_fields",
        "not_registered",
    };

    for (failing_layouts) |name| {
        var out: [2]Rect = undefined;
        const written = layout_mod.compute(&rt.config, name, area, windows[0..], opts, out[0..]);
        try std.testing.expectEqual(@as(usize, 2), written);
        try expectRects(out[0..], expected[0..]);
    }

    // The engine logged the Lua failure / invalid result instead of crashing.
    try std.testing.expect(host.last_error_log_len > 0);
}

test "7i. Workspace manager keeps layout state independent and clamps ratio/count" {
    var manager = try workspace_mod.Manager.init(std.testing.allocator, "dwindle");
    defer manager.deinit();

    try std.testing.expectEqual(@as(u32, 1), manager.active);
    try std.testing.expectEqual(@as(usize, 9), manager.workspaces.len);

    var id: u32 = 1;
    while (id <= workspace_mod.MAX_WORKSPACES) : (id += 1) {
        const ws = manager.get(id);
        try std.testing.expectEqualStrings("dwindle", ws.layout_name);
        try std.testing.expectApproxEqAbs(@as(f32, 0.55), ws.master_ratio, 0.0001);
        try std.testing.expectEqual(@as(u32, 1), ws.master_count);
    }

    // Layouts are per-workspace.
    try manager.setLayout(2, "master");
    try manager.setLayout(3, "centered_master");
    try std.testing.expectEqualStrings("dwindle", manager.get(1).layout_name);
    try std.testing.expectEqualStrings("master", manager.get(2).layout_name);
    try std.testing.expectEqualStrings("centered_master", manager.get(3).layout_name);

    // Ratios are clamped into [0.15, 0.85].
    manager.setMasterRatio(2, 0.99);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), manager.get(2).master_ratio, 0.0001);
    manager.setMasterRatio(2, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), manager.get(2).master_ratio, 0.0001);
    manager.adjustMasterRatio(2, 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.20), manager.get(2).master_ratio, 0.0001);
    manager.adjustMasterRatio(2, 10.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), manager.get(2).master_ratio, 0.0001);

    // Master count never drops below 1 and is capped.
    manager.adjustMasterCount(2, -5);
    try std.testing.expectEqual(@as(u32, 1), manager.get(2).master_count);
    manager.adjustMasterCount(2, 2);
    try std.testing.expectEqual(@as(u32, 3), manager.get(2).master_count);
    manager.setMasterCount(2, 100);
    try std.testing.expectEqual(@as(u32, 16), manager.get(2).master_count);

    // Tiling order helpers maintain uniqueness and ordering.
    const ws = manager.get(1);
    try ws.addWindow(std.testing.allocator, 10);
    try ws.addWindow(std.testing.allocator, 20);
    try ws.addWindow(std.testing.allocator, 30);
    try ws.addWindow(std.testing.allocator, 20);
    try std.testing.expectEqual(@as(usize, 3), ws.order.items.len);
    try std.testing.expectEqual(@as(?usize, 1), ws.indexOf(20));

    ws.swapPositions(0, 2);
    try std.testing.expectEqualSlices(u64, &.{ 30, 20, 10 }, ws.order.items);

    ws.moveToFront(10);
    try std.testing.expectEqualSlices(u64, &.{ 10, 30, 20 }, ws.order.items);

    ws.focus_id = 30;
    ws.removeWindow(30);
    try std.testing.expectEqualSlices(u64, &.{ 10, 20 }, ws.order.items);
    try std.testing.expectEqual(@as(?u64, null), ws.focus_id);

    // Active workspace switching clamps to 1..9.
    try std.testing.expect(manager.setActive(5));
    try std.testing.expectEqual(@as(u32, 5), manager.active);
    try std.testing.expect(!manager.setActive(5));
    try std.testing.expect(manager.setActive(99));
    try std.testing.expectEqual(@as(u32, 9), manager.active);
}

test "8. Lua layout/workspace actions reach HostApi" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.set_layout("master")
        \\sand.cycle_layout()
        \\sand.workspace(3)
        \\sand.move_to_workspace(4)
        \\sand.adjust_master_ratio(0.05)
        \\sand.adjust_master_count(-1)
        \\sand.swap_next()
        \\sand.swap_prev()
        \\sand.swap_master()
        \\sand.toggle_floating()
    , "phase3_actions");

    try std.testing.expectEqualStrings("master", host.set_layout_name[0..host.set_layout_name_len]);
    try std.testing.expectEqual(@as(u32, 1), host.cycle_layout_calls);
    try std.testing.expectEqualSlices(u32, &.{3}, host.workspace_calls[0..host.workspace_call_count]);
    try std.testing.expectEqualSlices(u32, &.{4}, host.move_to_workspace_calls[0..host.move_to_workspace_call_count]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), host.master_ratio_delta, 0.0001);
    try std.testing.expectEqual(@as(u32, 1), host.master_ratio_calls);
    try std.testing.expectEqual(@as(i32, -1), host.master_count_delta);
    try std.testing.expectEqual(@as(u32, 1), host.master_count_calls);
    try std.testing.expectEqual(@as(u32, 1), host.swap_next_calls);
    try std.testing.expectEqual(@as(u32, 1), host.swap_prev_calls);
    try std.testing.expectEqual(@as(u32, 1), host.swap_master_calls);
    try std.testing.expectEqual(@as(u32, 1), host.toggle_floating_calls);

    // Invalid workspace arguments are rejected by the Lua API (safe error, no crash).
    try std.testing.expectError(
        error.ConfigLoadFailed,
        rt.loadString("sand.workspace(10)", "bad_workspace"),
    );
}

test "9. Reload requested from inside a Lua layout is deferred until the layout call returns" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dir_abs = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_abs);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ dir_abs, "init.lua" });
    defer std.testing.allocator.free(file_path);

    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.style = { gaps_in = 5 }
        \\sand.register_layout("reload_layout", function(area, windows)
        \\  sand.reload()
        \\  local rects = {}
        \\  for i = 1, #windows do
        \\    rects[i] = { x = area.x, y = area.y, width = area.width, height = area.height }
        \\  end
        \\  return rects
        \\end)
        ,
    });

    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();
    host.runtime = &rt;

    try rt.loadFile(file_path);
    try std.testing.expectEqual(@as(i32, 5), rt.config.style.gaps_in);

    // New config content, but not yet reloaded: the Lua layout below calls
    // sand.reload() while its own Lua state is active.
    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.style = { gaps_in = 7 }
        \\sand.register_layout("reload_layout", function(area, windows)
        \\  sand.reload()
        \\  local rects = {}
        \\  for i = 1, #windows do
        \\    rects[i] = { x = area.x, y = area.y, width = area.width, height = area.height }
        \\  end
        \\  return rects
        \\end)
        ,
    });

    const windows = [_]WindowInfo{.{ .app_id = "foot", .title = "t", .floating = false }};
    const area = Rect{ .x = 0, .y = 0, .width = 800, .height = 600 };
    const opts = LayoutOptions{ .gaps_in = 0, .gaps_out = 0, .master_ratio = 0.55, .master_count = 1 };
    var out: [1]Rect = undefined;

    // Mirror Server.arrange(): the layout evaluation is bracketed so a reload
    // from inside the Lua callback cannot free the active Lua state.
    rt.beginScriptCall();
    const written = layout_mod.compute(&rt.config, "reload_layout", area, windows[0..], opts, out[0..]);
    rt.endScriptCall();

    try std.testing.expectEqual(@as(usize, 1), written);
    try expectRect(out[0], .{ .x = 0, .y = 0, .width = 800, .height = 600 });
    // The deferred reload ran after the layout call returned.
    try std.testing.expectEqual(@as(i32, 7), rt.config.style.gaps_in);
}

// ============================================================================
// Phase 4: animation engine, GLES2 style config, and shader integrity
// ============================================================================

test "10a. Built-in easings including ease_out_expo and spring" {
    const easings = [_][]const u8{
        "linear",
        "ease_out_cubic",
        "ease_in_out_cubic",
        "ease_out_expo",
        "spring",
    };

    for (easings) |name| {
        const b = BuiltinEasing.fromString(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), b.eval(0.0), 0.0001);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), b.eval(1.0), 0.0001);
        const mid = b.eval(0.5);
        try std.testing.expect(!std.math.isNan(mid) and !std.math.isInf(mid));
        try std.testing.expect(mid > 0.0);
    }

    try std.testing.expectApproxEqAbs(
        @as(f32, 0.5),
        BuiltinEasing.linear.eval(0.5),
        0.0001,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.875),
        BuiltinEasing.ease_out_cubic.eval(0.5),
        0.0001,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 1.0 - @exp2(@as(f32, -5.0))),
        BuiltinEasing.ease_out_expo.eval(0.5),
        0.0001,
    );
}

test "10b. Animation interpolation, completion, disabled snap, and any_active idle tracking" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 200,
        \\  easing = "linear",
        \\}
    , "anim_linear");

    var anim = animation.WindowAnim{};
    var engine = animation.Engine{};
    const anim_list = [_]*animation.WindowAnim{&anim};

    // Initial placement snaps geometry immediately and fades opacity in from 0.
    const r0 = animation.RectF{ .x = 10, .y = 20, .width = 400, .height = 300 };
    try std.testing.expect(anim.animateTo(r0, 1.0, rt.config.animations, 1_000_000_000));
    engine.markActive();
    try std.testing.expect(animation.RectF.approxEql(anim.current_geo, r0, 0.001));
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), anim.current_opacity, 0.001);

    // Midpoint (100ms of 200ms) -> opacity 0.5, still active.
    try std.testing.expect(engine.tick(1_100_000_000, &anim_list, &rt));
    try std.testing.expect(engine.any_active);
    try std.testing.expectEqual(@as(usize, 1), engine.active_count);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), anim.current_opacity, 0.001);

    // Completion (>= 200ms) -> snaps to target and sets any_active = false.
    try std.testing.expect(!engine.tick(1_200_000_000, &anim_list, &rt));
    try std.testing.expect(!engine.any_active);
    try std.testing.expectEqual(@as(usize, 0), engine.active_count);
    try std.testing.expect(!anim.active);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), anim.current_opacity, 0.001);

    // Subsequent re-layout animates geometry smoothly from r0 -> r1.
    const r1 = animation.RectF{ .x = 110, .y = 120, .width = 800, .height = 500 };
    try std.testing.expect(anim.animateTo(r1, 0.8, rt.config.animations, 2_000_000_000));
    engine.markActive();

    try std.testing.expect(engine.tick(2_100_000_000, &anim_list, &rt));
    try std.testing.expect(engine.any_active);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), anim.current_geo.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 70.0), anim.current_geo.y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), anim.current_geo.width, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), anim.current_geo.height, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), anim.current_opacity, 0.001);

    try std.testing.expect(!engine.tick(2_250_000_000, &anim_list, &rt));
    try std.testing.expect(!engine.any_active);
    try std.testing.expect(animation.RectF.approxEql(anim.current_geo, r1, 0.001));
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), anim.current_opacity, 0.001);

    // Disabled animations snap immediately.
    try rt.loadString("sand.animations = { enabled = false }", "anim_disabled");
    const r2 = animation.RectF{ .x = 0, .y = 0, .width = 1280, .height = 720 };
    try std.testing.expect(!anim.animateTo(r2, 1.0, rt.config.animations, 3_000_000_000));
    try std.testing.expect(animation.RectF.approxEql(anim.current_geo, r2, 0.001));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), anim.current_opacity, 0.001);
}

test "10c. Animation custom Lua easing and safe fallback on Lua error/NaN/Inf" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    // Custom quadratic easing in animation step.
    try rt.loadString(
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 200,
        \\  easing = function(t) return t * t end,
        \\}
    , "anim_custom");

    var anim = animation.WindowAnim{};
    anim.snap(.{ .x = 0, .y = 0, .width = 100, .height = 100 }, 1.0);
    _ = anim.animateTo(.{ .x = 200, .y = 0, .width = 300, .height = 100 }, 1.0, rt.config.animations, 1_000_000_000);
    _ = anim.step(1_100_000_000, &rt); // t = 0.5 -> t*t = 0.25
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), anim.current_geo.x, 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 150.0), anim.current_geo.width, 0.05);

    // Error / NaN / Inf custom easings must fall back safely to ease_out_cubic.
    const expected_mid = BuiltinEasing.ease_out_cubic.eval(0.5);

    try rt.loadString(
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 200,
        \\  easing = function(t) error("boom") end,
        \\}
    , "anim_err");
    try std.testing.expectApproxEqAbs(expected_mid, rt.evalEasing(0.5), 0.0001);

    try rt.loadString(
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 200,
        \\  easing = function(t) return 0 / 0 end,
        \\}
    , "anim_nan");
    try std.testing.expectApproxEqAbs(expected_mid, rt.evalEasing(0.5), 0.0001);

    try rt.loadString(
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 200,
        \\  easing = function(t) return 1 / 0 end,
        \\}
    , "anim_inf");
    try std.testing.expectApproxEqAbs(expected_mid, rt.evalEasing(0.5), 0.0001);
}

test "10d. Animation Engine idle tick is O(1) and does not step windows" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.animations = { enabled = true, duration_ms = 200, easing = "linear" }
    , "anim_idle_o1");

    var anim = animation.WindowAnim{};
    const r0 = animation.RectF{ .x = 0, .y = 0, .width = 100, .height = 100 };
    const r1 = animation.RectF{ .x = 100, .y = 0, .width = 200, .height = 200 };
    anim.snap(r0, 1.0);
    try std.testing.expect(anim.animateTo(r1, 1.0, rt.config.animations, 1_000_000_000));

    var engine = animation.Engine{};
    const anim_list = [_]*animation.WindowAnim{&anim};

    // The engine was never marked active: tick must return immediately without
    // walking the list, so the window geometry stays at its start value.
    try std.testing.expect(!engine.tick(1_100_000_000, &anim_list, &rt));
    try std.testing.expectEqual(@as(usize, 0), engine.active_count);
    try std.testing.expect(animation.RectF.approxEql(anim.current_geo, r0, 0.001));

    // Once marked, the same tick advances the animation.
    engine.markActive();
    try std.testing.expect(engine.tick(1_100_000_000, &anim_list, &rt));
    try std.testing.expectEqual(@as(usize, 1), engine.active_count);
    try std.testing.expect(anim.current_geo.x > r0.x);
}

test "10e. Custom Lua easing samples are memoized across a bulk relayout" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\calls = 0
        \\sand.animations = {
        \\  enabled = true,
        \\  duration_ms = 100,
        \\  easing = function(t) calls = calls + 1 return t * t end,
        \\}
    , "anim_easing_memo");

    // Every window animated by one arrange/tick shares the same timestamp, so
    // repeated samples must come from the cache rather than Lua.
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), rt.evalEasing(0.5), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), rt.evalEasing(0.5), 0.0001);
    try std.testing.expectEqual(@as(u64, 1), rt.easing_cache_hits);
    try std.testing.expectEqual(@as(u64, 1), rt.easing_cache_misses);

    var calls = try rt.evalLua(std.testing.allocator, "return calls");
    defer calls.deinit(std.testing.allocator);
    switch (calls) {
        .ok => |value| switch (value) {
            .number => |n| try std.testing.expectApproxEqAbs(@as(f64, 1.0), n, 0.0001),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }

    // A different sample misses the cache and invokes Lua once more.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0625), rt.evalEasing(0.25), 0.0001);
    try std.testing.expectEqual(@as(u64, 1), rt.easing_cache_hits);
    try std.testing.expectEqual(@as(u64, 2), rt.easing_cache_misses);

    var calls_after = try rt.evalLua(std.testing.allocator, "return calls");
    defer calls_after.deinit(std.testing.allocator);
    switch (calls_after) {
        .ok => |value| switch (value) {
            .number => |n| try std.testing.expectApproxEqAbs(@as(f64, 2.0), n, 0.0001),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }
}

test "11. StyleConfig background & custom_shader parsing and hot reload" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dir_abs = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_abs);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ dir_abs, "init.lua" });
    defer std.testing.allocator.free(file_path);

    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    // Default StyleConfig has dark slate gradient background and null custom_shader.
    switch (rt.config.style.background) {
        .gradient => |g| try std.testing.expectApproxEqAbs(@as(f32, 135.0), g.angle_deg, 0.001),
        .solid => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(?[]const u8, null), rt.config.style.custom_shader);

    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data =
        \\sand.style = {
        \\  background = { "#101020", "#202040", angle = 90 },
        \\  custom_shader = "precision mediump float; uniform sampler2D u_tex; varying vec2 v_tex_uv; void main() { gl_FragColor = texture2D(u_tex, v_tex_uv); }",
        \\}
        ,
    });
    try rt.loadFile(file_path);

    switch (rt.config.style.background) {
        .gradient => |g| {
            try std.testing.expectApproxEqAbs(@as(f32, 90.0), g.angle_deg, 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, 0x20) / 255.0, g.colors[1].r, 0.001);
        },
        .solid => return error.TestUnexpectedResult,
    }
    try std.testing.expect(rt.config.style.custom_shader != null);

    // Invalid custom_shader type during hot reload rolls back safely.
    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data = "sand.style = { background = '#ffffff', custom_shader = 123 }",
    });
    rt.requestReload();
    try std.testing.expect(rt.config.style.custom_shader != null);
    switch (rt.config.style.background) {
        .gradient => {},
        .solid => return error.TestUnexpectedResult,
    }

    // Valid hot reload to solid background and cleared custom_shader.
    try tmp_dir.dir.writeFile(.{
        .sub_path = "init.lua",
        .data = "sand.style = { background = '#181825', custom_shader = nil }",
    });
    rt.requestReload();
    switch (rt.config.style.background) {
        .solid => |col| try std.testing.expectApproxEqAbs(@as(f32, 0x25) / 255.0, col.b, 0.001),
        .gradient => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(?[]const u8, null), rt.config.style.custom_shader);
}

test "12. GLES2 shader sources, OES rewriting, and projection math" {
    for (shaders.all_builtin_sources, 0..) |src, idx| {
        try std.testing.expect(src.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, src, "main()") != null);
        if (idx == 0) {
            try std.testing.expect(std.mem.indexOf(u8, src, "gl_Position") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, src, "gl_FragColor") != null);
        }
    }

    try std.testing.expect(std.mem.indexOf(u8, shaders.rounded_tex_oes_frag, "GL_OES_EGL_image_external") != null);
    try std.testing.expect(std.mem.indexOf(u8, shaders.rounded_tex_oes_frag, "samplerExternalOES") != null);

    const custom_2d =
        \\precision mediump float;
        \\uniform sampler2D u_tex;
        \\varying vec2 v_tex_uv;
        \\void main() { gl_FragColor = texture2D(u_tex, v_tex_uv); }
    ;
    const custom_oes = try shaders.buildCustomOesSource(std.testing.allocator, custom_2d);
    defer std.testing.allocator.free(custom_oes);

    try std.testing.expect(std.mem.indexOf(u8, custom_oes, "#extension GL_OES_EGL_image_external : require") != null);
    try std.testing.expect(std.mem.indexOf(u8, custom_oes, "samplerExternalOES u_tex;") != null);
    try std.testing.expect(std.mem.indexOf(u8, custom_oes, "sampler2D") == null);

    const proj = gles2_mod.buildOrthoProjection(1000.0, 500.0);
    // (0, 0) -> (-1, -1), (1000, 500) -> (1, 1)
    try std.testing.expectApproxEqAbs(@as(f32, 0.002), proj[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.004), proj[4], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), proj[6], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), proj[7], 0.0001);
}

test "12b. Fullscreen occlusion and blur gating helpers" {
    const full = animation.RectF{ .x = 0, .y = 0, .width = 1920, .height = 1080 };

    // An opaque rect covering the whole output allows culling everything below.
    try std.testing.expect(gles2_mod.rectCoversOutput(full, 0, 0, 1920, 1080, 1.0));
    try std.testing.expect(gles2_mod.rectCoversOutput(
        animation.RectF{ .x = -1, .y = -1, .width = 1922, .height = 1082 },
        0,
        0,
        1920,
        1080,
        1.0,
    ));
    // Translucency, partial coverage and thin slivers must not cull.
    try std.testing.expect(!gles2_mod.rectCoversOutput(full, 0, 0, 1920, 1080, 0.99));
    try std.testing.expect(!gles2_mod.rectCoversOutput(full, 0, 0, 1921, 1080, 1.0));
    try std.testing.expect(!gles2_mod.rectCoversOutput(
        animation.RectF{ .x = 0, .y = 0, .width = 0.4, .height = 1080 },
        0,
        0,
        1920,
        1080,
        1.0,
    ));

    // Windows on another output do not trigger the offscreen blur pipeline.
    try std.testing.expect(!gles2_mod.windowIntersectsOutput(
        animation.RectF{ .x = 1930, .y = 0, .width = 400, .height = 400 },
        0,
        0,
        1920,
        1080,
    ));
    try std.testing.expect(gles2_mod.windowIntersectsOutput(
        animation.RectF{ .x = 1900, .y = 0, .width = 400, .height = 400 },
        0,
        0,
        1920,
        1080,
    ));

    const blur = config_mod.BlurConfig{ .enabled = true, .radius = 8.0, .passes = 2 };
    try std.testing.expect(!gles2_mod.needsBackdropBlur(blur, false));
    try std.testing.expect(gles2_mod.needsBackdropBlur(blur, true));
    try std.testing.expect(!gles2_mod.needsBackdropBlur(.{ .enabled = false, .radius = 8.0, .passes = 2 }, true));
    try std.testing.expect(!gles2_mod.needsBackdropBlur(.{ .enabled = true, .radius = 8.0, .passes = 0 }, true));
    try std.testing.expect(!gles2_mod.needsBackdropBlur(.{ .enabled = true, .radius = 0.0, .passes = 2 }, true));
}

// ============================================================================
// Phase 5: wlr-layer-shell usable areas and IPC (sandctl) dispatch
// ============================================================================

test "13a. Layer-shell exclusive_zone shrinks usable_area on every edge" {
    const full = Rect{ .x = 0, .y = 0, .width = 1920, .height = 1080 };

    // A 32px top bar (waybar default).
    try expectRect(layer_mod.applyExclusiveZone(full, .top, 32), .{
        .x = 0,
        .y = 32,
        .width = 1920,
        .height = 1048,
    });

    // Bottom dock.
    try expectRect(layer_mod.applyExclusiveZone(full, .bottom, 40), .{
        .x = 0,
        .y = 0,
        .width = 1920,
        .height = 1040,
    });

    // Left and right panels.
    try expectRect(layer_mod.applyExclusiveZone(full, .left, 100), .{
        .x = 100,
        .y = 0,
        .width = 1820,
        .height = 1080,
    });
    try expectRect(layer_mod.applyExclusiveZone(full, .right, 50), .{
        .x = 0,
        .y = 0,
        .width = 1870,
        .height = 1080,
    });

    // Top bar + bottom dock + left panel accumulate.
    var usable = layer_mod.applyExclusiveZone(full, .top, 32);
    usable = layer_mod.applyExclusiveZone(usable, .bottom, 40);
    usable = layer_mod.applyExclusiveZone(usable, .left, 20);
    try expectRect(usable, .{
        .x = 20,
        .y = 32,
        .width = 1900,
        .height = 1008,
    });

    // Zones larger than the output clamp to zero instead of going negative.
    try expectRect(layer_mod.applyExclusiveZone(full, .top, 5000), .{
        .x = 0,
        .y = 1080,
        .width = 1920,
        .height = 0,
    });
    try expectRect(layer_mod.applyExclusiveZone(full, .left, 5000), .{
        .x = 1920,
        .y = 0,
        .width = 0,
        .height = 1080,
    });

    // Non-positive zones and `.none` are no-ops.
    try expectRect(layer_mod.applyExclusiveZone(full, .top, 0), full);
    try expectRect(layer_mod.applyExclusiveZone(full, .top, -32), full);
    try expectRect(layer_mod.applyExclusiveZone(full, .none, 32), full);
}

test "13b. exclusiveEdgeFor understands anchors and rejects opposite edges" {
    const left: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT);
    const right: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    const top: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP);
    const bottom: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM);

    try std.testing.expectEqual(layer_mod.Edge.top, layer_mod.exclusiveEdgeFor(top, 30));
    try std.testing.expectEqual(layer_mod.Edge.top, layer_mod.exclusiveEdgeFor(top | left | right, 30));
    try std.testing.expectEqual(layer_mod.Edge.bottom, layer_mod.exclusiveEdgeFor(bottom, 30));
    try std.testing.expectEqual(layer_mod.Edge.bottom, layer_mod.exclusiveEdgeFor(bottom | left | right, 30));
    try std.testing.expectEqual(layer_mod.Edge.left, layer_mod.exclusiveEdgeFor(left, 30));
    try std.testing.expectEqual(layer_mod.Edge.left, layer_mod.exclusiveEdgeFor(left | top | bottom, 30));
    try std.testing.expectEqual(layer_mod.Edge.right, layer_mod.exclusiveEdgeFor(right, 30));
    try std.testing.expectEqual(layer_mod.Edge.right, layer_mod.exclusiveEdgeFor(right | top | bottom, 30));

    // Adjacent-only anchors and full spans without a single reserved edge are
    // ambiguous; the protocol reserves nothing in that case.
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(bottom | left, 30));
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(left | top, 30));
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(left | right, 30));
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(top | bottom, 30));
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(0, 30));
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(top, 0));
    try std.testing.expectEqual(layer_mod.Edge.none, layer_mod.exclusiveEdgeFor(top, -1));
}

const MockIpcHost = struct {
    reload_calls: u32 = 0,
    cycle_layout_calls: u32 = 0,
    quit_calls: u32 = 0,
    switch_calls: u32 = 0,
    last_workspace: u32 = 0,
    last_layout: [64]u8 = undefined,
    last_layout_len: usize = 0,
    last_eval: [256]u8 = undefined,
    last_eval_len: usize = 0,
    active_workspace: u32 = 2,
    fullscreen_calls: u32 = 0,
    maximize_calls: u32 = 0,
    xwayland_enabled: bool = true,
    xwayland_running: bool = false,
    xwayland_display: ?[]const u8 = null,
    xwayland_binary: []const u8 = "xwayland-satellite",

    fn host(self: *MockIpcHost) ipc_mod.Host {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ipc_mod.Host.VTable{
        .reload = onReload,
        .hasLayout = onHasLayout,
        .setLayout = onSetLayout,
        .cycleLayout = onCycleLayout,
        .switchWorkspace = onSwitchWorkspace,
        .evalLua = onEval,
        .collectWorkspaces = onCollectWorkspaces,
        .collectWindows = onCollectWindows,
        .collectXwayland = onCollectXwayland,
        .toggleFullscreen = onToggleFullscreen,
        .toggleMaximized = onToggleMaximized,
        .quit = onQuit,
    };

    fn onReload(ctx: *anyopaque) void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        self.reload_calls += 1;
    }

    fn onHasLayout(ctx: *anyopaque, name: []const u8) bool {
        _ = ctx;
        return std.mem.eql(u8, name, "dwindle") or
            std.mem.eql(u8, name, "master") or
            std.mem.eql(u8, name, "monocle");
    }

    fn onSetLayout(ctx: *anyopaque, name: []const u8) void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        const n = @min(self.last_layout.len, name.len);
        @memcpy(self.last_layout[0..n], name[0..n]);
        self.last_layout_len = n;
    }

    fn onCycleLayout(ctx: *anyopaque) void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        self.cycle_layout_calls += 1;
    }

    fn onSwitchWorkspace(ctx: *anyopaque, workspace: u32) bool {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        self.switch_calls += 1;
        self.last_workspace = workspace;
        self.active_workspace = workspace;
        return true;
    }

    fn onEval(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        source: []const u8,
    ) anyerror!engine_mod.EvalResult {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        const n = @min(self.last_eval.len, source.len);
        @memcpy(self.last_eval[0..n], source[0..n]);
        self.last_eval_len = n;

        if (std.mem.eql(u8, source, "return 1 + 2")) {
            return .{ .ok = .{ .number = 3.0 } };
        }
        if (std.mem.eql(u8, source, "return 'hi'")) {
            const text = try gpa.dupe(u8, "hi");
            return .{ .ok = .{ .string = text } };
        }
        if (std.mem.eql(u8, source, "return sand")) {
            const text = try gpa.dupe(u8, "table: 0x1234");
            return .{ .ok = .{ .string = text } };
        }
        if (std.mem.eql(u8, source, "error")) {
            const message = try gpa.dupe(u8, "boom");
            return .{ .err = message };
        }
        return .{ .ok = .nil_value };
    }

    fn onCollectWorkspaces(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(ipc_mod.WorkspaceInfo),
    ) anyerror!void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        var id: u32 = 1;
        while (id <= 9) : (id += 1) {
            try out.append(gpa, .{
                .id = id,
                .active = id == self.active_workspace,
                .layout = if (id == 1) "master" else "dwindle",
                .window_count = if (id == 1) @as(usize, 2) else 0,
            });
        }
    }

    fn onCollectWindows(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(ipc_mod.WindowInfo),
    ) anyerror!void {
        _ = ctx;
        try out.append(gpa, .{
            .id = 7,
            .app_id = "foot",
            .title = "term \"one\"",
            .workspace = 1,
            .floating = false,
            .maximized = false,
            .focused = true,
        });
        try out.append(gpa, .{
            .id = 9,
            .app_id = "mpv",
            .title = "video",
            .workspace = 2,
            .floating = true,
            .maximized = true,
            .focused = false,
        });
    }

    fn onQuit(ctx: *anyopaque) void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        self.quit_calls += 1;
    }

    fn onCollectXwayland(ctx: *anyopaque) ipc_mod.XwaylandInfo {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        return .{
            .enabled = self.xwayland_enabled,
            .running = self.xwayland_running,
            .display = self.xwayland_display,
            .binary = self.xwayland_binary,
        };
    }

    fn onToggleFullscreen(ctx: *anyopaque) void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        self.fullscreen_calls += 1;
    }

    fn onToggleMaximized(ctx: *anyopaque) void {
        const self: *MockIpcHost = @ptrCast(@alignCast(ctx));
        self.maximize_calls += 1;
    }
};

fn dispatchJson(host: *MockIpcHost, line: []const u8) !struct {
    action: ipc_mod.Action,
    out: std.ArrayList(u8),
} {
    var out = std.ArrayList(u8).init(std.testing.allocator);
    const action = ipc_mod.dispatch(host.host(), std.testing.allocator, line, &out);
    return .{ .action = action, .out = out };
}

test "14a. IPC parseLine accepts every documented command and rejects bad input" {
    try std.testing.expectEqual(ipc_mod.Command.reload, try ipc_mod.parseLine("reload"));
    try std.testing.expectEqual(ipc_mod.Command.workspaces, try ipc_mod.parseLine("workspaces\n"));
    try std.testing.expectEqual(ipc_mod.Command.windows, try ipc_mod.parseLine("  windows  "));
    try std.testing.expectEqual(ipc_mod.Command.quit, try ipc_mod.parseLine("quit"));

    const layout = try ipc_mod.parseLine("layout master");
    try std.testing.expectEqualStrings("master", layout.layout);
    const cycle = try ipc_mod.parseLine("layout cycle");
    try std.testing.expectEqualStrings("cycle", cycle.layout);
    const workspace = try ipc_mod.parseLine("workspace 7");
    try std.testing.expectEqual(@as(u32, 7), workspace.workspace);
    const eval_cmd = try ipc_mod.parseLine("eval return 1 + 2");
    try std.testing.expectEqualStrings("return 1 + 2", eval_cmd.eval);

    try std.testing.expectError(error.EmptyCommand, ipc_mod.parseLine("   \n"));
    try std.testing.expectError(error.UnknownCommand, ipc_mod.parseLine("do-things"));
    try std.testing.expectError(error.MissingArgument, ipc_mod.parseLine("layout"));
    try std.testing.expectError(error.MissingArgument, ipc_mod.parseLine("workspace"));
    try std.testing.expectError(error.InvalidWorkspace, ipc_mod.parseLine("workspace 0"));
    try std.testing.expectError(error.InvalidWorkspace, ipc_mod.parseLine("workspace 10"));
    try std.testing.expectError(error.InvalidWorkspace, ipc_mod.parseLine("workspace two"));
    try std.testing.expectError(error.MissingArgument, ipc_mod.parseLine("eval"));
}

test "14b. IPC dispatch: reload/layout/workspace/quit drive the host" {
    var host = MockIpcHost{};

    {
        const result = try dispatchJson(&host, "reload");
        defer result.out.deinit();
        try std.testing.expectEqual(@as(u32, 1), host.reload_calls);
        try std.testing.expectEqual(ipc_mod.Action.none, result.action);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"ok\":true") != null);
    }

    {
        const result = try dispatchJson(&host, "layout master");
        defer result.out.deinit();
        try std.testing.expectEqualStrings("master", host.last_layout[0..host.last_layout_len]);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"layout\":\"master\"") != null);
    }

    {
        const result = try dispatchJson(&host, "layout cycle");
        defer result.out.deinit();
        try std.testing.expectEqual(@as(u32, 1), host.cycle_layout_calls);
        // cycle_layout() must not route through set_layout.
        try std.testing.expectEqualStrings("master", host.last_layout[0..host.last_layout_len]);
    }

    {
        const result = try dispatchJson(&host, "layout nope");
        defer result.out.deinit();
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "unknown layout: nope") != null);
    }

    {
        const result = try dispatchJson(&host, "workspace 5");
        defer result.out.deinit();
        try std.testing.expectEqual(@as(u32, 1), host.switch_calls);
        try std.testing.expectEqual(@as(u32, 5), host.last_workspace);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"workspace\":5") != null);
    }

    {
        const result = try dispatchJson(&host, "workspace 12");
        defer result.out.deinit();
        try std.testing.expectEqual(@as(u32, 1), host.switch_calls);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"ok\":false") != null);
    }

    {
        const result = try dispatchJson(&host, "quit");
        defer result.out.deinit();
        try std.testing.expectEqual(ipc_mod.Action.quit, result.action);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"command\":\"quit\"") != null);
        // The transport sends the response before invoking quit; dispatch in
        // isolation must not terminate anything itself.
        try std.testing.expectEqual(@as(u32, 0), host.quit_calls);
    }

    {
        var result = try dispatchJson(&host, "workspaces");
        defer result.out.deinit();
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            result.out.items,
            .{},
        );
        defer parsed.deinit();
        const workspaces = parsed.value.object.get("workspaces").?.array;
        try std.testing.expectEqual(@as(usize, 9), workspaces.items.len);
        try std.testing.expectEqual(@as(i64, 5), parsed.value.object.get("active").?.integer);
    }
}

test "14c. IPC workspaces/windows JSON has the waybar-friendly schema" {
    var host = MockIpcHost{};

    var ws_result = try dispatchJson(&host, "workspaces");
    defer ws_result.out.deinit();

    const parsed_ws = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        ws_result.out.items,
        .{},
    );
    defer parsed_ws.deinit();

    try std.testing.expect(parsed_ws.value.object.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 2), parsed_ws.value.object.get("active").?.integer);
    const workspaces = parsed_ws.value.object.get("workspaces").?.array;
    try std.testing.expectEqual(@as(usize, 9), workspaces.items.len);
    const first = workspaces.items[0].object;
    try std.testing.expectEqual(@as(i64, 1), first.get("id").?.integer);
    try std.testing.expect(!first.get("active").?.bool);
    try std.testing.expectEqualStrings("master", first.get("layout").?.string);
    try std.testing.expectEqual(@as(i64, 2), first.get("window_count").?.integer);
    try std.testing.expect(workspaces.items[1].object.get("active").?.bool);

    var win_result = try dispatchJson(&host, "windows");
    defer win_result.out.deinit();

    const parsed_win = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        win_result.out.items,
        .{},
    );
    defer parsed_win.deinit();

    const windows = parsed_win.value.object.get("windows").?.array;
    try std.testing.expectEqual(@as(usize, 2), windows.items.len);
    const foot = windows.items[0].object;
    try std.testing.expectEqual(@as(i64, 7), foot.get("id").?.integer);
    try std.testing.expectEqualStrings("foot", foot.get("app_id").?.string);
    try std.testing.expectEqualStrings("term \"one\"", foot.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 1), foot.get("workspace").?.integer);
    try std.testing.expect(!foot.get("floating").?.bool);
    try std.testing.expect(!foot.get("maximized").?.bool);
    try std.testing.expect(foot.get("focused").?.bool);
    const mpv = windows.items[1].object;
    try std.testing.expect(mpv.get("floating").?.bool);
    try std.testing.expect(mpv.get("maximized").?.bool);
    try std.testing.expect(!mpv.get("focused").?.bool);
}

test "14d. IPC eval returns JSON values and errors" {
    var host = MockIpcHost{};

    {
        const result = try dispatchJson(&host, "eval return 1 + 2");
        defer result.out.deinit();
        try std.testing.expectEqualStrings("return 1 + 2", host.last_eval[0..host.last_eval_len]);
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            result.out.items,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("result").?.integer);
    }

    {
        const result = try dispatchJson(&host, "eval return 'hi'");
        defer result.out.deinit();
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            result.out.items,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectEqualStrings("hi", parsed.value.object.get("result").?.string);
    }

    {
        const result = try dispatchJson(&host, "eval return sand");
        defer result.out.deinit();
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            result.out.items,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectEqualStrings("table: 0x1234", parsed.value.object.get("result").?.string);
    }

    {
        const result = try dispatchJson(&host, "eval error");
        defer result.out.deinit();
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "boom") != null);
    }

    {
        const result = try dispatchJson(&host, "eval return nil");
        defer result.out.deinit();
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"result\":null") != null);
    }
}

test "14e. IPC socket path uses the documented name in the runtime dir" {
    const path = try ipc_mod.socketPath(std.testing.allocator, "/run/user/1000", "wayland-0");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/run/user/1000/sandwm-wayland-0.sock", path);
}

test "15. LuaJIT evalLua evaluates expressions, side effects, and errors" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString("sand.style = { gaps_in = 4 }", "phase5_eval");

    var sum = try rt.evalLua(std.testing.allocator, "return 1 + 2");
    defer sum.deinit(std.testing.allocator);
    switch (sum) {
        .ok => |value| switch (value) {
            .number => |n| try std.testing.expectApproxEqAbs(@as(f64, 3.0), n, 0.0001),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }

    var text = try rt.evalLua(std.testing.allocator, "return 'sandwm'");
    defer text.deinit(std.testing.allocator);
    switch (text) {
        .ok => |value| switch (value) {
            .string => |s| try std.testing.expectEqualStrings("sandwm", s),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }

    var boolean = try rt.evalLua(std.testing.allocator, "return true");
    defer boolean.deinit(std.testing.allocator);
    switch (boolean) {
        .ok => |value| switch (value) {
            .boolean => |b| try std.testing.expect(b),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }

    // Tables/functions go through Lua's tostring() and are returned as JSON
    // strings by the IPC layer.
    var table = try rt.evalLua(std.testing.allocator, "return { 1, 2, 3 }");
    defer table.deinit(std.testing.allocator);
    switch (table) {
        .ok => |value| switch (value) {
            .string => |s| try std.testing.expect(std.mem.startsWith(u8, s, "table:")),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }

    // Side effects reach the compositor through the normal HostApi.
    var side_effect = try rt.evalLua(std.testing.allocator, "sand.workspace(4)");
    defer side_effect.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), host.workspace_call_count);
    try std.testing.expectEqual(@as(u32, 4), host.workspace_calls[0]);

    // Lua errors come back as EvalResult.err instead of aborting evaluation.
    var failure = try rt.evalLua(std.testing.allocator, "error('kaboom')");
    defer failure.deinit(std.testing.allocator);
    switch (failure) {
        .err => |message| try std.testing.expect(std.mem.indexOf(u8, message, "kaboom") != null),
        .ok => return error.TestUnexpectedResult,
    }

    // The VM stays usable after an error.
    var recovery = try rt.evalLua(std.testing.allocator, "return 2 * 21");
    defer recovery.deinit(std.testing.allocator);
    switch (recovery) {
        .ok => |value| switch (value) {
            .number => |n| try std.testing.expectApproxEqAbs(@as(f64, 42.0), n, 0.0001),
            else => return error.TestUnexpectedResult,
        },
        .err => return error.TestUnexpectedResult,
    }
}

test "16a. ProtocolManager defaults and uninitialized deinit are safe" {
    var pm = protocols_mod.ProtocolManager{};
    try std.testing.expect(!pm.initialized);
    try std.testing.expect(!pm.isLocked());
    try std.testing.expect(!pm.isPointerLocked());
    try std.testing.expect(!pm.isShortcutsInhibited());
    try std.testing.expect(pm.lockHitTest(10.0, 20.0) == null);
    try std.testing.expectEqual(@as(usize, 0), pm.lockSurfaces().len);
    pm.notifyIdleActivity();
    pm.onWorkspaceSwitched(2);
    pm.deinit();
    try std.testing.expect(!pm.initialized);
}

test "16b. Phase 6 Wayland protocol globals bind cleanly to wl_display" {
    const display = c.wl_display_create() orelse return error.TestUnexpectedResult;
    defer c.wl_display_destroy(display);

    const layout = c.wlr_output_layout_create(display) orelse return error.TestUnexpectedResult;
    try std.testing.expect(c.wlr_xdg_output_manager_v1_create(display, layout) != null);
    try std.testing.expect(c.wlr_viewporter_create(display) != null);
    try std.testing.expect(c.wlr_fractional_scale_manager_v1_create(display, 1) != null);
    try std.testing.expect(c.wlr_single_pixel_buffer_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_alpha_modifier_v1_create(display) != null);
    try std.testing.expect(c.wlr_fixes_create(display, 1) != null);
    try std.testing.expect(c.wlr_xdg_decoration_manager_v1_create(display) != null);

    try std.testing.expect(c.wlr_cursor_shape_manager_v1_create(display, 2) != null);
    const pointer_name = c.wlr_cursor_shape_v1_name(c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_POINTER);
    try std.testing.expectEqualStrings("pointer", std.mem.span(pointer_name));

    try std.testing.expect(c.wlr_output_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_output_power_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_gamma_control_manager_v1_create(display) != null);

    try std.testing.expect(c.wlr_foreign_toplevel_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_ext_foreign_toplevel_list_v1_create(display, 1) != null);

    const ws_mgr = c.wlr_ext_workspace_manager_v1_create(display, 1) orelse return error.TestUnexpectedResult;
    const ws_group = c.wlr_ext_workspace_group_handle_v1_create(ws_mgr, 0) orelse return error.TestUnexpectedResult;
    const ws_1 = c.wlr_ext_workspace_handle_v1_create(
        ws_mgr,
        "1",
        c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE,
    ) orelse return error.TestUnexpectedResult;
    c.wlr_ext_workspace_handle_v1_set_group(ws_1, ws_group);
    c.wlr_ext_workspace_handle_v1_set_active(ws_1, true);
    try std.testing.expect((ws_1.*.state & c.EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE) != 0);

    try std.testing.expect(c.wlr_xdg_activation_v1_create(display) != null);
    try std.testing.expect(c.wlr_screencopy_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_ext_image_copy_capture_manager_v1_create(display, 1) != null);
    try std.testing.expect(c.wlr_ext_output_image_capture_source_manager_v1_create(display, 1) != null);
    try std.testing.expect(c.wlr_ext_foreign_toplevel_image_capture_source_manager_v1_create(display, 1) != null);
    try std.testing.expect(c.wlr_export_dmabuf_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_session_lock_manager_v1_create(display) != null);

    try std.testing.expect(c.wlr_primary_selection_v1_device_manager_create(display) != null);
    try std.testing.expect(c.wlr_data_control_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_ext_data_control_manager_v1_create(display, 1) != null);
    try std.testing.expect(c.wlr_idle_notifier_v1_create(display) != null);
    try std.testing.expect(c.wlr_idle_inhibit_v1_create(display) != null);
    try std.testing.expect(c.wlr_relative_pointer_manager_v1_create(display) != null);
    try std.testing.expect(c.wlr_pointer_constraints_v1_create(display) != null);
    try std.testing.expect(c.wlr_pointer_gestures_v1_create(display) != null);
    try std.testing.expect(c.wlr_keyboard_shortcuts_inhibit_v1_create(display) != null);
}

// ============================================================================
// Phase 7: Xwayland integration, auto floating, fullscreen, spawn_once/setenv
// ============================================================================

test "17a. sand.xwayland boolean shorthand and table form" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString("sand.xwayland = true", "xwayland_bool");
    try std.testing.expect(rt.config.xwayland.enabled);
    try std.testing.expectEqualStrings(
        config_mod.DEFAULT_XWAYLAND_BINARY,
        rt.config.xwayland.binary,
    );
    try std.testing.expect(rt.config.xwayland.display == null);

    try rt.loadString(
        \\sand.xwayland = {
        \\  enabled = true,
        \\  binary = "/usr/local/bin/xwayland-satellite",
        \\  display = ":7",
        \\}
    , "xwayland_table");
    try std.testing.expect(rt.config.xwayland.enabled);
    try std.testing.expectEqualStrings(
        "/usr/local/bin/xwayland-satellite",
        rt.config.xwayland.binary,
    );
    try std.testing.expectEqualStrings(":7", rt.config.xwayland.display.?);

    // Invalid displays are rejected and the previous configuration is kept.
    try std.testing.expectError(
        error.ConfigLoadFailed,
        rt.loadString("sand.xwayland = { display = 'nope' }", "xwayland_bad"),
    );
    try std.testing.expect(rt.config.xwayland.enabled);
    try std.testing.expectEqualStrings(":7", rt.config.xwayland.display.?);

    try rt.loadString("sand.xwayland = false", "xwayland_off");
    try std.testing.expect(!rt.config.xwayland.enabled);
}

test "17b. X11 display parsing, free display selection and missing binary fallback" {
    try std.testing.expectEqual(@as(?u8, 0), xwayland_mod.parseDisplayNumber(":0"));
    try std.testing.expectEqual(@as(?u8, 12), xwayland_mod.parseDisplayNumber(" :12 "));
    try std.testing.expectEqual(@as(?u8, null), xwayland_mod.parseDisplayNumber("0"));
    try std.testing.expectEqual(@as(?u8, null), xwayland_mod.parseDisplayNumber(":"));
    try std.testing.expectEqual(@as(?u8, null), xwayland_mod.parseDisplayNumber(":abc"));
    try std.testing.expectEqual(@as(?u8, null), xwayland_mod.parseDisplayNumber(":64"));

    try std.testing.expectEqual(@as(?u8, 2), xwayland_mod.selectFreeDisplay(&.{ 0, 1, 3 }, 0));
    try std.testing.expectEqual(@as(?u8, 5), xwayland_mod.selectFreeDisplay(&.{ 0, 1, 2 }, 5));

    var all_in_use: [xwayland_mod.MAX_DISPLAYS]u8 = undefined;
    for (&all_in_use, 0..) |*item, i| item.* = @intCast(i);
    try std.testing.expectEqual(
        @as(?u8, null),
        xwayland_mod.selectFreeDisplay(&all_in_use, 0),
    );

    // Missing binaries must degrade to `running = false`, never crash.
    var manager = xwayland_mod.XwaylandManager.init(std.testing.allocator);
    defer manager.deinit();
    try std.testing.expect(!manager.start(null, "/nonexistent/sandwm-xwayland-test-binary"));
    try std.testing.expect(!manager.isRunning());
    try std.testing.expect(manager.display() == null);
}

test "17c. Modal/fixed-size auto floating predicate and centered placement" {
    try std.testing.expect(toplevel_mod.shouldAutoFloat(true, 0, 0, 0, 0));
    try std.testing.expect(toplevel_mod.shouldAutoFloat(false, 320, 320, 200, 200));
    try std.testing.expect(!toplevel_mod.shouldAutoFloat(false, 0, 0, 0, 0));
    try std.testing.expect(!toplevel_mod.shouldAutoFloat(false, 320, 0, 200, 200));
    try std.testing.expect(!toplevel_mod.shouldAutoFloat(false, 320, 320, 200, 0));
    try std.testing.expect(!toplevel_mod.shouldAutoFloat(false, 0, 320, 0, 200));

    const area = Rect{ .x = 0, .y = 0, .width = 1000, .height = 800 };
    try expectRect(toplevel_mod.centeredRect(area, 300, 200), .{
        .x = 350,
        .y = 300,
        .width = 300,
        .height = 200,
    });
    try expectRect(toplevel_mod.centeredRect(area, 1200, 900), .{
        .x = 0,
        .y = 0,
        .width = 1000,
        .height = 800,
    });
}

test "17d. sand.spawn_once only launches once across hot reloads" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString("sand.spawn_once('waybar')", "spawn_once_first");
    try std.testing.expectEqual(@as(u32, 1), host.spawn_once_calls);

    // A hot reload creates a fresh Lua state and re-runs init.lua; the
    // command registry lives on the compositor and suppresses duplicates.
    try rt.loadString("sand.spawn_once('waybar')", "spawn_once_second");
    try std.testing.expectEqual(@as(u32, 1), host.spawn_once_calls);

    try rt.loadString("sand.spawn_once('swaybg')", "spawn_once_third");
    try std.testing.expectEqual(@as(u32, 2), host.spawn_once_calls);
}

test "17e. sand.setenv sets and unsets environment variables" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString("sand.setenv('SANDWM_TEST_ENV', 'hello')", "setenv_set");
    try std.testing.expectEqual(@as(u32, 1), host.setenv_calls);
    try std.testing.expectEqualStrings("SANDWM_TEST_ENV", host.last_setenv_key[0..host.last_setenv_key_len]);
    try std.testing.expect(host.setenv_has_value);
    try std.testing.expectEqualStrings("hello", host.last_setenv_value[0..host.last_setenv_value_len]);

    try rt.loadString("sand.setenv('SANDWM_TEST_ENV', nil)", "setenv_unset");
    try std.testing.expectEqual(@as(u32, 2), host.setenv_calls);
    try std.testing.expect(!host.setenv_has_value);
}

test "17f. IPC xwayland/fullscreen/maximize parse and dispatch" {
    try std.testing.expectEqual(ipc_mod.Command.xwayland, try ipc_mod.parseLine("xwayland"));
    try std.testing.expectEqual(ipc_mod.Command.fullscreen, try ipc_mod.parseLine(" fullscreen \n"));
    try std.testing.expectEqual(ipc_mod.Command.maximize, try ipc_mod.parseLine(" maximize \n"));

    var host = MockIpcHost{};

    {
        const result = try dispatchJson(&host, "xwayland");
        defer result.out.deinit();
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            result.out.items,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
        try std.testing.expect(parsed.value.object.get("enabled").?.bool);
        try std.testing.expect(!parsed.value.object.get("running").?.bool);
        try std.testing.expectEqual(std.json.Value.null, parsed.value.object.get("display").?);
        try std.testing.expectEqualStrings(
            "xwayland-satellite",
            parsed.value.object.get("binary").?.string,
        );
    }

    host.xwayland_running = true;
    host.xwayland_display = ":3";
    {
        const result = try dispatchJson(&host, "xwayland");
        defer result.out.deinit();
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            result.out.items,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("running").?.bool);
        try std.testing.expectEqualStrings(":3", parsed.value.object.get("display").?.string);
    }

    {
        const result = try dispatchJson(&host, "fullscreen");
        defer result.out.deinit();
        try std.testing.expectEqual(@as(u32, 1), host.fullscreen_calls);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"command\":\"fullscreen\"") != null);
    }

    {
        const result = try dispatchJson(&host, "maximize");
        defer result.out.deinit();
        try std.testing.expectEqual(@as(u32, 1), host.maximize_calls);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.out.items, "\"command\":\"maximize\"") != null);
    }
}

test "17g. Lua toggle_fullscreen, toggle_maximized, and window helpers" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString("sand.toggle_fullscreen()", "toggle_fs");
    try std.testing.expectEqual(@as(u32, 1), host.toggle_fullscreen_calls);

    try rt.loadString("sand.toggle_maximized()", "toggle_max");
    try std.testing.expectEqual(@as(u32, 1), host.toggle_maximized_calls);
    try std.testing.expect(host.win_maximized);

    try rt.loadString(
        \\sand.on("window_open", function(win)
        \\  win:set_floating(true)
        \\  win:set_maximized(false)
        \\  win:toggle_maximized()
        \\  assert(win.maximized == true)
        \\  win:set_fullscreen(true)
        \\end)
    , "window_helpers");
    rt.fireHook(.window_open, host.win_id);
    try std.testing.expect(host.win_floating);
    try std.testing.expect(host.win_maximized);
    try std.testing.expect(host.win_fullscreen);
}

test "18a. focus_follows_mouse boolean/nil parsing and sand.setup support" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    const win = runtime_mod.FocusWindowInfo{
        .app_id = "foot",
        .title = "shell",
        .floating = false,
        .fullscreen = false,
    };

    // Default config disables focus-follows-mouse.
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.disabled, rt.config.focus_follows_mouse);
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 1, win));

    try rt.loadString("sand.focus_follows_mouse = true", "ffm_true");
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.always, rt.config.focus_follows_mouse);
    try std.testing.expect(rt.shouldFocusFollowMouse("dwindle", 1, win));
    try std.testing.expect(rt.shouldFocusFollowMouse("master", 2, win));

    try rt.loadString("sand.focus_follows_mouse = false", "ffm_false");
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.disabled, rt.config.focus_follows_mouse);
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 1, win));

    try rt.loadString("sand.focus_follows_mouse = true\nsand.focus_follows_mouse = nil", "ffm_nil");
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.disabled, rt.config.focus_follows_mouse);
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 1, win));

    try rt.loadString("sand.setup({ focus_follows_mouse = true })", "ffm_setup_true");
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.always, rt.config.focus_follows_mouse);
    try std.testing.expect(rt.shouldFocusFollowMouse("master", 1, win));

    try rt.loadString("sand.setup({ focus_follows_mouse = false })", "ffm_setup_false");
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.disabled, rt.config.focus_follows_mouse);
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 1, win));

    // Invalid types are rejected and roll back cleanly.
    try std.testing.expectError(error.ConfigLoadFailed, rt.loadString("sand.focus_follows_mouse = 'invalid'", "ffm_invalid"));
    try std.testing.expectEqual(config_mod.FocusFollowsMouse.disabled, rt.config.focus_follows_mouse);
}

test "18b. focus_follows_mouse Lua function filters by layout" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.focus_follows_mouse = function(ctx)
        \\  return ctx.layout == "dwindle"
        \\end
    , "ffm_layout_fn");

    const win = runtime_mod.FocusWindowInfo{
        .app_id = "foot",
        .title = "term",
        .floating = false,
        .fullscreen = false,
    };

    try std.testing.expect(rt.shouldFocusFollowMouse("dwindle", 1, win));
    try std.testing.expect(!rt.shouldFocusFollowMouse("master", 1, win));
    try std.testing.expect(!rt.shouldFocusFollowMouse("monocle", 1, win));
}

test "18c. focus_follows_mouse Lua function receives workspace and window metadata" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.setup({
        \\  focus_follows_mouse = function(ctx)
        \\    if ctx.workspace == 9 then return false end
        \\    if ctx.window.floating or ctx.window.fullscreen then return false end
        \\    return ctx.window.app_id == "foot" and ctx.window.title == "editor"
        \\  end,
        \\})
    , "ffm_ctx_fields");

    const matching = runtime_mod.FocusWindowInfo{
        .app_id = "foot",
        .title = "editor",
        .floating = false,
        .fullscreen = false,
    };
    try std.testing.expect(rt.shouldFocusFollowMouse("master", 1, matching));
    try std.testing.expect(!rt.shouldFocusFollowMouse("master", 9, matching));

    const wrong_app = runtime_mod.FocusWindowInfo{
        .app_id = "firefox",
        .title = "editor",
        .floating = false,
        .fullscreen = false,
    };
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 2, wrong_app));

    const floating_win = runtime_mod.FocusWindowInfo{
        .app_id = "foot",
        .title = "editor",
        .floating = true,
        .fullscreen = false,
    };
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 2, floating_win));

    const fullscreen_win = runtime_mod.FocusWindowInfo{
        .app_id = "foot",
        .title = "editor",
        .floating = false,
        .fullscreen = true,
    };
    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 2, fullscreen_win));
}

test "18d. focus_follows_mouse Lua error logs and safely returns false" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString(
        \\sand.focus_follows_mouse = function(ctx)
        \\  error("policy exploded")
        \\end
    , "ffm_err");

    const win = runtime_mod.FocusWindowInfo{
        .app_id = "foot",
        .title = "term",
    };

    try std.testing.expect(!rt.shouldFocusFollowMouse("dwindle", 1, win));
    try std.testing.expect(host.last_error_log_len > 0);
}

test "18e. examples/init.lua focus_follows_mouse enables on dwindle and disables on master" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile("examples/init.lua");

    const win = runtime_mod.FocusWindowInfo{
        .app_id = "odango",
        .title = "shell",
        .floating = false,
        .fullscreen = false,
    };

    try std.testing.expect(rt.shouldFocusFollowMouse("dwindle", 1, win));
    try std.testing.expect(!rt.shouldFocusFollowMouse("master", 1, win));
}

test "18f. sand.get_layout() and sand.get_workspace() read live host state" {
    var host = MockHost{
        .active_layout = "master",
        .active_workspace = 4,
    };
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadString("-- empty", "getters");

    const layout_res = try rt.evalLua(std.testing.allocator, "return sand.get_layout()");
    defer layout_res.deinit(std.testing.allocator);
    switch (layout_res) {
        .ok => |val| try std.testing.expectEqualStrings("master", val.string),
        .err => |msg| std.debug.panic("unexpected eval error: {s}", .{msg}),
    }

    const ws_res = try rt.evalLua(std.testing.allocator, "return sand.get_workspace()");
    defer ws_res.deinit(std.testing.allocator);
    switch (ws_res) {
        .ok => |val| try std.testing.expectApproxEqAbs(@as(f64, 4.0), val.number, 0.0001),
        .err => |msg| std.debug.panic("unexpected eval error: {s}", .{msg}),
    }

    host.active_layout = "dwindle";
    host.active_workspace = 7;

    const layout_res2 = try rt.evalLua(std.testing.allocator, "return sand.get_layout()");
    defer layout_res2.deinit(std.testing.allocator);
    switch (layout_res2) {
        .ok => |val| try std.testing.expectEqualStrings("dwindle", val.string),
        .err => |msg| std.debug.panic("unexpected eval error: {s}", .{msg}),
    }

    const ws_res2 = try rt.evalLua(std.testing.allocator, "return sand.get_workspace()");
    defer ws_res2.deinit(std.testing.allocator);
    switch (ws_res2) {
        .ok => |val| try std.testing.expectApproxEqAbs(@as(f64, 7.0), val.number, 0.0001),
        .err => |msg| std.debug.panic("unexpected eval error: {s}", .{msg}),
    }
}

// ============================================================================
// Decoration API, named shaders, bitmap font, and Aero7 theme
// ============================================================================

test "19a. sand.register_shader, sand.decoration parsing, and examples/aero7.lua" {
    var host = MockHost{};
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    // Default and examples/init.lua keep decoration disabled.
    try std.testing.expect(!rt.config.decoration.enabled);
    try rt.loadFile("examples/init.lua");
    try std.testing.expect(!rt.config.decoration.enabled);

    // Fixed insets & register_shader & sand.setup support.
    try rt.loadString(
        \\sand.register_shader("glow", "precision mediump float; void main() { gl_FragColor = vec4(1.0); }")
        \\sand.setup({
        \\  decoration = {
        \\    enabled = true,
        \\    insets = { top = 24, right = 4, bottom = 4, left = 4 },
        \\    draw = function(win, ui)
        \\      ui:shader("glow", 0, 0, ui.w, ui.h, { radius = 6, params = { 1, 2, 3, 4 } })
        \\    end,
        \\  },
        \\})
    , "deco_fixed");
    try std.testing.expect(rt.config.decoration.enabled);
    try std.testing.expect(rt.config.findShader("glow") != null);
    try std.testing.expectEqual(
        config_mod.Insets{ .top = 24, .right = 4, .bottom = 4, .left = 4 },
        rt.config.decoration.insets.fixed,
    );

    // Invalid shader name rolls back cleanly.
    try std.testing.expectError(
        error.ConfigLoadFailed,
        rt.loadString("sand.register_shader('', 'void main(){}')", "bad_shader"),
    );
    try std.testing.expect(rt.config.findShader("glow") != null);

    // Load examples/aero7.lua and verify its configuration and Aero shaders.
    try rt.loadFile("examples/aero7.lua");
    try std.testing.expect(rt.config.decoration.enabled);
    try std.testing.expect(rt.config.findShader("aero_glass") != null);
    try std.testing.expect(rt.config.findShader("aero_button") != null);
    try std.testing.expect(rt.config.findShader("aero_glyph") != null);
    try std.testing.expectEqualStrings("dwindle", rt.config.layout.default_layout);
    try std.testing.expect(rt.shouldFocusFollowMouse("dwindle", 1, .{}));
    try std.testing.expect(!rt.shouldFocusFollowMouse("master", 1, .{}));
}

test "19b. decoration insets evaluation: normal vs fullscreen vs maximized vs error fallback" {
    var host = MockHost{ .active_layout = "stage" };
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile("examples/aero7.lua");

    var state = decoration_mod.DecorationState{};
    defer state.deinit(std.testing.allocator, rt.engine, rt.config_gen);

    const normal_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, false);
    try std.testing.expectEqual(
        config_mod.Insets{ .top = 28, .right = 6, .bottom = 6, .left = 6 },
        normal_insets,
    );

    // Maximized keeps the titlebar (top > 0) while snapping side/bottom frames to 0.
    host.win_maximized = true;
    const max_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, true);
    try std.testing.expect(max_insets.top > 0);
    try std.testing.expectEqual(
        config_mod.Insets{ .top = 28, .right = 0, .bottom = 0, .left = 0 },
        max_insets,
    );
    host.win_maximized = false;

    // Fullscreen disables decoration insets automatically.
    const fs_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, true, false);
    try std.testing.expectEqual(config_mod.Insets{}, fs_insets);

    // Lua errors in insets() log an error and fall back safely to zero insets.
    try rt.loadString(
        \\sand.decoration = {
        \\  enabled = true,
        \\  insets = function(win) error("insets boom") end,
        \\}
    , "insets_err");
    host.last_error_log_len = 0;
    const err_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, false);
    try std.testing.expectEqual(config_mod.Insets{}, err_insets);
    try std.testing.expect(host.last_error_log_len > 0);
}

test "19e. aero7 insets follow layout and maximized state keeps titlebar" {
    var host = MockHost{ .active_layout = "dwindle" };
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile("examples/aero7.lua");

    var state = decoration_mod.DecorationState{};
    defer state.deinit(std.testing.allocator, rt.engine, rt.config_gen);

    // Hyprland-style: dwindle keeps only the GLES2 border, no titlebar.
    const dwindle_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, false);
    try std.testing.expectEqual(config_mod.Insets{}, dwindle_insets);

    // Maximizing even from dwindle keeps the Aero titlebar (insets.top > 0).
    host.win_maximized = true;
    const dwindle_max_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, true);
    try std.testing.expect(dwindle_max_insets.top > 0);
    host.win_maximized = false;

    // Stage Manager and free floating both show the Aero Glass titlebar.
    host.active_layout = "stage";
    state.invalidate();
    const stage_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, false);
    try std.testing.expectEqual(
        config_mod.Insets{ .top = 28, .right = 6, .bottom = 6, .left = 6 },
        stage_insets,
    );

    host.active_layout = "floating";
    state.invalidate();
    const floating_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, false, false, false);
    try std.testing.expectEqual(
        config_mod.Insets{ .top = 28, .right = 6, .bottom = 6, .left = 6 },
        floating_insets,
    );

    // The draw callback suppresses the titlebar and caption-button hit regions
    // in dwindle (unmaximized) so the whole client surface stays clickable.
    host.active_layout = "dwindle";
    state.invalidate();
    rt.updateDecorationState(
        &state,
        std.testing.allocator,
        host.win_id,
        "Terminal",
        true,
        false,
        false,
        false,
        800,
        600,
    );
    try std.testing.expectEqual(@as(usize, 0), state.hits.items.len);
    for (state.cmds.items) |cmd| switch (cmd) {
        .text => return error.TestUnexpectedResult,
        else => {},
    };

    // ... and restores them for the Aero-framed layouts.
    host.active_layout = "stage";
    state.invalidate();
    rt.updateDecorationState(
        &state,
        std.testing.allocator,
        host.win_id,
        "Terminal",
        true,
        false,
        false,
        false,
        800,
        600,
    );
    try std.testing.expect(state.hits.items.len >= 4);

    // Fullscreen always disables the frame, regardless of layout or maximized state.
    host.win_maximized = true;
    const fs_insets = rt.updateDecorationInsets(&state, host.win_id, "shell", true, true, true, true);
    try std.testing.expectEqual(config_mod.Insets{}, fs_insets);
    host.win_maximized = false;

    // Mode keybindings: Alt+Shift+S = stage, Alt+Shift+F = floating.
    const alt_shift: u32 =
        @as(u32, @intCast(c.WLR_MODIFIER_ALT)) | @as(u32, @intCast(c.WLR_MODIFIER_SHIFT));
    var found_stage = false;
    var found_floating = false;
    for (rt.config.keybinds.items) |kb| {
        if (kb.mods != alt_shift) continue;
        if (kb.keysym == @as(c.xkb_keysym_t, @intCast(c.XKB_KEY_s))) found_stage = true;
        if (kb.keysym == @as(c.xkb_keysym_t, @intCast(c.XKB_KEY_f))) found_floating = true;
    }
    try std.testing.expect(found_stage);
    try std.testing.expect(found_floating);

    // Mouse-follows-focus is a dwindle-only behavior in the Aero theme.
    try std.testing.expect(rt.shouldFocusFollowMouse("dwindle", 1, .{}));
    try std.testing.expect(!rt.shouldFocusFollowMouse("stage", 1, .{}));
    try std.testing.expect(!rt.shouldFocusFollowMouse("floating", 1, .{}));
}

test "19c. decoration draw() DrawCmd/HitRegion, cache hit, hover diff, on_click, and error safety" {
    var host = MockHost{
        .win_id = 42,
        .win_app_id = "odango",
        .win_title = "Terminal",
        .win_focused = true,
        .win_floating = false,
        .win_fullscreen = false,
        .win_maximized = false,
        .win_workspace = 2,
        .active_layout = "stage",
    };
    var rt = try ConfigRuntime.init(std.testing.allocator, host.hostApi(), LuaJitEngine.create);
    defer rt.deinit();

    try rt.loadFile("examples/aero7.lua");

    var state = decoration_mod.DecorationState{};
    defer state.deinit(std.testing.allocator, rt.engine, rt.config_gen);

    // First evaluation populates cmds & hits.
    rt.updateDecorationState(&state, std.testing.allocator, host.win_id, "Terminal", true, false, false, false, 800, 600);
    try std.testing.expectEqual(@as(u64, 1), state.eval_count);
    try std.testing.expect(state.cmds.items.len > 5);
    try std.testing.expect(state.hits.items.len >= 4);
    try std.testing.expect(state.hasBlurCmd() != null);

    var saw_glass_shader = false;
    var saw_button_shader = false;
    var saw_glyph_shader = false;
    var saw_text = false;
    var saw_line = false;
    for (state.cmds.items) |cmd| {
        switch (cmd) {
            .shader => |s| {
                if (std.mem.eql(u8, s.name, "aero_glass")) saw_glass_shader = true;
                if (std.mem.eql(u8, s.name, "aero_button")) saw_button_shader = true;
                if (std.mem.eql(u8, s.name, "aero_glyph")) saw_glyph_shader = true;
            },
            .text => |t| if (std.mem.eql(u8, t.text, "Terminal")) {
                saw_text = true;
                try std.testing.expect(t.shadow);
            },
            .line => saw_line = true,
            else => {},
        }
    }
    try std.testing.expect(saw_glass_shader and saw_button_shader and saw_glyph_shader and saw_text and saw_line);

    // Repeated frame with identical cache key MUST NOT call Lua again.
    rt.updateDecorationState(&state, std.testing.allocator, host.win_id, "Terminal", true, false, false, false, 800, 600);
    try std.testing.expectEqual(@as(u64, 1), state.eval_count);

    // Reverse-order hit testing: close button wins over overlapping titlebar.
    const close_hit_x: f32 = 800.0 - 6.0 - 24.0;
    const max_hit_x: f32 = 800.0 - 6.0 - 49.0 - 1.0 - 13.0;
    const min_hit_x: f32 = 800.0 - 6.0 - 49.0 - 1.0 - 27.0 - 1.0 - 14.0;

    const close_hit = state.hitTest(close_hit_x, 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("btn_close", close_hit.id);
    const title_hit = state.hitTest(40.0, 12.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("titlebar", title_hit.id);
    try std.testing.expect(title_hit.drag);
    try std.testing.expect(title_hit.on_double_click != null);

    // Hover state change invalidates cache and changes draw commands.
    const cmd_count_unhovered = state.cmds.items.len;
    try std.testing.expect(state.setHovered(std.testing.allocator, "btn_close"));
    rt.updateDecorationState(&state, std.testing.allocator, host.win_id, "Terminal", true, false, false, false, 800, 600);
    try std.testing.expectEqual(@as(u64, 2), state.eval_count);
    // Hovering btn_close adds the outer red glow rect in aero7.lua.
    try std.testing.expect(state.cmds.items.len > cmd_count_unhovered);

    // Trigger on_click for float toggle, maximize toggle, titlebar double-click, and close.
    const float_hit = state.hitTest(min_hit_x, 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("btn_float", float_hit.id);
    rt.callDecorationCallback(float_hit.on_click.?);
    try std.testing.expect(host.win_floating);

    const max_hit = state.hitTest(max_hit_x, 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("btn_max", max_hit.id);
    rt.callDecorationCallback(max_hit.on_click.?);
    try std.testing.expect(host.win_maximized);
    try std.testing.expect(!host.win_fullscreen);

    // Maximized state invalidates draw cache and switches aero_glass outer radius to 0
    // and maximize glyph to restore (type 2.0).
    rt.updateDecorationState(&state, std.testing.allocator, host.win_id, "Terminal", true, false, false, true, 1920, 1080);
    try std.testing.expectEqual(@as(u64, 3), state.eval_count);
    var saw_zero_radius_glass = false;
    var saw_restore_glyph = false;
    for (state.cmds.items) |cmd| {
        if (cmd == .shader) {
            const s = cmd.shader;
            if (std.mem.eql(u8, s.name, "aero_glass") and s.radius == 0.0 and s.params[0] == 28.0) {
                saw_zero_radius_glass = true;
            }
            if (std.mem.eql(u8, s.name, "aero_glyph") and s.params[0] == 2.0) {
                saw_restore_glyph = true;
            }
        }
    }
    try std.testing.expect(saw_zero_radius_glass);
    try std.testing.expect(saw_restore_glyph);

    // Titlebar double-click also toggles maximize (back to false), not fullscreen.
    const title_hit_max = state.hitTest(40.0, 12.0) orelse return error.TestUnexpectedResult;
    rt.callDecorationCallback(title_hit_max.on_double_click.?);
    try std.testing.expect(!host.win_maximized);
    try std.testing.expect(!host.win_fullscreen);

    const close_hit_after = state.hitTest(1920.0 - 6.0 - 24.0, 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("btn_close", close_hit_after.id);
    rt.callDecorationCallback(close_hit_after.on_click.?);
    try std.testing.expect(host.win_closed);

    // Partial draw error must clean up cmds/hits/callbacks without leaking or crashing.
    try rt.loadString(
        \\sand.decoration = {
        \\  enabled = true,
        \\  insets = { top = 20, right = 0, bottom = 0, left = 0 },
        \\  draw = function(win, ui)
        \\    ui:rect(0, 0, ui.w, 20, { color = "#112233ff" })
        \\    ui:text("partial", 8, 2, {})
        \\    ui:hit("b", 0, 0, 10, 10, { on_click = function() win:set_opacity(0.5) end })
        \\    error("draw exploded")
        \\  end,
        \\}
    , "draw_err");
    host.last_error_log_len = 0;
    rt.updateDecorationState(&state, std.testing.allocator, host.win_id, "Terminal", true, false, false, false, 500, 400);
    try std.testing.expectEqual(@as(usize, 0), state.cmds.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.hits.items.len);
    try std.testing.expect(host.last_error_log_len > 0);
}

test "19d. built-in 8x16 bitmap font atlas and UTF-8 AsciiIter" {
    const atlas = font_mod.buildAtlasRgba();
    try std.testing.expectEqual(@as(usize, font_mod.atlas_w * font_mod.atlas_h * 4), atlas.len);

    // Space glyph is completely transparent; 'A' has lit pixels.
    const uv_space = font_mod.glyphUv(' ');
    try std.testing.expectEqual(@as(f32, 0.0), uv_space.u0);
    try std.testing.expectEqual(@as(f32, 0.0), uv_space.v0);

    var lit_a: usize = 0;
    for (font_mod.font_8x16['A' - font_mod.first_char]) |row| {
        lit_a += @popCount(row);
    }
    try std.testing.expect(lit_a > 10);

    var it = font_mod.AsciiIter{ .bytes = "Hi\xe2\x98\x83!" };
    try std.testing.expectEqual(@as(?u8, 'H'), it.next());
    try std.testing.expectEqual(@as(?u8, 'i'), it.next());
    try std.testing.expectEqual(@as(?u8, '?'), it.next());
    try std.testing.expectEqual(@as(?u8, '!'), it.next());
    try std.testing.expectEqual(@as(?u8, null), it.next());
}
