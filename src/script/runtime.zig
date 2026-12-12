//! Atomic configuration runtime: manages the active `Config` and `ScriptEngine`,
//! performs safe hot reloads with rollback on error, and defers reloads triggered
//! from inside active script callbacks.

const std = @import("std");
const config_mod = @import("../config.zig");
const decoration_mod = @import("../decoration.zig");
const engine_mod = @import("engine.zig");

const Config = config_mod.Config;
const Insets = config_mod.Insets;
const DecorationState = decoration_mod.DecorationState;
const CallbackRef = engine_mod.CallbackRef;
pub const FocusWindowInfo = engine_mod.FocusWindowInfo;
const HookEvent = engine_mod.HookEvent;
const HostApi = engine_mod.HostApi;
const ScriptEngine = engine_mod.ScriptEngine;

pub const ConfigRuntime = struct {
    gpa: std.mem.Allocator,
    host: HostApi,
    factory: ScriptEngine.Factory,
    config: Config,
    engine: ?ScriptEngine = null,
    config_gen: u64 = 1,
    config_path: ?[]u8 = null,
    in_script_call: u32 = 0,
    reload_pending: bool = false,
    apply_ctx: ?*anyopaque = null,
    apply_fn: ?*const fn (ctx: *anyopaque) void = null,
    /// Memoizes the most recently evaluated easing sample. Bulk relayouts and
    /// fades advance every window with the same timestamp, so a custom Lua
    /// easing callback is invoked once per frame instead of once per window.
    easing_cache_t: ?f32 = null,
    easing_cache_value: f32 = 0.0,
    easing_cache_hits: u64 = 0,
    easing_cache_misses: u64 = 0,

    pub fn init(
        gpa: std.mem.Allocator,
        host: HostApi,
        factory: ScriptEngine.Factory,
    ) !ConfigRuntime {
        return .{
            .gpa = gpa,
            .host = host,
            .factory = factory,
            .config = try Config.initDefault(gpa),
        };
    }

    pub fn deinit(self: *ConfigRuntime) void {
        self.config.deinit();
        if (self.engine) |eng| eng.deinit();
        if (self.config_path) |p| self.gpa.free(p);
    }

    pub fn setConfigPath(self: *ConfigRuntime, path: []const u8) !void {
        const duped = try self.gpa.dupe(u8, path);
        if (self.config_path) |old| self.gpa.free(old);
        self.config_path = duped;
    }

    /// Registers a callback invoked after every successful configuration swap.
    /// The compositor uses it to re-apply layout gaps and the default layout
    /// immediately after a hot reload.
    pub fn setApplyCallback(
        self: *ConfigRuntime,
        ctx: *anyopaque,
        apply_fn: *const fn (ctx: *anyopaque) void,
    ) void {
        self.apply_ctx = ctx;
        self.apply_fn = apply_fn;
    }

    /// Loads configuration from `path` into a fresh engine & config.
    /// On any syntax/runtime/validation error, destroys the candidate state
    /// and preserves the currently active configuration and engine untouched.
    pub fn loadFile(self: *ConfigRuntime, path: []const u8) !void {
        try self.setConfigPath(path);
        return self.loadSource(.{ .file = path });
    }

    /// Loads configuration from an in-memory Lua string (primarily for tests).
    /// Preserves the previous configuration and engine if loading fails.
    pub fn loadString(self: *ConfigRuntime, source: []const u8, chunk_name: []const u8) !void {
        return self.loadSource(.{ .string = .{ .source = source, .name = chunk_name } });
    }

    /// Requests a reload from `self.config_path`.
    /// If invoked re-entrantly from inside a script callback (e.g. `sand.reload()`),
    /// defers the actual state swap until the active script call unwinds.
    pub fn requestReload(self: *ConfigRuntime) void {
        if (self.in_script_call > 0) {
            self.reload_pending = true;
            return;
        }
        self.performReload();
    }

    fn performReload(self: *ConfigRuntime) void {
        self.reload_pending = false;
        const path = self.config_path orelse {
            self.host.log(.info, "sandwm: reload requested, no config file configured");
            return;
        };
        if (!config_mod.fileExists(path)) {
            self.host.log(.warn, "sandwm: config file missing during reload, keeping active config");
            return;
        }
        self.loadSource(.{ .file = path }) catch {
            // Error details were already logged by `loadSource`; previous state remains intact.
            return;
        };
        self.host.log(.info, "sandwm: configuration reloaded successfully");
    }

    const Source = union(enum) {
        file: []const u8,
        string: struct {
            source: []const u8,
            name: []const u8,
        },
    };

    fn loadSource(self: *ConfigRuntime, source: Source) !void {
        const new_engine = try self.factory(self.gpa, self.host);
        errdefer new_engine.deinit();

        var new_config = try Config.initEmpty(self.gpa);
        errdefer new_config.deinit();

        var err_buf: [1024]u8 = undefined;
        const result = switch (source) {
            .file => |path| new_engine.loadFile(path, &new_config, &err_buf),
            .string => |s| new_engine.loadString(s.source, s.name, &new_config, &err_buf),
        };

        switch (result) {
            .ok => {},
            .err => |msg| {
                var log_buf: [1200]u8 = undefined;
                const formatted = std.fmt.bufPrint(
                    &log_buf,
                    "sandwm: config error (rolled back to previous config): {s}",
                    .{msg},
                ) catch msg;
                self.host.log(.err, formatted);
                return error.ConfigLoadFailed;
            },
        }

        new_config.engine = new_engine;

        var old_config = self.config;
        const old_engine = self.engine;

        self.config = new_config;
        self.engine = new_engine;
        self.config_gen +%= 1;
        if (self.config_gen == 0) self.config_gen = 1;
        self.invalidateEasingCache();

        old_config.deinit();
        if (old_engine) |eng| eng.deinit();

        if (self.apply_fn) |apply| {
            if (self.apply_ctx) |ctx| apply(ctx);
        }

        self.fireHook(.config_reload, null);
    }

    pub fn callKeybind(self: *ConfigRuntime, ref: CallbackRef) void {
        const eng = self.engine orelse return;
        self.in_script_call += 1;
        eng.callKeybind(ref) catch {};
        self.in_script_call -= 1;

        if (self.in_script_call == 0 and self.reload_pending) {
            self.performReload();
        }
    }

    /// Marks the beginning of any code that calls into the script engine
    /// outside keybinds/hooks (e.g. custom layout evaluation). A reload
    /// requested from inside that code is deferred until `endScriptCall` so
    /// the Lua state and Config currently in use are never freed mid-call.
    pub fn beginScriptCall(self: *ConfigRuntime) void {
        self.in_script_call += 1;
    }

    pub fn endScriptCall(self: *ConfigRuntime) void {
        if (self.in_script_call == 0) return;
        self.in_script_call -= 1;
        if (self.in_script_call == 0 and self.reload_pending) {
            self.performReload();
        }
    }

    pub fn fireHook(self: *ConfigRuntime, event: HookEvent, window_id: ?u64) void {
        const eng = self.engine orelse return;
        const refs = self.config.hooks.listFor(event);
        if (refs.len == 0) return;

        self.in_script_call += 1;
        for (refs) |ref| {
            eng.callHook(ref, window_id) catch {};
        }
        self.in_script_call -= 1;

        if (self.in_script_call == 0 and self.reload_pending) {
            self.performReload();
        }
    }

    /// Evaluates arbitrary Lua code for the IPC `eval` command. A reload
    /// requested by the evaluated code is deferred until the call returns.
    /// The returned value owns its strings; free it with `EvalResult.deinit`.
    pub fn evalLua(
        self: *ConfigRuntime,
        gpa: std.mem.Allocator,
        source: []const u8,
    ) !engine_mod.EvalResult {
        const engine = self.engine orelse {
            const message = try gpa.dupe(u8, "no Lua engine active (built-in configuration)");
            return .{ .err = message };
        };

        self.in_script_call += 1;
        const result = engine.eval(gpa, source);
        self.in_script_call -= 1;

        if (self.in_script_call == 0 and self.reload_pending) {
            self.performReload();
        }
        return result;
    }

    /// Drops the memoized easing sample, e.g. after the animation config (and
    /// therefore the easing function) was replaced by a hot reload.
    pub fn invalidateEasingCache(self: *ConfigRuntime) void {
        self.easing_cache_t = null;
    }

    pub fn evalEasing(self: *ConfigRuntime, t: f32) f32 {
        const clamped = std.math.clamp(t, 0.0, 1.0);
        if (self.easing_cache_t) |cached| {
            if (cached == clamped) {
                self.easing_cache_hits += 1;
                return self.easing_cache_value;
            }
        }

        self.easing_cache_misses += 1;
        const value = self.config.evalEasing(clamped);
        self.easing_cache_t = clamped;
        self.easing_cache_value = value;
        return value;
    }

    /// Evaluates the configured `focus_follows_mouse` policy for a hovered window.
    /// Any Lua error is logged by the script engine and safely resolves to `false`.
    pub fn shouldFocusFollowMouse(
        self: *ConfigRuntime,
        layout_name: []const u8,
        workspace_id: u32,
        win_info: FocusWindowInfo,
    ) bool {
        return switch (self.config.focus_follows_mouse) {
            .disabled => false,
            .always => true,
            .custom => |ref| blk: {
                const eng = self.engine orelse break :blk false;
                self.in_script_call += 1;
                const result = eng.callFocusPolicy(ref, layout_name, workspace_id, win_info) catch false;
                self.in_script_call -= 1;
                if (self.in_script_call == 0 and self.reload_pending) {
                    self.performReload();
                }
                break :blk result;
            },
        };
    }

    pub fn updateDecorationInsets(
        self: *ConfigRuntime,
        state: *DecorationState,
        window_id: u64,
        title: []const u8,
        focused: bool,
        floating: bool,
        fullscreen: bool,
        maximized: bool,
    ) Insets {
        if (!self.config.decoration.enabled or fullscreen) {
            state.insets = .{};
            state.insets_key = .{
                .focused = focused,
                .floating = floating,
                .fullscreen = fullscreen,
                .maximized = maximized,
                .title_hash = decoration_mod.hashTitle(title),
                .config_gen = self.config_gen,
                .valid = true,
            };
            return state.insets;
        }

        const expected = decoration_mod.InsetsCacheKey{
            .focused = focused,
            .floating = floating,
            .fullscreen = fullscreen,
            .maximized = maximized,
            .title_hash = decoration_mod.hashTitle(title),
            .config_gen = self.config_gen,
            .valid = true,
        };
        if (state.insets_key.eql(expected)) return state.insets;

        const evaluated: Insets = switch (self.config.decoration.insets) {
            .none => .{},
            .fixed => |ins| ins,
            .callback => |ref| blk: {
                const eng = self.engine orelse break :blk .{};
                self.beginScriptCall();
                const res = eng.callDecorationInsets(ref, window_id) catch Insets{};
                self.endScriptCall();
                break :blk res;
            },
        };
        state.insets = evaluated;
        state.insets_key = expected;
        return evaluated;
    }

    pub fn updateDecorationState(
        self: *ConfigRuntime,
        state: *DecorationState,
        gpa: std.mem.Allocator,
        window_id: u64,
        title: []const u8,
        focused: bool,
        floating: bool,
        fullscreen: bool,
        maximized: bool,
        outer_w: i32,
        outer_h: i32,
    ) void {
        const title_hash = decoration_mod.hashTitle(title);
        if (!self.config.decoration.enabled or fullscreen) {
            state.clearCmdsAndHits(gpa, self.engine, self.config_gen);
            state.insets = .{};
            state.insets_key = .{
                .focused = focused,
                .floating = floating,
                .fullscreen = fullscreen,
                .maximized = maximized,
                .title_hash = title_hash,
                .config_gen = self.config_gen,
                .valid = true,
            };
            state.key = .{
                .w = outer_w,
                .h = outer_h,
                .focused = focused,
                .floating = floating,
                .fullscreen = fullscreen,
                .maximized = maximized,
                .title_hash = title_hash,
                .config_gen = self.config_gen,
                .valid = true,
            };
            return;
        }

        const expected = decoration_mod.CacheKey{
            .w = outer_w,
            .h = outer_h,
            .focused = focused,
            .floating = floating,
            .fullscreen = fullscreen,
            .maximized = maximized,
            .title_hash = title_hash,
            .config_gen = self.config_gen,
            .valid = true,
        };
        if (state.key.eql(expected)) return;

        const gen_before = self.config_gen;
        const insets = self.updateDecorationInsets(
            state,
            window_id,
            title,
            focused,
            floating,
            fullscreen,
            maximized,
        );
        state.clearCmdsAndHits(gpa, self.engine, gen_before);
        state.hits_config_gen = gen_before;

        if (self.config.decoration.draw) |draw_ref| {
            if (self.engine) |eng| {
                self.beginScriptCall();
                eng.callDecorationDraw(
                    draw_ref,
                    window_id,
                    outer_w,
                    outer_h,
                    insets,
                    state.hovered_id,
                    state.pressed_id,
                    &state.cmds,
                    &state.hits,
                ) catch {};
                self.endScriptCall();
            }
        }
        state.eval_count += 1;
        if (self.config_gen == gen_before) {
            state.key = expected;
        } else {
            state.key.valid = false;
        }
    }

    pub fn callDecorationCallback(self: *ConfigRuntime, ref: CallbackRef) void {
        self.callKeybind(ref);
    }
};
