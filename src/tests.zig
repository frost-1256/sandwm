//! Unit tests for Phase 2: config parsing, LuaJIT engine, custom easing,
//! hot reload, and safe rollback on error.

const std = @import("std");
const c = @import("c.zig").c;
const animation = @import("animation.zig");
const config_mod = @import("config.zig");
const engine_mod = @import("script/engine.zig");
const gles2_mod = @import("render/gles2.zig");
const layout_mod = @import("layout/engine.zig");
const dwindle_mod = @import("layout/dwindle.zig");
const master_mod = @import("layout/master.zig");
const luajit_mod = @import("script/luajit.zig");
const runtime_mod = @import("script/runtime.zig");
const shaders = @import("render/shaders.zig");
const workspace_mod = @import("workspace.zig");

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
    runtime: ?*ConfigRuntime = null,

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

    fn hostApi(self: *MockHost) HostApi {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = HostApi.VTable{
        .quit = onQuit,
        .reload = onReload,
        .spawnShell = onSpawnShell,
        .spawnArgv = onSpawnArgv,
        .focusNext = onFocusNext,
        .focusPrev = onFocusPrev,
        .closeFocused = onCloseFocused,
        .getWindowAppId = onGetAppId,
        .getWindowTitle = onGetTitle,
        .closeWindow = onCloseWindow,
        .setWindowOpacity = onSetOpacity,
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

    fn onCloseWindow(ctx: *anyopaque, window_id: u64) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_closed = true;
    }

    fn onSetOpacity(ctx: *anyopaque, window_id: u64, alpha: f32) void {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        if (window_id == self.win_id) self.win_opacity = alpha;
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
    try std.testing.expectEqual(@as(usize, 3), cfg.keybinds.items.len);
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

    // Trigger Alt+Return keybind -> examples/init.lua calls sand.spawn("foot")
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
    try std.testing.expectEqualStrings("foot", host.last_spawn_shell[0..host.last_spawn_shell_len]);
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

test "7c. Lua custom layout receives area/windows/opts and returned rects are used" {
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

test "7d. Lua errors and malformed layout results fall back to dwindle safely" {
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

test "7e. Workspace manager keeps layout state independent and clamps ratio/count" {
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
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), anim.current_opacity, 0.001);

    // Completion (>= 200ms) -> snaps to target and sets any_active = false.
    try std.testing.expect(!engine.tick(1_200_000_000, &anim_list, &rt));
    try std.testing.expect(!engine.any_active);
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
