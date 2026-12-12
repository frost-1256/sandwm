//! LuaJIT backend implementing the runtime-agnostic `ScriptEngine` interface.
//!
//! Only this module imports the LuaJIT C API (`lua.h`, `lauxlib.h`, `lualib.h`).

const std = @import("std");
const config_mod = @import("../config.zig");
const decoration_mod = @import("../decoration.zig");
const engine_mod = @import("engine.zig");
const layout_types = @import("../layout/types.zig");
const workspace_mod = @import("../workspace.zig");
const xwayland_mod = @import("../xwayland.zig");

const Config = config_mod.Config;
const Color = config_mod.Color;
const BorderColor = config_mod.BorderColor;
const Insets = config_mod.Insets;
const BuiltinEasing = config_mod.BuiltinEasing;
const DrawCmd = decoration_mod.DrawCmd;
const HitRegion = decoration_mod.HitRegion;
const CallbackRef = engine_mod.CallbackRef;
const EvalResult = engine_mod.EvalResult;
const EvalValue = engine_mod.EvalValue;
const FocusWindowInfo = engine_mod.FocusWindowInfo;
const HookEvent = engine_mod.HookEvent;
const HostApi = engine_mod.HostApi;
const LoadResult = engine_mod.LoadResult;
const ScriptEngine = engine_mod.ScriptEngine;
const ScriptError = engine_mod.ScriptError;
const Rect = layout_types.Rect;
const WindowInfo = layout_types.WindowInfo;
const LayoutOptions = layout_types.Options;

const lua = @cImport({
    @cInclude("lua.h");
    @cInclude("lauxlib.h");
    @cInclude("lualib.h");
});

const WINDOW_METATABLE: [:0]const u8 = "sandwm.Window";
const UI_METATABLE: [:0]const u8 = "sandwm.DecorationUI";

var engine_registry_key: u8 = 0;

const WinUserdata = extern struct {
    id: u64,
};

const DrawBuilder = struct {
    gpa: std.mem.Allocator,
    L: *lua.lua_State,
    cmds: *std.ArrayListUnmanaged(DrawCmd),
    hits: *std.ArrayListUnmanaged(HitRegion),
    hovered: ?[]const u8,
    pressed: ?[]const u8,
    active: bool = true,
};

const UiUserdata = struct {
    builder: ?*DrawBuilder,
    w: i32,
    h: i32,
    insets: Insets,
};

pub const LuaJitEngine = struct {
    gpa: std.mem.Allocator,
    L: *lua.lua_State,
    host: HostApi,
    current_load_config: ?*Config = null,
    style_proxy_ref: c_int = lua.LUA_NOREF,
    style_values_ref: c_int = lua.LUA_NOREF,
    animations_proxy_ref: c_int = lua.LUA_NOREF,
    animations_values_ref: c_int = lua.LUA_NOREF,

    pub fn create(gpa: std.mem.Allocator, host: HostApi) !ScriptEngine {
        const self = try init(gpa, host);
        return self.interface();
    }

    pub fn init(gpa: std.mem.Allocator, host: HostApi) !*LuaJitEngine {
        const self = try gpa.create(LuaJitEngine);
        errdefer gpa.destroy(self);

        const L = lua.luaL_newstate() orelse return error.LuaStateCreateFailed;
        errdefer lua.lua_close(L);

        self.* = .{
            .gpa = gpa,
            .L = L,
            .host = host,
        };

        lua.luaL_openlibs(L);

        // Store `*LuaJitEngine` in registry under a unique sentinel pointer key.
        lua.lua_pushlightuserdata(L, &engine_registry_key);
        lua.lua_pushlightuserdata(L, self);
        lua.lua_settable(L, lua.LUA_REGISTRYINDEX);

        self.initWindowMetatable();
        self.initUiMetatable();
        self.initSandGlobal();

        return self;
    }

    pub fn deinit(self: *LuaJitEngine) void {
        lua.lua_close(self.L);
        self.gpa.destroy(self);
    }

    pub fn interface(self: *LuaJitEngine) ScriptEngine {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = ScriptEngine.VTable{
        .deinit = vtDeinit,
        .loadFile = vtLoadFile,
        .loadString = vtLoadString,
        .callKeybind = vtCallKeybind,
        .callHook = vtCallHook,
        .callEasing = vtCallEasing,
        .callFocusPolicy = vtCallFocusPolicy,
        .callLayout = vtCallLayout,
        .eval = vtEval,
        .unrefCallback = vtUnrefCallback,
        .callDecorationInsets = vtCallDecorationInsets,
        .callDecorationDraw = vtCallDecorationDraw,
    };

    fn vtDeinit(ptr: *anyopaque) void {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    fn vtLoadFile(
        ptr: *anyopaque,
        path: []const u8,
        config: *Config,
        error_buf: []u8,
    ) LoadResult {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.loadFile(path, config, error_buf);
    }

    fn vtLoadString(
        ptr: *anyopaque,
        source: []const u8,
        chunk_name: []const u8,
        config: *Config,
        error_buf: []u8,
    ) LoadResult {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.loadString(source, chunk_name, config, error_buf);
    }

    fn vtCallKeybind(ptr: *anyopaque, ref: CallbackRef) ScriptError!void {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callKeybind(ref);
    }

    fn vtCallHook(ptr: *anyopaque, ref: CallbackRef, window_id: ?u64) ScriptError!void {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callHook(ref, window_id);
    }

    fn vtCallEasing(ptr: *anyopaque, ref: CallbackRef, t: f32) ScriptError!f32 {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callEasing(ref, t);
    }

    fn vtCallFocusPolicy(
        ptr: *anyopaque,
        ref: CallbackRef,
        layout_name: []const u8,
        workspace_id: u32,
        win_info: FocusWindowInfo,
    ) ScriptError!bool {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callFocusPolicy(ref, layout_name, workspace_id, win_info);
    }

    fn vtCallLayout(
        ptr: *anyopaque,
        ref: CallbackRef,
        area: Rect,
        windows: []const WindowInfo,
        opts: LayoutOptions,
        out: []Rect,
    ) ScriptError!usize {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callLayout(ref, area, windows, opts, out);
    }

    fn vtEval(ptr: *anyopaque, gpa: std.mem.Allocator, source: []const u8) ScriptError!EvalResult {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.eval(gpa, source);
    }

    fn vtUnrefCallback(ptr: *anyopaque, ref: CallbackRef) void {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        lua.luaL_unref(self.L, lua.LUA_REGISTRYINDEX, ref.id);
    }

    fn vtCallDecorationInsets(
        ptr: *anyopaque,
        ref: CallbackRef,
        window_id: u64,
    ) ScriptError!Insets {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callDecorationInsets(ref, window_id);
    }

    fn vtCallDecorationDraw(
        ptr: *anyopaque,
        ref: CallbackRef,
        window_id: u64,
        w: i32,
        h: i32,
        insets: Insets,
        hovered: ?[]const u8,
        pressed: ?[]const u8,
        cmds: *std.ArrayListUnmanaged(DrawCmd),
        hits: *std.ArrayListUnmanaged(HitRegion),
    ) ScriptError!void {
        const self: *LuaJitEngine = @ptrCast(@alignCast(ptr));
        return self.callDecorationDraw(ref, window_id, w, h, insets, hovered, pressed, cmds, hits);
    }

    pub fn loadFile(
        self: *LuaJitEngine,
        path: []const u8,
        config: *Config,
        error_buf: []u8,
    ) LoadResult {
        const path_z = self.gpa.dupeZ(u8, path) catch {
            return .{ .err = copyErrorMsg(error_buf, "out of memory preparing config path") };
        };
        defer self.gpa.free(path_z);

        self.prependPackagePath(std.fs.path.dirname(path) orelse ".");

        self.current_load_config = config;
        defer self.current_load_config = null;

        const errfunc_idx = pushTracebackHandler(self.L);
        const load_rc = lua.luaL_loadfile(self.L, path_z.ptr);
        if (load_rc != 0) {
            const msg = popLuaError(self.L, error_buf);
            luaPop(self.L, 1); // pop traceback handler
            return .{ .err = msg };
        }

        const call_rc = lua.lua_pcall(self.L, 0, 0, errfunc_idx);
        if (call_rc != 0) {
            const msg = popLuaError(self.L, error_buf);
            luaPop(self.L, 1); // pop traceback handler
            return .{ .err = msg };
        }

        luaPop(self.L, 1); // pop traceback handler
        return .ok;
    }

    pub fn loadString(
        self: *LuaJitEngine,
        source: []const u8,
        chunk_name: []const u8,
        config: *Config,
        error_buf: []u8,
    ) LoadResult {
        const name_z = self.gpa.dupeZ(u8, chunk_name) catch {
            return .{ .err = copyErrorMsg(error_buf, "out of memory preparing chunk name") };
        };
        defer self.gpa.free(name_z);

        self.current_load_config = config;
        defer self.current_load_config = null;

        const errfunc_idx = pushTracebackHandler(self.L);
        const load_rc = lua.luaL_loadbuffer(self.L, source.ptr, source.len, name_z.ptr);
        if (load_rc != 0) {
            const msg = popLuaError(self.L, error_buf);
            luaPop(self.L, 1);
            return .{ .err = msg };
        }

        const call_rc = lua.lua_pcall(self.L, 0, 0, errfunc_idx);
        if (call_rc != 0) {
            const msg = popLuaError(self.L, error_buf);
            luaPop(self.L, 1);
            return .{ .err = msg };
        }

        luaPop(self.L, 1);
        return .ok;
    }

    pub fn callKeybind(self: *LuaJitEngine, ref: CallbackRef) ScriptError!void {
        const L = self.L;
        const errfunc_idx = pushTracebackHandler(L);
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 2);
            return error.ScriptExecutionFailed;
        }
        if (lua.lua_pcall(L, 0, 0, errfunc_idx) != 0) {
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            luaPop(L, 1);
            self.host.log(.err, msg);
            return error.ScriptExecutionFailed;
        }
        luaPop(L, 1);
    }

    pub fn callHook(self: *LuaJitEngine, ref: CallbackRef, window_id: ?u64) ScriptError!void {
        const L = self.L;
        const errfunc_idx = pushTracebackHandler(L);
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 2);
            return error.ScriptExecutionFailed;
        }

        var nargs: c_int = 0;
        if (window_id) |wid| {
            pushWindowUserdata(L, wid);
            nargs = 1;
        }

        if (lua.lua_pcall(L, nargs, 0, errfunc_idx) != 0) {
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            luaPop(L, 1);
            self.host.log(.err, msg);
            return error.ScriptExecutionFailed;
        }
        luaPop(L, 1);
    }

    pub fn callEasing(self: *LuaJitEngine, ref: CallbackRef, t: f32) ScriptError!f32 {
        const L = self.L;
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 1);
            return error.ScriptExecutionFailed;
        }

        lua.lua_pushnumber(L, @floatCast(t));
        if (lua.lua_pcall(L, 1, 1, 0) != 0) {
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            self.host.log(.err, msg);
            return error.ScriptExecutionFailed;
        }

        if (lua.lua_type(L, -1) != lua.LUA_TNUMBER) {
            luaPop(L, 1);
            return error.InvalidReturnValue;
        }
        const res = lua.lua_tonumber(L, -1);
        luaPop(L, 1);
        if (std.math.isNan(res) or std.math.isInf(res)) {
            return error.InvalidReturnValue;
        }
        return @floatCast(res);
    }

    /// Calls a registered Lua `focus_follows_mouse` predicate:
    ///
    ///     function(ctx) return ctx.layout == "dwindle" end
    ///
    /// Any Lua error is logged via `host.log` and returns `ScriptExecutionFailed`
    /// so the compositor never crashes and safely treats the decision as false.
    pub fn callFocusPolicy(
        self: *LuaJitEngine,
        ref: CallbackRef,
        layout_name: []const u8,
        workspace_id: u32,
        win_info: FocusWindowInfo,
    ) ScriptError!bool {
        const L = self.L;
        const errfunc_idx = pushTracebackHandler(L);
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 2);
            self.host.log(.err, "sandwm: focus_follows_mouse callback is not a function");
            return error.ScriptExecutionFailed;
        }

        pushFocusContextTable(L, layout_name, workspace_id, win_info);

        if (lua.lua_pcall(L, 1, 1, errfunc_idx) != 0) {
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            luaPop(L, 1); // pop traceback handler
            self.host.log(.err, msg);
            return error.ScriptExecutionFailed;
        }

        const result = lua.lua_toboolean(L, -1) != 0;
        lua.lua_remove(L, errfunc_idx);
        luaPop(L, 1); // pop return value
        return result;
    }

    /// Calls a registered Lua layout function:
    ///
    ///     function(area, windows, opts) return rects end
    ///
    /// The result is validated defensively: any error, wrong type, wrong
    /// element count or malformed rectangle returns an error so the layout
    /// engine can fall back to a built-in layout instead of crashing.
    pub fn callLayout(
        self: *LuaJitEngine,
        ref: CallbackRef,
        area: Rect,
        windows: []const WindowInfo,
        opts: LayoutOptions,
        out: []Rect,
    ) ScriptError!usize {
        const L = self.L;
        if (windows.len == 0 or out.len < windows.len) return error.InvalidReturnValue;

        const errfunc_idx = pushTracebackHandler(L);
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 2);
            self.host.log(.err, "sandwm: custom layout callback is not a function");
            return error.ScriptExecutionFailed;
        }

        pushAreaTable(L, area);
        pushWindowsTable(L, windows);
        pushLayoutOptionsTable(L, opts);

        if (lua.lua_pcall(L, 3, 1, errfunc_idx) != 0) {
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            luaPop(L, 1); // traceback handler
            self.host.log(.err, msg);
            return error.ScriptExecutionFailed;
        }

        var valid = true;
        if (lua.lua_type(L, -1) != lua.LUA_TTABLE) {
            valid = false;
        } else if (lua.lua_objlen(L, -1) != windows.len) {
            valid = false;
        } else {
            const table_idx = lua.lua_gettop(L);
            var i: usize = 0;
            while (i < windows.len) : (i += 1) {
                lua.lua_rawgeti(L, table_idx, @intCast(i + 1));
                const maybe_rect = readLayoutRect(L, lua.lua_gettop(L));
                luaPop(L, 1);
                if (maybe_rect) |rect| {
                    out[i] = rect;
                } else {
                    valid = false;
                    break;
                }
            }
        }

        lua.lua_remove(L, errfunc_idx);
        luaPop(L, 1); // return value

        if (!valid) {
            self.host.log(.err, "sandwm: custom layout returned an invalid rectangle list");
            return error.InvalidReturnValue;
        }
        return windows.len;
    }

    /// Evaluates arbitrary Lua code in the live VM (`sandctl eval`).
    ///
    /// The first returned value is converted to an `EvalValue`; scripts that
    /// return nothing produce `.nil_value`. Any Lua error is returned as
    /// `EvalResult.err` with the message allocated from `gpa`.
    pub fn eval(self: *LuaJitEngine, gpa: std.mem.Allocator, source: []const u8) ScriptError!EvalResult {
        const L = self.L;
        const errfunc_idx = pushTracebackHandler(L);
        defer lua.lua_settop(L, errfunc_idx - 1);

        if (lua.luaL_loadbuffer(L, source.ptr, source.len, "=sandctl") != 0) {
            return .{ .err = try dupLuaError(L, gpa) };
        }
        if (lua.lua_pcall(L, 0, lua.LUA_MULTRET, errfunc_idx) != 0) {
            return .{ .err = try dupLuaError(L, gpa) };
        }

        const result_count = lua.lua_gettop(L) - errfunc_idx;
        if (result_count <= 0) return .{ .ok = .nil_value };
        return .{ .ok = try dupEvalValue(L, gpa, errfunc_idx + 1) };
    }

    pub fn callDecorationInsets(
        self: *LuaJitEngine,
        ref: CallbackRef,
        window_id: u64,
    ) ScriptError!Insets {
        const L = self.L;
        const errfunc_idx = pushTracebackHandler(L);
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 2);
            self.host.log(.err, "sandwm: decoration.insets callback is not a function");
            return error.ScriptExecutionFailed;
        }

        pushWindowUserdata(L, window_id);
        if (lua.lua_pcall(L, 1, 1, errfunc_idx) != 0) {
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            luaPop(L, 1); // traceback handler
            self.host.log(.err, msg);
            return error.ScriptExecutionFailed;
        }

        if (lua.lua_type(L, -1) != lua.LUA_TTABLE) {
            lua.lua_remove(L, errfunc_idx);
            luaPop(L, 1);
            self.host.log(.err, "sandwm: decoration.insets must return a table");
            return error.InvalidReturnValue;
        }

        const tbl_idx = lua.lua_gettop(L);
        const top = readOptionalNonNegInset(L, tbl_idx, "top") orelse {
            lua.lua_remove(L, errfunc_idx);
            luaPop(L, 1);
            self.host.log(.err, "sandwm: decoration.insets.top must be a non-negative integer");
            return error.InvalidReturnValue;
        };
        const right = readOptionalNonNegInset(L, tbl_idx, "right") orelse {
            lua.lua_remove(L, errfunc_idx);
            luaPop(L, 1);
            self.host.log(.err, "sandwm: decoration.insets.right must be a non-negative integer");
            return error.InvalidReturnValue;
        };
        const bottom = readOptionalNonNegInset(L, tbl_idx, "bottom") orelse {
            lua.lua_remove(L, errfunc_idx);
            luaPop(L, 1);
            self.host.log(.err, "sandwm: decoration.insets.bottom must be a non-negative integer");
            return error.InvalidReturnValue;
        };
        const left = readOptionalNonNegInset(L, tbl_idx, "left") orelse {
            lua.lua_remove(L, errfunc_idx);
            luaPop(L, 1);
            self.host.log(.err, "sandwm: decoration.insets.left must be a non-negative integer");
            return error.InvalidReturnValue;
        };

        lua.lua_remove(L, errfunc_idx);
        luaPop(L, 1);
        return .{ .top = top, .right = right, .bottom = bottom, .left = left };
    }

    pub fn callDecorationDraw(
        self: *LuaJitEngine,
        ref: CallbackRef,
        window_id: u64,
        w: i32,
        h: i32,
        insets: Insets,
        hovered: ?[]const u8,
        pressed: ?[]const u8,
        cmds: *std.ArrayListUnmanaged(DrawCmd),
        hits: *std.ArrayListUnmanaged(HitRegion),
    ) ScriptError!void {
        const L = self.L;
        const errfunc_idx = pushTracebackHandler(L);
        lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, ref.id);
        if (lua.lua_type(L, -1) != lua.LUA_TFUNCTION) {
            luaPop(L, 2);
            self.host.log(.err, "sandwm: decoration.draw callback is not a function");
            return error.ScriptExecutionFailed;
        }

        var local_cmds: std.ArrayListUnmanaged(DrawCmd) = .{};
        var local_hits: std.ArrayListUnmanaged(HitRegion) = .{};
        var builder = DrawBuilder{
            .gpa = self.gpa,
            .L = L,
            .cmds = &local_cmds,
            .hits = &local_hits,
            .hovered = hovered,
            .pressed = pressed,
            .active = true,
        };

        pushWindowUserdata(L, window_id);
        const ui_ud = pushUiUserdata(L, &builder, w, h, insets);

        if (lua.lua_pcall(L, 2, 0, errfunc_idx) != 0) {
            builder.active = false;
            ui_ud.builder = null;
            var buf: [512]u8 = undefined;
            const msg = popLuaError(L, &buf);
            luaPop(L, 1); // traceback handler
            self.host.log(.err, msg);
            decoration_mod.freeCmdsAndHitsSlice(self.gpa, &local_cmds, &local_hits, self.interface());
            return error.ScriptExecutionFailed;
        }

        builder.active = false;
        ui_ud.builder = null;
        luaPop(L, 1); // traceback handler

        cmds.appendSlice(self.gpa, local_cmds.items) catch {
            decoration_mod.freeCmdsAndHitsSlice(self.gpa, &local_cmds, &local_hits, self.interface());
            return error.OutOfMemory;
        };
        hits.appendSlice(self.gpa, local_hits.items) catch {
            cmds.items.len -= local_cmds.items.len;
            decoration_mod.freeCmdsAndHitsSlice(self.gpa, &local_cmds, &local_hits, self.interface());
            return error.OutOfMemory;
        };
        local_cmds.deinit(self.gpa);
        local_hits.deinit(self.gpa);
    }

    fn prependPackagePath(self: *LuaJitEngine, dir: []const u8) void {
        const L = self.L;
        lua.lua_getfield(L, lua.LUA_GLOBALSINDEX, "package");
        if (lua.lua_type(L, -1) != lua.LUA_TTABLE) {
            luaPop(L, 1);
            return;
        }
        lua.lua_getfield(L, -1, "path");
        const existing = luaToSlice(L, -1) orelse "";
        const updated = std.fmt.allocPrint(
            self.gpa,
            "{s}/?.lua;{s}/?/init.lua;{s}",
            .{ dir, dir, existing },
        ) catch {
            luaPop(L, 2);
            return;
        };
        defer self.gpa.free(updated);

        luaPop(L, 1); // pop old package.path
        luaPushSlice(L, updated);
        lua.lua_setfield(L, -2, "path");
        luaPop(L, 1); // pop package
    }

    fn initWindowMetatable(self: *LuaJitEngine) void {
        const L = self.L;
        _ = lua.luaL_newmetatable(L, WINDOW_METATABLE.ptr);
        lua.lua_pushcclosure(L, luaWindowIndex, 0);
        lua.lua_setfield(L, -2, "__index");
        luaPop(L, 1);
    }

    fn initUiMetatable(self: *LuaJitEngine) void {
        const L = self.L;
        _ = lua.luaL_newmetatable(L, UI_METATABLE.ptr);
        lua.lua_pushcclosure(L, luaUiIndex, 0);
        lua.lua_setfield(L, -2, "__index");
        luaPop(L, 1);
    }

    fn initSandGlobal(self: *LuaJitEngine) void {
        const L = self.L;

        // Backing tables and proxy tables for `sand.style` and `sand.animations`.
        lua.lua_createtable(L, 0, 12);
        self.style_values_ref = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);

        lua.lua_createtable(L, 0, 4);
        self.animations_values_ref = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);

        self.style_proxy_ref = createSectionProxy(L, luaStyleProxyIndex, luaStyleProxyNewIndex);
        self.animations_proxy_ref = createSectionProxy(
            L,
            luaAnimationsProxyIndex,
            luaAnimationsProxyNewIndex,
        );

        // Build `sand` global table.
        lua.lua_createtable(L, 0, 16);

        registerFn(L, "bind", luaSandBind);
        registerFn(L, "on", luaSandOn);
        registerFn(L, "register_layout", luaSandRegisterLayout);
        registerFn(L, "register_shader", luaSandRegisterShader);
        registerFn(L, "setup", luaSandSetup);
        registerFn(L, "quit", luaSandQuit);
        registerFn(L, "reload", luaSandReload);
        registerFn(L, "spawn", luaSandSpawn);
        registerFn(L, "spawn_once", luaSandSpawnOnce);
        registerFn(L, "setenv", luaSandSetenv);
        registerFn(L, "focus_next", luaSandFocusNext);
        registerFn(L, "focus_prev", luaSandFocusPrev);
        registerFn(L, "close_focused", luaSandCloseFocused);

        // Phase 3: layout & workspace actions.
        registerFn(L, "set_layout", luaSandSetLayout);
        registerFn(L, "cycle_layout", luaSandCycleLayout);
        registerFn(L, "workspace", luaSandWorkspace);
        registerFn(L, "move_to_workspace", luaSandMoveToWorkspace);
        registerFn(L, "adjust_master_ratio", luaSandAdjustMasterRatio);
        registerFn(L, "adjust_master_count", luaSandAdjustMasterCount);
        registerFn(L, "swap_next", luaSandSwapNext);
        registerFn(L, "swap_prev", luaSandSwapPrev);
        registerFn(L, "swap_master", luaSandSwapMaster);
        registerFn(L, "toggle_floating", luaSandToggleFloating);
        registerFn(L, "toggle_fullscreen", luaSandToggleFullscreen);
        registerFn(L, "toggle_maximized", luaSandToggleMaximized);
        registerFn(L, "get_layout", luaSandGetLayout);
        registerFn(L, "get_workspace", luaSandGetWorkspace);

        // Attach metatable for `sand.style = ...`, `sand.animations = ...`, `sand.layout = ...`.
        lua.lua_createtable(L, 0, 2);
        lua.lua_pushcclosure(L, luaSandIndex, 0);
        lua.lua_setfield(L, -2, "__index");
        lua.lua_pushcclosure(L, luaSandNewIndex, 0);
        lua.lua_setfield(L, -2, "__newindex");
        _ = lua.lua_setmetatable(L, -2);

        lua.lua_setfield(L, lua.LUA_GLOBALSINDEX, "sand");
    }
};

fn createSectionProxy(
    L: *lua.lua_State,
    index_fn: lua.lua_CFunction,
    newindex_fn: lua.lua_CFunction,
) c_int {
    lua.lua_createtable(L, 0, 0);
    lua.lua_createtable(L, 0, 2);
    lua.lua_pushcclosure(L, index_fn, 0);
    lua.lua_setfield(L, -2, "__index");
    lua.lua_pushcclosure(L, newindex_fn, 0);
    lua.lua_setfield(L, -2, "__newindex");
    _ = lua.lua_setmetatable(L, -2);
    return lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);
}

fn registerFn(L: *lua.lua_State, name: [:0]const u8, func: lua.lua_CFunction) void {
    lua.lua_pushcclosure(L, func, 0);
    lua.lua_setfield(L, -2, name.ptr);
}

fn getEngine(L: *lua.lua_State) *LuaJitEngine {
    lua.lua_pushlightuserdata(L, &engine_registry_key);
    lua.lua_gettable(L, lua.LUA_REGISTRYINDEX);
    const ptr = lua.lua_touserdata(L, -1);
    luaPop(L, 1);
    return @ptrCast(@alignCast(ptr.?));
}

fn requireLoadConfig(L: *lua.lua_State, engine: *LuaJitEngine) *Config {
    return engine.current_load_config orelse {
        _ = raiseLuaError(L, "configuration cannot be modified outside top-level loading", .{});
        unreachable;
    };
}

fn luaPop(L: *lua.lua_State, n: c_int) void {
    lua.lua_settop(L, -n - 1);
}

fn luaToSlice(L: *lua.lua_State, idx: c_int) ?[]const u8 {
    if (lua.lua_type(L, idx) != lua.LUA_TSTRING) return null;
    var len: usize = 0;
    const ptr = lua.lua_tolstring(L, idx, &len);
    if (ptr == null) return null;
    return ptr[0..len];
}

fn luaPushSlice(L: *lua.lua_State, s: []const u8) void {
    lua.lua_pushlstring(L, s.ptr, s.len);
}

fn raiseLuaError(L: *lua.lua_State, comptime fmt: []const u8, args: anytype) c_int {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "script error";
    luaPushSlice(L, msg);
    return lua.lua_error(L);
}

fn copyErrorMsg(error_buf: []u8, msg: []const u8) []const u8 {
    if (error_buf.len == 0) return "";
    const n = @min(error_buf.len, msg.len);
    @memcpy(error_buf[0..n], msg[0..n]);
    return error_buf[0..n];
}

/// Copies the Lua error message at the top of the stack into `gpa` memory.
fn dupLuaError(L: *lua.lua_State, gpa: std.mem.Allocator) ScriptError![]u8 {
    var len: usize = 0;
    const ptr = lua.lua_tolstring(L, -1, &len);
    const text = if (ptr != null) ptr[0..len] else "unknown lua error";
    return gpa.dupe(u8, text);
}

/// Converts the Lua value at `idx` to an `EvalValue`, copying strings.
fn dupEvalValue(L: *lua.lua_State, gpa: std.mem.Allocator, idx: c_int) ScriptError!EvalValue {
    switch (lua.lua_type(L, idx)) {
        lua.LUA_TNIL => return .nil_value,
        lua.LUA_TBOOLEAN => return .{ .boolean = lua.lua_toboolean(L, idx) != 0 },
        lua.LUA_TNUMBER => {
            const value = lua.lua_tonumber(L, idx);
            if (std.math.isNan(value)) {
                return .{ .string = try gpa.dupe(u8, "nan") };
            }
            if (std.math.isInf(value)) {
                return .{ .string = try gpa.dupe(u8, if (value > 0) "inf" else "-inf") };
            }
            return .{ .number = value };
        },
        lua.LUA_TSTRING => {
            const text = luaToSlice(L, idx) orelse "";
            return .{ .string = try gpa.dupe(u8, text) };
        },
        else => {
            // Tables, functions and userdata: use Lua's tostring().
            lua.lua_getfield(L, lua.LUA_GLOBALSINDEX, "tostring");
            lua.lua_pushvalue(L, idx);
            if (lua.lua_pcall(L, 1, 1, 0) != 0) {
                luaPop(L, 1);
                return error.ScriptExecutionFailed;
            }
            const text = luaToSlice(L, -1) orelse "";
            const duped = try gpa.dupe(u8, text);
            luaPop(L, 1);
            return .{ .string = duped };
        },
    }
}

fn popLuaError(L: *lua.lua_State, error_buf: []u8) []const u8 {
    const raw = blk: {
        var len: usize = 0;
        const ptr = lua.lua_tolstring(L, -1, &len);
        if (ptr == null) break :blk "unknown lua error";
        break :blk ptr[0..len];
    };
    const copied = copyErrorMsg(error_buf, raw);
    luaPop(L, 1);
    return copied;
}

fn pushIntField(L: *lua.lua_State, name: [:0]const u8, value: i32) void {
    lua.lua_pushinteger(L, value);
    lua.lua_setfield(L, -2, name.ptr);
}

fn pushNumberField(L: *lua.lua_State, name: [:0]const u8, value: f32) void {
    lua.lua_pushnumber(L, @floatCast(value));
    lua.lua_setfield(L, -2, name.ptr);
}

/// Pushes `{ x, y, width, height }` for the layout callback's `area` argument.
fn pushAreaTable(L: *lua.lua_State, area: Rect) void {
    lua.lua_createtable(L, 0, 4);
    pushIntField(L, "x", area.x);
    pushIntField(L, "y", area.y);
    pushIntField(L, "width", area.width);
    pushIntField(L, "height", area.height);
}

/// Pushes the `windows` argument: an array of `{ app_id, title, floating }`.
fn pushWindowsTable(L: *lua.lua_State, windows: []const WindowInfo) void {
    lua.lua_createtable(L, @intCast(windows.len), 0);
    for (windows, 0..) |window, i| {
        lua.lua_createtable(L, 0, 3);
        luaPushSlice(L, window.app_id);
        lua.lua_setfield(L, -2, "app_id");
        luaPushSlice(L, window.title);
        lua.lua_setfield(L, -2, "title");
        lua.lua_pushboolean(L, @intFromBool(window.floating));
        lua.lua_setfield(L, -2, "floating");
        lua.lua_rawseti(L, -2, @intCast(i + 1));
    }
}

/// Pushes the `opts` argument: `{ gaps_in, gaps_out, master_ratio, master_count }`.
fn pushLayoutOptionsTable(L: *lua.lua_State, opts: LayoutOptions) void {
    lua.lua_createtable(L, 0, 4);
    pushIntField(L, "gaps_in", opts.gaps_in);
    pushIntField(L, "gaps_out", opts.gaps_out);
    pushNumberField(L, "master_ratio", opts.master_ratio);
    pushIntField(L, "master_count", @intCast(opts.master_count));
}

/// Pushes `{ layout, workspace, window = { app_id, title, floating, fullscreen, maximized } }`
/// for the `sand.focus_follows_mouse` callback.
fn pushFocusContextTable(
    L: *lua.lua_State,
    layout_name: []const u8,
    workspace_id: u32,
    win_info: FocusWindowInfo,
) void {
    lua.lua_createtable(L, 0, 3);

    luaPushSlice(L, layout_name);
    lua.lua_setfield(L, -2, "layout");

    lua.lua_pushinteger(L, @intCast(workspace_id));
    lua.lua_setfield(L, -2, "workspace");

    lua.lua_createtable(L, 0, 5);
    luaPushSlice(L, win_info.app_id);
    lua.lua_setfield(L, -2, "app_id");
    luaPushSlice(L, win_info.title);
    lua.lua_setfield(L, -2, "title");
    lua.lua_pushboolean(L, @intFromBool(win_info.floating));
    lua.lua_setfield(L, -2, "floating");
    lua.lua_pushboolean(L, @intFromBool(win_info.fullscreen));
    lua.lua_setfield(L, -2, "fullscreen");
    lua.lua_pushboolean(L, @intFromBool(win_info.maximized));
    lua.lua_setfield(L, -2, "maximized");
    lua.lua_setfield(L, -2, "window");
}

fn readLayoutNumber(L: *lua.lua_State, table_idx: c_int, key: [:0]const u8) ?f64 {
    lua.lua_pushstring(L, key.ptr);
    lua.lua_rawget(L, table_idx);
    defer luaPop(L, 1);

    if (lua.lua_type(L, -1) != lua.LUA_TNUMBER) return null;
    const value = lua.lua_tonumber(L, -1);
    if (std.math.isNan(value) or std.math.isInf(value)) return null;
    return value;
}

fn layoutNumberToI32(value: f64) ?i32 {
    if (value < -2_000_000_000.0 or value > 2_000_000_000.0) return null;
    return @intFromFloat(@round(value));
}

/// Validates one rect table returned from a custom layout.
fn readLayoutRect(L: *lua.lua_State, table_idx: c_int) ?Rect {
    if (lua.lua_type(L, table_idx) != lua.LUA_TTABLE) return null;

    const x = layoutNumberToI32(readLayoutNumber(L, table_idx, "x") orelse return null) orelse return null;
    const y = layoutNumberToI32(readLayoutNumber(L, table_idx, "y") orelse return null) orelse return null;
    const width = layoutNumberToI32(readLayoutNumber(L, table_idx, "width") orelse return null) orelse return null;
    const height = layoutNumberToI32(readLayoutNumber(L, table_idx, "height") orelse return null) orelse return null;
    if (width < 0 or height < 0) return null;

    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn readIntegerArg(L: *lua.lua_State, idx: c_int) ?i64 {
    if (lua.lua_type(L, idx) != lua.LUA_TNUMBER) return null;
    const value = lua.lua_tonumber(L, idx);
    if (std.math.isNan(value) or std.math.isInf(value)) return null;
    if (value != @trunc(value)) return null;
    if (value < -2_000_000_000.0 or value > 2_000_000_000.0) return null;
    return @intFromFloat(value);
}

fn readWorkspaceArg(L: *lua.lua_State) ?u32 {
    const raw = readIntegerArg(L, 1) orelse return null;
    if (raw < 1 or raw > @as(i64, @intCast(workspace_mod.MAX_WORKSPACES))) return null;
    return @intCast(raw);
}

fn luaTraceback(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const msg = lua.lua_tolstring(state, 1, null);
    if (msg != null) {
        lua.lua_getfield(state, lua.LUA_GLOBALSINDEX, "debug");
        if (lua.lua_type(state, -1) == lua.LUA_TTABLE) {
            lua.lua_getfield(state, -1, "traceback");
            if (lua.lua_type(state, -1) == lua.LUA_TFUNCTION) {
                lua.lua_pushvalue(state, 1);
                lua.lua_pushinteger(state, 2);
                lua.lua_call(state, 2, 1);
                return 1;
            }
            luaPop(state, 1);
        }
        luaPop(state, 1);
    }
    return 1;
}

fn pushTracebackHandler(L: *lua.lua_State) c_int {
    lua.lua_pushcclosure(L, luaTraceback, 0);
    return lua.lua_gettop(L);
}

// ============================================================================
// `sand` metatable & `sand.setup`
// ============================================================================

fn luaSandIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const key = luaToSlice(state, 2) orelse {
        lua.lua_pushnil(state);
        return 1;
    };

    if (std.mem.eql(u8, key, "style")) {
        lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, engine.style_proxy_ref);
        return 1;
    }
    if (std.mem.eql(u8, key, "animations")) {
        lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, engine.animations_proxy_ref);
        return 1;
    }
    if (std.mem.eql(u8, key, "layout")) {
        if (engine.current_load_config) |cfg| {
            luaPushSlice(state, cfg.layout.default_layout);
        } else {
            luaPushSlice(state, "dwindle");
        }
        return 1;
    }
    if (std.mem.eql(u8, key, "focus_follows_mouse")) {
        if (engine.current_load_config) |cfg| {
            switch (cfg.focus_follows_mouse) {
                .disabled => lua.lua_pushboolean(state, 0),
                .always => lua.lua_pushboolean(state, 1),
                .custom => |ref| lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, ref.id),
            }
        } else {
            lua.lua_pushnil(state);
        }
        return 1;
    }

    lua.lua_pushnil(state);
    return 1;
}

fn luaSandNewIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const key = luaToSlice(state, 2) orelse {
        lua.lua_rawset(state, 1);
        return 0;
    };

    if (std.mem.eql(u8, key, "style")) {
        const cfg = requireLoadConfig(state, engine);
        applyStyleTable(state, engine, cfg, 3);
        return 0;
    }
    if (std.mem.eql(u8, key, "animations")) {
        const cfg = requireLoadConfig(state, engine);
        applyAnimationsTable(state, engine, cfg, 3);
        return 0;
    }
    if (std.mem.eql(u8, key, "layout")) {
        const cfg = requireLoadConfig(state, engine);
        applyLayoutName(state, cfg, 3);
        return 0;
    }
    if (std.mem.eql(u8, key, "xwayland")) {
        const cfg = requireLoadConfig(state, engine);
        applyXwaylandConfig(state, cfg, 3);
        return 0;
    }
    if (std.mem.eql(u8, key, "focus_follows_mouse")) {
        const cfg = requireLoadConfig(state, engine);
        applyFocusFollowsMouse(state, cfg, 3);
        return 0;
    }
    if (std.mem.eql(u8, key, "decoration")) {
        const cfg = requireLoadConfig(state, engine);
        applyDecorationConfig(state, cfg, 3);
        return 0;
    }

    lua.lua_rawset(state, 1);
    return 0;
}

fn luaStyleProxyIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, engine.style_values_ref);
    lua.lua_pushvalue(state, 2);
    lua.lua_rawget(state, -2);
    return 1;
}

fn luaStyleProxyNewIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);
    const key = luaToSlice(state, 2) orelse return raiseLuaError(state, "style key must be a string", .{});

    applyStyleField(state, cfg, key, 3);

    lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, engine.style_values_ref);
    lua.lua_pushvalue(state, 2);
    lua.lua_pushvalue(state, 3);
    lua.lua_rawset(state, -3);
    luaPop(state, 1);
    return 0;
}

fn luaAnimationsProxyIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, engine.animations_values_ref);
    lua.lua_pushvalue(state, 2);
    lua.lua_rawget(state, -2);
    return 1;
}

fn luaAnimationsProxyNewIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);
    const key = luaToSlice(state, 2) orelse return raiseLuaError(state, "animations key must be a string", .{});

    applyAnimationField(state, cfg, key, 3);

    lua.lua_rawgeti(state, lua.LUA_REGISTRYINDEX, engine.animations_values_ref);
    lua.lua_pushvalue(state, 2);
    lua.lua_pushvalue(state, 3);
    lua.lua_rawset(state, -3);
    luaPop(state, 1);
    return 0;
}

fn luaSandSetup(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);

    if (lua.lua_type(state, 1) != lua.LUA_TTABLE) {
        return raiseLuaError(state, "sand.setup expects a table", .{});
    }

    lua.lua_getfield(state, 1, "style");
    if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
        applyStyleTable(state, engine, cfg, lua.lua_gettop(state));
    }
    luaPop(state, 1);

    lua.lua_getfield(state, 1, "animations");
    if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
        applyAnimationsTable(state, engine, cfg, lua.lua_gettop(state));
    }
    luaPop(state, 1);

    lua.lua_getfield(state, 1, "layout");
    if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
        applyLayoutName(state, cfg, lua.lua_gettop(state));
    }
    luaPop(state, 1);

    lua.lua_getfield(state, 1, "focus_follows_mouse");
    if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
        applyFocusFollowsMouse(state, cfg, lua.lua_gettop(state));
    }
    luaPop(state, 1);

    lua.lua_getfield(state, 1, "decoration");
    if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
        applyDecorationConfig(state, cfg, lua.lua_gettop(state));
    }
    luaPop(state, 1);

    return 0;
}

// ============================================================================
// Style / Animation / Layout Parsers
// ============================================================================

fn applyLayoutName(L: *lua.lua_State, cfg: *Config, idx: c_int) void {
    const name = luaToSlice(L, idx) orelse {
        _ = raiseLuaError(L, "sand.layout must be a string", .{});
        return;
    };
    if (name.len == 0) {
        _ = raiseLuaError(L, "sand.layout cannot be empty", .{});
        return;
    }
    cfg.layout.setDefaultLayout(cfg.gpa, name) catch {
        _ = raiseLuaError(L, "out of memory setting layout", .{});
    };
}

/// Parses `sand.focus_follows_mouse = false | true | nil | function(ctx)`.
fn applyFocusFollowsMouse(L: *lua.lua_State, cfg: *Config, idx: c_int) void {
    switch (lua.lua_type(L, idx)) {
        lua.LUA_TNIL => {
            if (cfg.focus_follows_mouse == .custom) {
                lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, cfg.focus_follows_mouse.custom.id);
            }
            cfg.focus_follows_mouse = .disabled;
        },
        lua.LUA_TBOOLEAN => {
            if (cfg.focus_follows_mouse == .custom) {
                lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, cfg.focus_follows_mouse.custom.id);
            }
            cfg.focus_follows_mouse = if (lua.lua_toboolean(L, idx) != 0) .always else .disabled;
        },
        lua.LUA_TFUNCTION => {
            lua.lua_pushvalue(L, idx);
            const ref_id = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);
            if (cfg.focus_follows_mouse == .custom) {
                lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, cfg.focus_follows_mouse.custom.id);
            }
            cfg.focus_follows_mouse = .{ .custom = .{ .id = ref_id } };
        },
        else => {
            _ = raiseLuaError(L, "sand.focus_follows_mouse must be a boolean, function, or nil", .{});
        },
    }
}

fn readOptionalNonNegInset(L: *lua.lua_State, table_idx: c_int, key: [:0]const u8) ?i32 {
    lua.lua_getfield(L, table_idx, key.ptr);
    defer luaPop(L, 1);
    const t = lua.lua_type(L, -1);
    if (t == lua.LUA_TNIL) return 0;
    if (t != lua.LUA_TNUMBER) return null;
    const v = lua.lua_tonumber(L, -1);
    if (std.math.isNan(v) or std.math.isInf(v) or v < 0.0 or v > 10000.0) return null;
    return @intFromFloat(@round(v));
}

fn applyDecorationConfig(L: *lua.lua_State, cfg: *Config, idx: c_int) void {
    const kind = lua.lua_type(L, idx);
    if (kind == lua.LUA_TNIL or (kind == lua.LUA_TBOOLEAN and lua.lua_toboolean(L, idx) == 0)) {
        if (cfg.decoration.insets == .callback) {
            lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, cfg.decoration.insets.callback.id);
        }
        if (cfg.decoration.draw) |ref| {
            lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, ref.id);
        }
        cfg.decoration = .{};
        return;
    }
    if (kind != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "sand.decoration must be a table, false, or nil", .{});
        return;
    }

    const abs_idx = toAbsIndex(L, idx);

    lua.lua_getfield(L, abs_idx, "enabled");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.decoration.enabled = readBool(L, -1, "decoration.enabled");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "insets");
    switch (lua.lua_type(L, -1)) {
        lua.LUA_TNIL => {},
        lua.LUA_TTABLE => {
            const tbl_idx = lua.lua_gettop(L);
            const top = readInsetsTableField(L, tbl_idx, "top");
            const right = readInsetsTableField(L, tbl_idx, "right");
            const bottom = readInsetsTableField(L, tbl_idx, "bottom");
            const left = readInsetsTableField(L, tbl_idx, "left");
            if (cfg.decoration.insets == .callback) {
                lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, cfg.decoration.insets.callback.id);
            }
            cfg.decoration.insets = .{ .fixed = .{
                .top = top,
                .right = right,
                .bottom = bottom,
                .left = left,
            } };
        },
        lua.LUA_TFUNCTION => {
            const ref_id = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);
            if (cfg.decoration.insets == .callback) {
                lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, cfg.decoration.insets.callback.id);
            }
            cfg.decoration.insets = .{ .callback = .{ .id = ref_id } };
            lua.lua_pushnil(L); // compensate pop below
        },
        else => {
            luaPop(L, 1);
            _ = raiseLuaError(L, "decoration.insets must be a table or function", .{});
            return;
        },
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "draw");
    switch (lua.lua_type(L, -1)) {
        lua.LUA_TNIL => {},
        lua.LUA_TFUNCTION => {
            const ref_id = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);
            if (cfg.decoration.draw) |old_ref| {
                lua.luaL_unref(L, lua.LUA_REGISTRYINDEX, old_ref.id);
            }
            cfg.decoration.draw = .{ .id = ref_id };
            lua.lua_pushnil(L); // compensate pop below
        },
        else => {
            luaPop(L, 1);
            _ = raiseLuaError(L, "decoration.draw must be a function", .{});
            return;
        },
    }
    luaPop(L, 1);
}

fn readInsetsTableField(L: *lua.lua_State, table_idx: c_int, key: [:0]const u8) i32 {
    lua.lua_getfield(L, table_idx, key.ptr);
    defer luaPop(L, 1);
    if (lua.lua_type(L, -1) == lua.LUA_TNIL) return 0;
    return readNonNegInt(L, -1, key);
}

/// Parses `sand.xwayland = true` / `false` / `{ enabled, binary, display }`.
fn applyXwaylandConfig(L: *lua.lua_State, cfg: *Config, idx: c_int) void {
    const kind = lua.lua_type(L, idx);
    if (kind == lua.LUA_TBOOLEAN) {
        cfg.xwayland.enabled = lua.lua_toboolean(L, idx) != 0;
        cfg.xwayland.resetBinary(cfg.gpa);
        cfg.xwayland.setDisplay(cfg.gpa, null) catch {
            _ = raiseLuaError(L, "out of memory resetting xwayland display", .{});
        };
        return;
    }
    if (kind == lua.LUA_TNIL) {
        cfg.xwayland.deinit(cfg.gpa);
        return;
    }
    if (kind != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "sand.xwayland must be a boolean or table", .{});
        return;
    }

    const abs_idx = toAbsIndex(L, idx);

    lua.lua_getfield(L, abs_idx, "enabled");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.xwayland.enabled = readBool(L, -1, "xwayland.enabled");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "binary");
    switch (lua.lua_type(L, -1)) {
        lua.LUA_TNIL => {},
        lua.LUA_TSTRING => {
            const value = luaToSlice(L, -1) orelse "";
            if (value.len == 0) {
                luaPop(L, 1);
                _ = raiseLuaError(L, "xwayland.binary cannot be empty", .{});
                return;
            }
            cfg.xwayland.setBinary(cfg.gpa, value) catch {
                luaPop(L, 1);
                _ = raiseLuaError(L, "out of memory setting xwayland.binary", .{});
                return;
            };
        },
        else => {
            luaPop(L, 1);
            _ = raiseLuaError(L, "xwayland.binary must be a string", .{});
            return;
        },
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "display");
    switch (lua.lua_type(L, -1)) {
        lua.LUA_TNIL => {
            cfg.xwayland.setDisplay(cfg.gpa, null) catch {
                luaPop(L, 1);
                _ = raiseLuaError(L, "out of memory setting xwayland.display", .{});
                return;
            };
        },
        lua.LUA_TSTRING => {
            const value = luaToSlice(L, -1) orelse "";
            if (xwayland_mod.parseDisplayNumber(value) == null) {
                luaPop(L, 1);
                _ = raiseLuaError(L, "xwayland.display must look like ':0'", .{});
                return;
            }
            cfg.xwayland.setDisplay(cfg.gpa, value) catch {
                luaPop(L, 1);
                _ = raiseLuaError(L, "out of memory setting xwayland.display", .{});
                return;
            };
        },
        else => {
            luaPop(L, 1);
            _ = raiseLuaError(L, "xwayland.display must be a string or nil", .{});
            return;
        },
    }
    luaPop(L, 1);
}

fn applyStyleTable(L: *lua.lua_State, engine: *LuaJitEngine, cfg: *Config, table_idx: c_int) void {
    if (lua.lua_type(L, table_idx) != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "sand.style must be a table", .{});
        return;
    }

    const abs_idx = toAbsIndex(L, table_idx);
    lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, engine.style_values_ref);
    const backing_idx = lua.lua_gettop(L);

    lua.lua_pushnil(L);
    while (lua.lua_next(L, abs_idx) != 0) {
        const key = luaToSlice(L, -2) orelse {
            luaPop(L, 3);
            _ = raiseLuaError(L, "sand.style keys must be strings", .{});
            return;
        };
        applyStyleField(L, cfg, key, lua.lua_gettop(L));

        lua.lua_pushvalue(L, -2);
        lua.lua_pushvalue(L, -2);
        lua.lua_rawset(L, backing_idx);
        luaPop(L, 1); // pop value, keep key for lua_next
    }
    luaPop(L, 1); // pop backing table
}

fn applyStyleField(L: *lua.lua_State, cfg: *Config, key: []const u8, val_idx: c_int) void {
    if (std.mem.eql(u8, key, "gaps_in")) {
        cfg.style.gaps_in = readNonNegInt(L, val_idx, "style.gaps_in");
    } else if (std.mem.eql(u8, key, "gaps_out")) {
        cfg.style.gaps_out = readNonNegInt(L, val_idx, "style.gaps_out");
    } else if (std.mem.eql(u8, key, "border_width")) {
        cfg.style.border_width = readNonNegInt(L, val_idx, "style.border_width");
    } else if (std.mem.eql(u8, key, "border_radius")) {
        cfg.style.border_radius = readNonNegFloat(L, val_idx, "style.border_radius");
    } else if (std.mem.eql(u8, key, "background")) {
        cfg.style.background = readBorderColor(L, val_idx, "style.background");
    } else if (std.mem.eql(u8, key, "border_active")) {
        cfg.style.border_active = readBorderColor(L, val_idx, "style.border_active");
    } else if (std.mem.eql(u8, key, "border_inactive")) {
        cfg.style.border_inactive = readBorderColor(L, val_idx, "style.border_inactive");
    } else if (std.mem.eql(u8, key, "opacity_active")) {
        cfg.style.opacity_active = readUnitFloat(L, val_idx, "style.opacity_active");
    } else if (std.mem.eql(u8, key, "opacity_inactive")) {
        cfg.style.opacity_inactive = readUnitFloat(L, val_idx, "style.opacity_inactive");
    } else if (std.mem.eql(u8, key, "blur")) {
        applyBlurTable(L, cfg, val_idx);
    } else if (std.mem.eql(u8, key, "shadow")) {
        applyShadowTable(L, cfg, val_idx);
    } else if (std.mem.eql(u8, key, "custom_shader")) {
        const val_type = lua.lua_type(L, val_idx);
        if (val_type == lua.LUA_TNIL) {
            cfg.style.setCustomShader(cfg.gpa, null) catch {
                _ = raiseLuaError(L, "out of memory clearing style.custom_shader", .{});
            };
        } else if (val_type == lua.LUA_TSTRING) {
            const src = luaToSlice(L, val_idx).?;
            cfg.style.setCustomShader(cfg.gpa, src) catch {
                _ = raiseLuaError(L, "out of memory setting style.custom_shader", .{});
            };
        } else {
            _ = raiseLuaError(L, "style.custom_shader must be a string or nil", .{});
        }
    }
}

fn applyBlurTable(L: *lua.lua_State, cfg: *Config, table_idx: c_int) void {
    if (lua.lua_type(L, table_idx) != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "style.blur must be a table", .{});
        return;
    }
    const abs_idx = toAbsIndex(L, table_idx);

    lua.lua_getfield(L, abs_idx, "enabled");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.blur.enabled = readBool(L, -1, "style.blur.enabled");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "radius");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.blur.radius = readNonNegFloat(L, -1, "style.blur.radius");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "passes");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.blur.passes = @intCast(readNonNegInt(L, -1, "style.blur.passes"));
    }
    luaPop(L, 1);
}

fn applyShadowTable(L: *lua.lua_State, cfg: *Config, table_idx: c_int) void {
    if (lua.lua_type(L, table_idx) != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "style.shadow must be a table", .{});
        return;
    }
    const abs_idx = toAbsIndex(L, table_idx);

    lua.lua_getfield(L, abs_idx, "enabled");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.shadow.enabled = readBool(L, -1, "style.shadow.enabled");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "range");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.shadow.range = readNonNegFloat(L, -1, "style.shadow.range");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "offset_x");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.shadow.offset_x = readFloat(L, -1, "style.shadow.offset_x");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "offset_y");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.shadow.offset_y = readFloat(L, -1, "style.shadow.offset_y");
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "color");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        cfg.style.shadow.color = readColor(L, -1, "style.shadow.color");
    }
    luaPop(L, 1);
}

fn applyAnimationsTable(L: *lua.lua_State, engine: *LuaJitEngine, cfg: *Config, table_idx: c_int) void {
    if (lua.lua_type(L, table_idx) != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "sand.animations must be a table", .{});
        return;
    }

    const abs_idx = toAbsIndex(L, table_idx);
    lua.lua_rawgeti(L, lua.LUA_REGISTRYINDEX, engine.animations_values_ref);
    const backing_idx = lua.lua_gettop(L);

    lua.lua_pushnil(L);
    while (lua.lua_next(L, abs_idx) != 0) {
        const key = luaToSlice(L, -2) orelse {
            luaPop(L, 3);
            _ = raiseLuaError(L, "sand.animations keys must be strings", .{});
            return;
        };
        applyAnimationField(L, cfg, key, lua.lua_gettop(L));

        lua.lua_pushvalue(L, -2);
        lua.lua_pushvalue(L, -2);
        lua.lua_rawset(L, backing_idx);
        luaPop(L, 1);
    }
    luaPop(L, 1);
}

fn applyAnimationField(L: *lua.lua_State, cfg: *Config, key: []const u8, val_idx: c_int) void {
    if (std.mem.eql(u8, key, "enabled")) {
        cfg.animations.enabled = readBool(L, val_idx, "animations.enabled");
    } else if (std.mem.eql(u8, key, "duration_ms")) {
        cfg.animations.duration_ms = @intCast(readNonNegInt(L, val_idx, "animations.duration_ms"));
    } else if (std.mem.eql(u8, key, "easing")) {
        const t = lua.lua_type(L, val_idx);
        if (t == lua.LUA_TSTRING) {
            const name = luaToSlice(L, val_idx).?;
            const builtin = BuiltinEasing.fromString(name) orelse {
                _ = raiseLuaError(L, "unknown animation easing '{s}'", .{name});
                return;
            };
            cfg.animations.easing = .{ .builtin = builtin };
        } else if (t == lua.LUA_TFUNCTION) {
            lua.lua_pushvalue(L, val_idx);
            const ref_id = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);
            cfg.animations.easing = .{ .custom = .{ .id = ref_id } };
        } else {
            _ = raiseLuaError(L, "animations.easing must be a string or function", .{});
        }
    }
}

fn readBool(L: *lua.lua_State, idx: c_int, field: []const u8) bool {
    if (lua.lua_type(L, idx) != lua.LUA_TBOOLEAN) {
        _ = raiseLuaError(L, "{s} must be a boolean", .{field});
        unreachable;
    }
    return lua.lua_toboolean(L, idx) != 0;
}

fn readFloat(L: *lua.lua_State, idx: c_int, field: []const u8) f32 {
    if (lua.lua_type(L, idx) != lua.LUA_TNUMBER) {
        _ = raiseLuaError(L, "{s} must be a number", .{field});
        unreachable;
    }
    const v = lua.lua_tonumber(L, idx);
    if (std.math.isNan(v) or std.math.isInf(v)) {
        _ = raiseLuaError(L, "{s} must be a finite number", .{field});
        unreachable;
    }
    return @floatCast(v);
}

fn readNonNegFloat(L: *lua.lua_State, idx: c_int, field: []const u8) f32 {
    const v = readFloat(L, idx, field);
    if (v < 0.0) {
        _ = raiseLuaError(L, "{s} must be >= 0", .{field});
        unreachable;
    }
    return v;
}

fn readUnitFloat(L: *lua.lua_State, idx: c_int, field: []const u8) f32 {
    const v = readFloat(L, idx, field);
    if (v < 0.0 or v > 1.0) {
        _ = raiseLuaError(L, "{s} must be between 0.0 and 1.0", .{field});
        unreachable;
    }
    return v;
}

fn readNonNegInt(L: *lua.lua_State, idx: c_int, field: []const u8) i32 {
    if (lua.lua_type(L, idx) != lua.LUA_TNUMBER) {
        _ = raiseLuaError(L, "{s} must be an integer", .{field});
        unreachable;
    }
    const v = lua.lua_tonumber(L, idx);
    if (std.math.isNan(v) or v < 0.0 or v > @as(f64, @floatFromInt(std.math.maxInt(i32)))) {
        _ = raiseLuaError(L, "{s} must be a non-negative 32-bit integer", .{field});
        unreachable;
    }
    return @intFromFloat(v);
}

fn readColor(L: *lua.lua_State, idx: c_int, field: []const u8) Color {
    const s = luaToSlice(L, idx) orelse {
        _ = raiseLuaError(L, "{s} must be a hex color string (#rrggbb or #rrggbbaa)", .{field});
        unreachable;
    };
    return Color.fromHex(s) catch {
        _ = raiseLuaError(L, "{s} has invalid hex color '{s}'", .{ field, s });
        unreachable;
    };
}

fn readBorderColor(L: *lua.lua_State, idx: c_int, field: []const u8) BorderColor {
    const t = lua.lua_type(L, idx);
    if (t == lua.LUA_TSTRING) {
        return .{ .solid = readColor(L, idx, field) };
    }
    if (t != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "{s} must be a hex string or gradient table", .{field});
        unreachable;
    }

    const abs_idx = toAbsIndex(L, idx);
    var angle_deg: f32 = 0.0;

    lua.lua_getfield(L, abs_idx, "angle_deg");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        angle_deg = readFloat(L, -1, field);
    }
    luaPop(L, 1);

    lua.lua_getfield(L, abs_idx, "angle");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        angle_deg = readFloat(L, -1, field);
    }
    luaPop(L, 1);

    // Support both `{ colors = { c1, c2 }, angle = ... }` and `{ c1, c2, angle = ... }`.
    lua.lua_getfield(L, abs_idx, "colors");
    const has_colors_field = lua.lua_type(L, -1) != lua.LUA_TNIL;
    if (has_colors_field) {
        if (lua.lua_type(L, -1) != lua.LUA_TTABLE) {
            luaPop(L, 1);
            _ = raiseLuaError(L, "{s}.colors must be a 2-element table", .{field});
            unreachable;
        }
        const colors_idx = lua.lua_gettop(L);
        const c1 = readArrayColor(L, colors_idx, 1, field);
        const c2 = readArrayColor(L, colors_idx, 2, field);
        luaPop(L, 1);
        return .{ .gradient = .{ .colors = .{ c1, c2 }, .angle_deg = angle_deg } };
    }
    luaPop(L, 1);

    const c1 = readArrayColor(L, abs_idx, 1, field);
    const c2 = readArrayColor(L, abs_idx, 2, field);
    return .{ .gradient = .{ .colors = .{ c1, c2 }, .angle_deg = angle_deg } };
}

fn readArrayColor(L: *lua.lua_State, table_idx: c_int, index: c_int, field: []const u8) Color {
    lua.lua_rawgeti(L, table_idx, index);
    defer luaPop(L, 1);
    return readColor(L, -1, field);
}

fn toAbsIndex(L: *lua.lua_State, idx: c_int) c_int {
    if (idx > 0 or idx <= lua.LUA_REGISTRYINDEX) return idx;
    return lua.lua_gettop(L) + idx + 1;
}

// ============================================================================
// `sand.bind`, `sand.on`, `sand.register_layout`
// ============================================================================

fn luaSandBind(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);

    const mods = parseLuaMods(state, 1);

    const key_name = luaToSlice(state, 2) orelse {
        return raiseLuaError(state, "sand.bind arg #2 (key) must be a string", .{});
    };
    const keysym = config_mod.parseKeysym(key_name) catch {
        return raiseLuaError(state, "sand.bind unknown keysym '{s}'", .{key_name});
    };

    if (lua.lua_type(state, 3) != lua.LUA_TFUNCTION) {
        return raiseLuaError(state, "sand.bind arg #3 (callback) must be a function", .{});
    }
    lua.lua_pushvalue(state, 3);
    const ref_id = lua.luaL_ref(state, lua.LUA_REGISTRYINDEX);

    cfg.addKeybind(mods, keysym, .{ .script_callback = .{ .id = ref_id } }) catch {
        lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, ref_id);
        return raiseLuaError(state, "out of memory registering keybind", .{});
    };
    return 0;
}

fn parseLuaMods(L: *lua.lua_State, idx: c_int) u32 {
    const t = lua.lua_type(L, idx);
    if (t == lua.LUA_TSTRING) {
        const s = luaToSlice(L, idx).?;
        return config_mod.parseModifierString(s) catch {
            _ = raiseLuaError(L, "unknown modifier in '{s}'", .{s});
            unreachable;
        };
    }
    if (t == lua.LUA_TTABLE) {
        const abs_idx = toAbsIndex(L, idx);
        const len = lua.lua_objlen(L, abs_idx);
        var mask: u32 = 0;
        var i: usize = 1;
        while (i <= len) : (i += 1) {
            lua.lua_rawgeti(L, abs_idx, @intCast(i));
            const s = luaToSlice(L, -1) orelse {
                luaPop(L, 1);
                _ = raiseLuaError(L, "modifier table entries must be strings", .{});
                unreachable;
            };
            const bit = config_mod.parseModifierToken(s) catch {
                luaPop(L, 1);
                _ = raiseLuaError(L, "unknown modifier '{s}'", .{s});
                unreachable;
            };
            luaPop(L, 1);
            mask |= bit;
        }
        return mask;
    }
    _ = raiseLuaError(L, "sand.bind arg #1 (mods) must be a string or table", .{});
    unreachable;
}

fn luaSandOn(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);

    const event_name = luaToSlice(state, 1) orelse {
        return raiseLuaError(state, "sand.on arg #1 (event) must be a string", .{});
    };
    const event = HookEvent.fromString(event_name) orelse {
        return raiseLuaError(state, "sand.on unknown event '{s}'", .{event_name});
    };

    if (lua.lua_type(state, 2) != lua.LUA_TFUNCTION) {
        return raiseLuaError(state, "sand.on arg #2 (callback) must be a function", .{});
    }
    lua.lua_pushvalue(state, 2);
    const ref_id = lua.luaL_ref(state, lua.LUA_REGISTRYINDEX);

    cfg.hooks.add(cfg.gpa, event, .{ .id = ref_id }) catch {
        lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, ref_id);
        return raiseLuaError(state, "out of memory registering event hook", .{});
    };
    return 0;
}

fn luaSandRegisterLayout(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);

    const name = luaToSlice(state, 1) orelse {
        return raiseLuaError(state, "sand.register_layout arg #1 (name) must be a string", .{});
    };
    if (name.len == 0) {
        return raiseLuaError(state, "sand.register_layout name cannot be empty", .{});
    }
    if (lua.lua_type(state, 2) != lua.LUA_TFUNCTION) {
        return raiseLuaError(state, "sand.register_layout arg #2 (fn) must be a function", .{});
    }

    lua.lua_pushvalue(state, 2);
    const ref_id = lua.luaL_ref(state, lua.LUA_REGISTRYINDEX);

    cfg.layout.registerCustom(cfg.gpa, name, .{ .id = ref_id }) catch {
        lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, ref_id);
        return raiseLuaError(state, "out of memory registering custom layout", .{});
    };
    return 0;
}

fn luaSandRegisterShader(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const cfg = requireLoadConfig(state, engine);

    const name = luaToSlice(state, 1) orelse {
        return raiseLuaError(state, "sand.register_shader arg #1 (name) must be a string", .{});
    };
    if (name.len == 0) {
        return raiseLuaError(state, "sand.register_shader name cannot be empty", .{});
    }
    const source = luaToSlice(state, 2) orelse {
        return raiseLuaError(state, "sand.register_shader arg #2 (glsl_src) must be a string", .{});
    };

    cfg.registerShader(name, source) catch {
        return raiseLuaError(state, "out of memory registering shader", .{});
    };
    return 0;
}

// ============================================================================
// Built-in Actions & Window Userdata
// ============================================================================

fn luaSandQuit(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.quit();
    return 0;
}

fn luaSandReload(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.reload();
    return 0;
}

fn luaSandFocusNext(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.focusNext();
    return 0;
}

fn luaSandFocusPrev(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.focusPrev();
    return 0;
}

fn luaSandCloseFocused(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.closeFocused();
    return 0;
}

// ============================================================================
// Phase 3: Layout & Workspace Actions
// ============================================================================

fn luaSandSetLayout(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);

    const name = luaToSlice(state, 1) orelse {
        return raiseLuaError(state, "sand.set_layout expects a layout name string", .{});
    };
    if (name.len == 0) {
        return raiseLuaError(state, "sand.set_layout name cannot be empty", .{});
    }
    engine.host.setLayout(name);
    return 0;
}

fn luaSandCycleLayout(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.cycleLayout();
    return 0;
}

fn luaSandWorkspace(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);

    const workspace = readWorkspaceArg(state) orelse {
        return raiseLuaError(state, "sand.workspace expects an integer between 1 and 9", .{});
    };
    engine.host.switchWorkspace(workspace);
    return 0;
}

fn luaSandMoveToWorkspace(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);

    const workspace = readWorkspaceArg(state) orelse {
        return raiseLuaError(state, "sand.move_to_workspace expects an integer between 1 and 9", .{});
    };
    engine.host.moveToWorkspace(workspace);
    return 0;
}

fn luaSandAdjustMasterRatio(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);

    if (lua.lua_type(state, 1) != lua.LUA_TNUMBER) {
        return raiseLuaError(state, "sand.adjust_master_ratio expects a number", .{});
    }
    const raw = lua.lua_tonumber(state, 1);
    if (std.math.isNan(raw) or std.math.isInf(raw)) {
        return raiseLuaError(state, "sand.adjust_master_ratio delta must be finite", .{});
    }
    engine.host.adjustMasterRatio(@floatCast(raw));
    return 0;
}

fn luaSandAdjustMasterCount(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);

    const raw = readIntegerArg(state, 1) orelse {
        return raiseLuaError(state, "sand.adjust_master_count expects an integer", .{});
    };
    const delta: i32 = @intCast(std.math.clamp(
        raw,
        @as(i64, std.math.minInt(i32)),
        @as(i64, std.math.maxInt(i32)),
    ));
    engine.host.adjustMasterCount(delta);
    return 0;
}

fn luaSandSwapNext(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.swapNext();
    return 0;
}

fn luaSandSwapPrev(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.swapPrev();
    return 0;
}

fn luaSandSwapMaster(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.swapMaster();
    return 0;
}

fn luaSandToggleFloating(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.toggleFloating();
    return 0;
}

fn luaSandToggleFullscreen(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.toggleFullscreen();
    return 0;
}

fn luaSandToggleMaximized(L: ?*lua.lua_State) callconv(.c) c_int {
    const engine = getEngine(L.?);
    engine.host.toggleMaximized();
    return 0;
}

fn luaSandGetLayout(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    luaPushSlice(state, engine.host.getLayout());
    return 1;
}

fn luaSandGetWorkspace(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    lua.lua_pushinteger(state, @intCast(engine.host.getWorkspace()));
    return 1;
}

fn luaSandSetenv(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);

    const key = luaToSlice(state, 1) orelse {
        return raiseLuaError(state, "sand.setenv expects a variable name string", .{});
    };
    if (key.len == 0) {
        return raiseLuaError(state, "sand.setenv variable name cannot be empty", .{});
    }

    const value: ?[]const u8 = switch (lua.lua_type(state, 2)) {
        lua.LUA_TNIL => null,
        lua.LUA_TSTRING => luaToSlice(state, 2),
        else => return raiseLuaError(state, "sand.setenv value must be a string or nil", .{}),
    };
    engine.host.setenv(key, value);
    return 0;
}

fn luaSandSpawn(L: ?*lua.lua_State) callconv(.c) c_int {
    return spawnCommand(L.?, .spawn);
}

fn luaSandSpawnOnce(L: ?*lua.lua_State) callconv(.c) c_int {
    return spawnCommand(L.?, .spawn_once);
}

const SpawnMode = enum { spawn, spawn_once };

fn spawnCommand(state: *lua.lua_State, mode: SpawnMode) c_int {
    const engine = getEngine(state);

    const t = lua.lua_type(state, 1);
    if (t == lua.LUA_TSTRING) {
        const cmd = luaToSlice(state, 1).?;
        switch (mode) {
            .spawn => engine.host.spawnShell(cmd),
            .spawn_once => engine.host.spawnOnceShell(cmd),
        }
        return 0;
    }
    if (t == lua.LUA_TTABLE) {
        const len = lua.lua_objlen(state, 1);
        if (len == 0) {
            return raiseLuaError(state, "sand.spawn command table cannot be empty", .{});
        }
        const argv = engine.gpa.alloc([]const u8, len) catch {
            return raiseLuaError(state, "out of memory in sand.spawn", .{});
        };
        defer engine.gpa.free(argv);

        var valid = true;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            lua.lua_rawgeti(state, 1, @intCast(i + 1));
            const arg = luaToSlice(state, -1);
            luaPop(state, 1);
            if (arg) |s| {
                argv[i] = s;
            } else {
                valid = false;
                break;
            }
        }
        if (!valid) {
            return raiseLuaError(state, "sand.spawn table entries must all be strings", .{});
        }
        switch (mode) {
            .spawn => engine.host.spawnArgv(argv),
            .spawn_once => engine.host.spawnOnceArgv(argv),
        }
        return 0;
    }

    return raiseLuaError(state, "sand.spawn expects a command string or table", .{});
}

fn pushWindowUserdata(L: *lua.lua_State, window_id: u64) void {
    const raw = lua.lua_newuserdata(L, @sizeOf(WinUserdata));
    const ud: *WinUserdata = @ptrCast(@alignCast(raw.?));
    ud.id = window_id;

    lua.lua_getfield(L, lua.LUA_REGISTRYINDEX, WINDOW_METATABLE.ptr);
    _ = lua.lua_setmetatable(L, -2);
}

fn checkWindowUserdata(L: *lua.lua_State, idx: c_int) *WinUserdata {
    const raw = lua.luaL_checkudata(L, idx, WINDOW_METATABLE.ptr);
    return @ptrCast(@alignCast(raw.?));
}

fn luaWindowIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    const key = luaToSlice(state, 2) orelse {
        lua.lua_pushnil(state);
        return 1;
    };

    if (std.mem.eql(u8, key, "app_id")) {
        luaPushSlice(state, engine.host.getWindowAppId(ud.id));
        return 1;
    }
    if (std.mem.eql(u8, key, "title")) {
        luaPushSlice(state, engine.host.getWindowTitle(ud.id));
        return 1;
    }
    if (std.mem.eql(u8, key, "focused")) {
        lua.lua_pushboolean(state, @intFromBool(engine.host.isWindowFocused(ud.id)));
        return 1;
    }
    if (std.mem.eql(u8, key, "floating")) {
        lua.lua_pushboolean(state, @intFromBool(engine.host.isWindowFloating(ud.id)));
        return 1;
    }
    if (std.mem.eql(u8, key, "fullscreen")) {
        lua.lua_pushboolean(state, @intFromBool(engine.host.isWindowFullscreen(ud.id)));
        return 1;
    }
    if (std.mem.eql(u8, key, "maximized")) {
        lua.lua_pushboolean(state, @intFromBool(engine.host.isWindowMaximized(ud.id)));
        return 1;
    }
    if (std.mem.eql(u8, key, "workspace")) {
        lua.lua_pushinteger(state, @intCast(engine.host.getWindowWorkspace(ud.id)));
        return 1;
    }
    if (std.mem.eql(u8, key, "id")) {
        lua.lua_pushnumber(state, @floatFromInt(ud.id));
        return 1;
    }
    if (std.mem.eql(u8, key, "close")) {
        lua.lua_pushcclosure(state, luaWindowClose, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "set_opacity")) {
        lua.lua_pushcclosure(state, luaWindowSetOpacity, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "set_floating")) {
        lua.lua_pushcclosure(state, luaWindowSetFloating, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "set_fullscreen")) {
        lua.lua_pushcclosure(state, luaWindowSetFullscreen, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "set_maximized")) {
        lua.lua_pushcclosure(state, luaWindowSetMaximized, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "toggle_floating")) {
        lua.lua_pushcclosure(state, luaWindowToggleFloating, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "toggle_fullscreen")) {
        lua.lua_pushcclosure(state, luaWindowToggleFullscreen, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "toggle_maximized")) {
        lua.lua_pushcclosure(state, luaWindowToggleMaximized, 0);
        return 1;
    }

    lua.lua_pushnil(state);
    return 1;
}

fn luaWindowClose(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    engine.host.closeWindow(ud.id);
    return 0;
}

fn luaWindowSetOpacity(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    if (lua.lua_type(state, 2) != lua.LUA_TNUMBER) {
        return raiseLuaError(state, "win:set_opacity expects a number", .{});
    }
    const raw_alpha = lua.lua_tonumber(state, 2);
    if (std.math.isNan(raw_alpha)) {
        return raiseLuaError(state, "win:set_opacity alpha cannot be NaN", .{});
    }
    const alpha: f32 = @floatCast(std.math.clamp(raw_alpha, 0.0, 1.0));
    engine.host.setWindowOpacity(ud.id, alpha);
    return 0;
}

fn luaWindowSetFloating(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    if (lua.lua_type(state, 2) != lua.LUA_TBOOLEAN) {
        return raiseLuaError(state, "win:set_floating expects a boolean", .{});
    }
    engine.host.setWindowFloating(ud.id, lua.lua_toboolean(state, 2) != 0);
    return 0;
}

fn luaWindowSetFullscreen(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    if (lua.lua_type(state, 2) != lua.LUA_TBOOLEAN) {
        return raiseLuaError(state, "win:set_fullscreen expects a boolean", .{});
    }
    engine.host.setWindowFullscreen(ud.id, lua.lua_toboolean(state, 2) != 0);
    return 0;
}

fn luaWindowSetMaximized(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    if (lua.lua_type(state, 2) != lua.LUA_TBOOLEAN) {
        return raiseLuaError(state, "win:set_maximized expects a boolean", .{});
    }
    engine.host.setWindowMaximized(ud.id, lua.lua_toboolean(state, 2) != 0);
    return 0;
}

fn luaWindowToggleFloating(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    engine.host.toggleWindowFloating(ud.id);
    return 0;
}

fn luaWindowToggleFullscreen(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    engine.host.toggleWindowFullscreen(ud.id);
    return 0;
}

fn luaWindowToggleMaximized(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const engine = getEngine(state);
    const ud = checkWindowUserdata(state, 1);
    engine.host.toggleWindowMaximized(ud.id);
    return 0;
}

// ============================================================================
// Decoration UI Userdata & Draw Commands
// ============================================================================

fn pushUiUserdata(
    L: *lua.lua_State,
    builder: *DrawBuilder,
    w: i32,
    h: i32,
    insets: Insets,
) *UiUserdata {
    const raw = lua.lua_newuserdata(L, @sizeOf(UiUserdata));
    const ud: *UiUserdata = @ptrCast(@alignCast(raw.?));
    ud.* = .{
        .builder = builder,
        .w = w,
        .h = h,
        .insets = insets,
    };
    lua.lua_getfield(L, lua.LUA_REGISTRYINDEX, UI_METATABLE.ptr);
    _ = lua.lua_setmetatable(L, -2);
    return ud;
}

fn checkActiveUi(L: *lua.lua_State, idx: c_int) struct { ud: *UiUserdata, builder: *DrawBuilder } {
    const raw = lua.luaL_checkudata(L, idx, UI_METATABLE.ptr);
    const ud: *UiUserdata = @ptrCast(@alignCast(raw.?));
    const builder = ud.builder orelse {
        _ = raiseLuaError(L, "decoration ui object is only valid during draw()", .{});
        unreachable;
    };
    if (!builder.active) {
        _ = raiseLuaError(L, "decoration ui object is only valid during draw()", .{});
        unreachable;
    }
    return .{ .ud = ud, .builder = builder };
}

fn luaUiIndex(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const ctx = checkActiveUi(state, 1);
    const key = luaToSlice(state, 2) orelse {
        lua.lua_pushnil(state);
        return 1;
    };

    if (std.mem.eql(u8, key, "w")) {
        lua.lua_pushinteger(state, ctx.ud.w);
        return 1;
    }
    if (std.mem.eql(u8, key, "h")) {
        lua.lua_pushinteger(state, ctx.ud.h);
        return 1;
    }
    if (std.mem.eql(u8, key, "insets")) {
        lua.lua_createtable(state, 0, 4);
        pushIntField(state, "top", ctx.ud.insets.top);
        pushIntField(state, "right", ctx.ud.insets.right);
        pushIntField(state, "bottom", ctx.ud.insets.bottom);
        pushIntField(state, "left", ctx.ud.insets.left);
        return 1;
    }
    if (std.mem.eql(u8, key, "hovered")) {
        if (ctx.builder.hovered) |h| {
            luaPushSlice(state, h);
        } else {
            lua.lua_pushnil(state);
        }
        return 1;
    }
    if (std.mem.eql(u8, key, "pressed")) {
        if (ctx.builder.pressed) |p| {
            luaPushSlice(state, p);
        } else {
            lua.lua_pushnil(state);
        }
        return 1;
    }
    if (std.mem.eql(u8, key, "blur")) {
        lua.lua_pushcclosure(state, luaUiBlur, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "rect")) {
        lua.lua_pushcclosure(state, luaUiRect, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "border")) {
        lua.lua_pushcclosure(state, luaUiBorder, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "line")) {
        lua.lua_pushcclosure(state, luaUiLine, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "shader")) {
        lua.lua_pushcclosure(state, luaUiShader, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "text")) {
        lua.lua_pushcclosure(state, luaUiText, 0);
        return 1;
    }
    if (std.mem.eql(u8, key, "hit")) {
        lua.lua_pushcclosure(state, luaUiHit, 0);
        return 1;
    }

    lua.lua_pushnil(state);
    return 1;
}

fn optOptsTable(L: *lua.lua_State, idx: c_int, method_name: []const u8) ?c_int {
    const top = lua.lua_gettop(L);
    if (idx > top) return null;
    const t = lua.lua_type(L, idx);
    if (t == lua.LUA_TNIL) return null;
    if (t != lua.LUA_TTABLE) {
        _ = raiseLuaError(L, "{s} opts must be a table", .{method_name});
        unreachable;
    }
    return idx;
}

fn readOptNonNegFloat(L: *lua.lua_State, tbl: ?c_int, key: [:0]const u8, default: f32) f32 {
    const t = tbl orelse return default;
    lua.lua_getfield(L, t, key.ptr);
    defer luaPop(L, 1);
    if (lua.lua_type(L, -1) == lua.LUA_TNIL) return default;
    return readNonNegFloat(L, -1, key);
}

fn readOptBool(L: *lua.lua_State, tbl: ?c_int, key: [:0]const u8, default: bool) bool {
    const t = tbl orelse return default;
    lua.lua_getfield(L, t, key.ptr);
    defer luaPop(L, 1);
    if (lua.lua_type(L, -1) == lua.LUA_TNIL) return default;
    return readBool(L, -1, key);
}

fn readOptColor(L: *lua.lua_State, tbl: ?c_int, key: [:0]const u8, default: Color) Color {
    const t = tbl orelse return default;
    lua.lua_getfield(L, t, key.ptr);
    defer luaPop(L, 1);
    if (lua.lua_type(L, -1) == lua.LUA_TNIL) return default;
    return readColor(L, -1, key);
}

fn readOptFill(L: *lua.lua_State, tbl: ?c_int, default: BorderColor) BorderColor {
    const t = tbl orelse return default;
    lua.lua_getfield(L, t, "gradient");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        const res = readBorderColor(L, -1, "gradient");
        luaPop(L, 1);
        return res;
    }
    luaPop(L, 1);

    lua.lua_getfield(L, t, "color");
    if (lua.lua_type(L, -1) != lua.LUA_TNIL) {
        const res = readBorderColor(L, -1, "color");
        luaPop(L, 1);
        return res;
    }
    luaPop(L, 1);
    return default;
}

fn luaUiBlur(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const x = readFloat(state, 2, "ui:blur x");
    const y = readFloat(state, 3, "ui:blur y");
    const w = readFloat(state, 4, "ui:blur w");
    const h = readFloat(state, 5, "ui:blur h");
    const opts = optOptsTable(state, 6, "ui:blur");

    const radius = readOptNonNegFloat(state, opts, "radius", 8.0);
    var passes: u32 = 2;
    if (opts) |t| {
        lua.lua_getfield(state, t, "passes");
        if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
            passes = @intCast(readNonNegInt(state, -1, "passes"));
        }
        luaPop(state, 1);
    }

    builder.cmds.append(builder.gpa, .{
        .blur = .{
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .radius = radius,
            .passes = passes,
        },
    }) catch return raiseLuaError(state, "out of memory in ui:blur", .{});
    return 0;
}

fn luaUiRect(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const x = readFloat(state, 2, "ui:rect x");
    const y = readFloat(state, 3, "ui:rect y");
    const w = readFloat(state, 4, "ui:rect w");
    const h = readFloat(state, 5, "ui:rect h");
    const opts = optOptsTable(state, 6, "ui:rect");

    const radius = readOptNonNegFloat(state, opts, "radius", 0.0);
    const fill = readOptFill(state, opts, .{ .solid = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.0 } });

    builder.cmds.append(builder.gpa, .{
        .rect = .{
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .radius = radius,
            .fill = fill,
        },
    }) catch return raiseLuaError(state, "out of memory in ui:rect", .{});
    return 0;
}

fn luaUiBorder(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const x = readFloat(state, 2, "ui:border x");
    const y = readFloat(state, 3, "ui:border y");
    const w = readFloat(state, 4, "ui:border w");
    const h = readFloat(state, 5, "ui:border h");
    const opts = optOptsTable(state, 6, "ui:border");

    const width = readOptNonNegFloat(state, opts, "width", 1.0);
    const radius = readOptNonNegFloat(state, opts, "radius", 0.0);
    const fill = readOptFill(state, opts, .{ .solid = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 } });

    builder.cmds.append(builder.gpa, .{
        .border = .{
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .width = width,
            .radius = radius,
            .fill = fill,
        },
    }) catch return raiseLuaError(state, "out of memory in ui:border", .{});
    return 0;
}

fn luaUiLine(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const x1 = readFloat(state, 2, "ui:line x1");
    const y1 = readFloat(state, 3, "ui:line y1");
    const x2 = readFloat(state, 4, "ui:line x2");
    const y2 = readFloat(state, 5, "ui:line y2");
    const opts = optOptsTable(state, 6, "ui:line");

    const thickness = readOptNonNegFloat(state, opts, "thickness", 1.0);
    const color = readOptColor(state, opts, "color", .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 });

    builder.cmds.append(builder.gpa, .{
        .line = .{
            .x1 = x1,
            .y1 = y1,
            .x2 = x2,
            .y2 = y2,
            .thickness = thickness,
            .color = color,
        },
    }) catch return raiseLuaError(state, "out of memory in ui:line", .{});
    return 0;
}

fn luaUiShader(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const name = luaToSlice(state, 2) orelse {
        return raiseLuaError(state, "ui:shader arg #1 (name) must be a string", .{});
    };
    const x = readFloat(state, 3, "ui:shader x");
    const y = readFloat(state, 4, "ui:shader y");
    const w = readFloat(state, 5, "ui:shader w");
    const h = readFloat(state, 6, "ui:shader h");
    const opts = optOptsTable(state, 7, "ui:shader");

    const radius = readOptNonNegFloat(state, opts, "radius", 0.0);
    var params = [4]f32{ 0.0, 0.0, 0.0, 0.0 };
    if (opts) |t| {
        lua.lua_getfield(state, t, "params");
        const pt = lua.lua_type(state, -1);
        if (pt == lua.LUA_TTABLE) {
            const ptbl = lua.lua_gettop(state);
            var i: usize = 0;
            while (i < 4) : (i += 1) {
                lua.lua_rawgeti(state, ptbl, @intCast(i + 1));
                if (lua.lua_type(state, -1) != lua.LUA_TNIL) {
                    params[i] = readFloat(state, -1, "shader.params");
                }
                luaPop(state, 1);
            }
        } else if (pt != lua.LUA_TNIL) {
            luaPop(state, 1);
            return raiseLuaError(state, "ui:shader opts.params must be a table", .{});
        }
        luaPop(state, 1);
    }

    const duped_name = builder.gpa.dupe(u8, name) catch {
        return raiseLuaError(state, "out of memory in ui:shader", .{});
    };
    errdefer builder.gpa.free(duped_name);

    builder.cmds.append(builder.gpa, .{
        .shader = .{
            .name = duped_name,
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .radius = radius,
            .params = params,
        },
    }) catch return raiseLuaError(state, "out of memory in ui:shader", .{});
    return 0;
}

fn luaUiText(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const text = luaToSlice(state, 2) orelse {
        return raiseLuaError(state, "ui:text arg #1 (str) must be a string", .{});
    };
    const x = readFloat(state, 3, "ui:text x");
    const y = readFloat(state, 4, "ui:text y");
    const opts = optOptsTable(state, 5, "ui:text");

    const max_w = readOptNonNegFloat(state, opts, "max_w", 0.0);
    const color = readOptColor(state, opts, "color", .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 });
    const shadow = readOptBool(state, opts, "shadow", false);
    const shadow_color = readOptColor(state, opts, "shadow_color", .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.6 });
    const scale = readOptNonNegFloat(state, opts, "scale", 1.0);

    const duped_text = builder.gpa.dupe(u8, text) catch {
        return raiseLuaError(state, "out of memory in ui:text", .{});
    };
    errdefer builder.gpa.free(duped_text);

    builder.cmds.append(builder.gpa, .{
        .text = .{
            .text = duped_text,
            .x = x,
            .y = y,
            .max_w = max_w,
            .color = color,
            .shadow = shadow,
            .shadow_color = shadow_color,
            .scale = scale,
        },
    }) catch return raiseLuaError(state, "out of memory in ui:text", .{});
    return 0;
}

fn readOptionalCallbackField(
    L: *lua.lua_State,
    tbl: ?c_int,
    key: [:0]const u8,
) ?CallbackRef {
    const t = tbl orelse return null;
    lua.lua_getfield(L, t, key.ptr);
    const vt = lua.lua_type(L, -1);
    if (vt == lua.LUA_TNIL) {
        luaPop(L, 1);
        return null;
    }
    if (vt != lua.LUA_TFUNCTION) {
        luaPop(L, 1);
        _ = raiseLuaError(L, "ui:hit opts.{s} must be a function", .{key});
        unreachable;
    }
    const ref_id = lua.luaL_ref(L, lua.LUA_REGISTRYINDEX);
    return .{ .id = ref_id };
}

fn luaUiHit(L: ?*lua.lua_State) callconv(.c) c_int {
    const state = L.?;
    const builder = checkActiveUi(state, 1).builder;
    const id = luaToSlice(state, 2) orelse {
        return raiseLuaError(state, "ui:hit arg #1 (id) must be a string", .{});
    };
    if (id.len == 0) {
        return raiseLuaError(state, "ui:hit id cannot be empty", .{});
    }
    const x = readFloat(state, 3, "ui:hit x");
    const y = readFloat(state, 4, "ui:hit y");
    const w = readFloat(state, 5, "ui:hit w");
    const h = readFloat(state, 6, "ui:hit h");
    const opts = optOptsTable(state, 7, "ui:hit");

    const drag = readOptBool(state, opts, "drag", false);
    const on_click = readOptionalCallbackField(state, opts, "on_click");
    errdefer if (on_click) |ref| lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, ref.id);
    const on_double_click = readOptionalCallbackField(state, opts, "on_double_click");
    errdefer if (on_double_click) |ref| lua.luaL_unref(state, lua.LUA_REGISTRYINDEX, ref.id);

    const duped_id = builder.gpa.dupe(u8, id) catch {
        return raiseLuaError(state, "out of memory in ui:hit", .{});
    };
    errdefer builder.gpa.free(duped_id);

    builder.hits.append(builder.gpa, .{
        .id = duped_id,
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .drag = drag,
        .on_click = on_click,
        .on_double_click = on_double_click,
    }) catch return raiseLuaError(state, "out of memory in ui:hit", .{});
    return 0;
}
