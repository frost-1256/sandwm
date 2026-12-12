//! Unit tests for Phase 2: config parsing, LuaJIT engine, custom easing,
//! hot reload, and safe rollback on error.

const std = @import("std");
const c = @import("c.zig").c;
const config_mod = @import("config.zig");
const engine_mod = @import("script/engine.zig");
const luajit_mod = @import("script/luajit.zig");
const runtime_mod = @import("script/runtime.zig");

const Color = config_mod.Color;
const Config = config_mod.Config;
const BuiltinEasing = config_mod.BuiltinEasing;
const ConfigRuntime = runtime_mod.ConfigRuntime;
const HostApi = engine_mod.HostApi;
const LogLevel = engine_mod.LogLevel;
const LuaJitEngine = luajit_mod.LuaJitEngine;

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
    try std.testing.expectEqual(@as(usize, 6), rt.config.keybinds.items.len);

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
