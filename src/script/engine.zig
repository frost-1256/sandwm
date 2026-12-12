//! Runtime-agnostic script engine interface.
//!
//! The compositor core (`server.zig`, `input.zig`, `toplevel.zig`, `config.zig`)
//! interacts with scripting solely through `ScriptEngine` and `HostApi`, with
//! zero direct dependency on LuaJIT or any specific scripting runtime.

const std = @import("std");
const config_mod = @import("../config.zig");
const decoration_mod = @import("../decoration.zig");
const layout_types = @import("../layout/types.zig");
const Config = config_mod.Config;
const Insets = config_mod.Insets;
const DrawCmd = decoration_mod.DrawCmd;
const HitRegion = decoration_mod.HitRegion;
const Rect = layout_types.Rect;
const WindowInfo = layout_types.WindowInfo;
const LayoutOptions = layout_types.Options;

/// Opaque handle referencing a callback function stored inside a ScriptEngine.
pub const CallbackRef = struct {
    id: i32,
};

/// Window metadata passed to Lua `focus_follows_mouse` callbacks.
pub const FocusWindowInfo = struct {
    app_id: []const u8 = "",
    title: []const u8 = "",
    floating: bool = false,
    fullscreen: bool = false,
    maximized: bool = false,
};

pub const HookEvent = enum {
    window_open,
    window_close,
    window_focus,
    config_reload,

    pub fn fromString(name: []const u8) ?HookEvent {
        if (std.mem.eql(u8, name, "window_open")) return .window_open;
        if (std.mem.eql(u8, name, "window_close")) return .window_close;
        if (std.mem.eql(u8, name, "window_focus")) return .window_focus;
        if (std.mem.eql(u8, name, "config_reload")) return .config_reload;
        return null;
    }
};

pub const LogLevel = enum {
    err,
    warn,
    info,
    debug,
};

pub const ScriptError = error{
    ScriptExecutionFailed,
    InvalidReturnValue,
    OutOfMemory,
};

/// Result of evaluating arbitrary Lua code through the IPC `eval` command.
/// String payloads are allocated with the allocator passed to `eval` and must
/// be released with `deinit`.
pub const EvalValue = union(enum) {
    nil_value,
    boolean: bool,
    number: f64,
    string: []u8,
};

pub const EvalResult = union(enum) {
    ok: EvalValue,
    err: []u8,

    pub fn deinit(self: EvalResult, gpa: std.mem.Allocator) void {
        switch (self) {
            .ok => |value| switch (value) {
                .string => |text| gpa.free(text),
                else => {},
            },
            .err => |message| gpa.free(message),
        }
    }
};

pub const LoadResult = union(enum) {
    ok,
    err: []const u8,
};

/// Compositor operations exposed to the script engine.
pub const HostApi = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        quit: *const fn (ctx: *anyopaque) void,
        reload: *const fn (ctx: *anyopaque) void,
        spawnShell: *const fn (ctx: *anyopaque, cmd: []const u8) void,
        spawnArgv: *const fn (ctx: *anyopaque, argv: []const []const u8) void,
        spawnOnceShell: *const fn (ctx: *anyopaque, cmd: []const u8) void,
        spawnOnceArgv: *const fn (ctx: *anyopaque, argv: []const []const u8) void,
        setenv: *const fn (ctx: *anyopaque, key: []const u8, value: ?[]const u8) void,
        focusNext: *const fn (ctx: *anyopaque) void,
        focusPrev: *const fn (ctx: *anyopaque) void,
        closeFocused: *const fn (ctx: *anyopaque) void,
        getWindowAppId: *const fn (ctx: *anyopaque, window_id: u64) []const u8,
        getWindowTitle: *const fn (ctx: *anyopaque, window_id: u64) []const u8,
        isWindowFocused: *const fn (ctx: *anyopaque, window_id: u64) bool,
        isWindowFloating: *const fn (ctx: *anyopaque, window_id: u64) bool,
        isWindowFullscreen: *const fn (ctx: *anyopaque, window_id: u64) bool,
        isWindowMaximized: *const fn (ctx: *anyopaque, window_id: u64) bool,
        getWindowWorkspace: *const fn (ctx: *anyopaque, window_id: u64) u32,
        closeWindow: *const fn (ctx: *anyopaque, window_id: u64) void,
        setWindowOpacity: *const fn (ctx: *anyopaque, window_id: u64, alpha: f32) void,
        setWindowFloating: *const fn (ctx: *anyopaque, window_id: u64, floating: bool) void,
        setWindowFullscreen: *const fn (ctx: *anyopaque, window_id: u64, fullscreen: bool) void,
        setWindowMaximized: *const fn (ctx: *anyopaque, window_id: u64, maximized: bool) void,
        toggleWindowFloating: *const fn (ctx: *anyopaque, window_id: u64) void,
        toggleWindowFullscreen: *const fn (ctx: *anyopaque, window_id: u64) void,
        toggleWindowMaximized: *const fn (ctx: *anyopaque, window_id: u64) void,
        toggleFullscreen: *const fn (ctx: *anyopaque) void,
        toggleMaximized: *const fn (ctx: *anyopaque) void,
        log: *const fn (ctx: *anyopaque, level: LogLevel, msg: []const u8) void,

        // Layout / workspace actions (Phase 3).
        setLayout: *const fn (ctx: *anyopaque, name: []const u8) void,
        cycleLayout: *const fn (ctx: *anyopaque) void,
        switchWorkspace: *const fn (ctx: *anyopaque, workspace: u32) void,
        moveToWorkspace: *const fn (ctx: *anyopaque, workspace: u32) void,
        adjustMasterRatio: *const fn (ctx: *anyopaque, delta: f32) void,
        adjustMasterCount: *const fn (ctx: *anyopaque, delta: i32) void,
        swapNext: *const fn (ctx: *anyopaque) void,
        swapPrev: *const fn (ctx: *anyopaque) void,
        swapMaster: *const fn (ctx: *anyopaque) void,
        toggleFloating: *const fn (ctx: *anyopaque) void,
        getLayout: *const fn (ctx: *anyopaque) []const u8,
        getWorkspace: *const fn (ctx: *anyopaque) u32,
    };

    pub fn quit(self: HostApi) void {
        self.vtable.quit(self.ctx);
    }

    pub fn reload(self: HostApi) void {
        self.vtable.reload(self.ctx);
    }

    pub fn spawnShell(self: HostApi, cmd: []const u8) void {
        self.vtable.spawnShell(self.ctx, cmd);
    }

    pub fn spawnArgv(self: HostApi, argv: []const []const u8) void {
        self.vtable.spawnArgv(self.ctx, argv);
    }

    pub fn spawnOnceShell(self: HostApi, cmd: []const u8) void {
        self.vtable.spawnOnceShell(self.ctx, cmd);
    }

    pub fn spawnOnceArgv(self: HostApi, argv: []const []const u8) void {
        self.vtable.spawnOnceArgv(self.ctx, argv);
    }

    pub fn setenv(self: HostApi, key: []const u8, value: ?[]const u8) void {
        self.vtable.setenv(self.ctx, key, value);
    }

    pub fn focusNext(self: HostApi) void {
        self.vtable.focusNext(self.ctx);
    }

    pub fn focusPrev(self: HostApi) void {
        self.vtable.focusPrev(self.ctx);
    }

    pub fn closeFocused(self: HostApi) void {
        self.vtable.closeFocused(self.ctx);
    }

    pub fn getWindowAppId(self: HostApi, window_id: u64) []const u8 {
        return self.vtable.getWindowAppId(self.ctx, window_id);
    }

    pub fn getWindowTitle(self: HostApi, window_id: u64) []const u8 {
        return self.vtable.getWindowTitle(self.ctx, window_id);
    }

    pub fn isWindowFocused(self: HostApi, window_id: u64) bool {
        return self.vtable.isWindowFocused(self.ctx, window_id);
    }

    pub fn isWindowFloating(self: HostApi, window_id: u64) bool {
        return self.vtable.isWindowFloating(self.ctx, window_id);
    }

    pub fn isWindowFullscreen(self: HostApi, window_id: u64) bool {
        return self.vtable.isWindowFullscreen(self.ctx, window_id);
    }

    pub fn isWindowMaximized(self: HostApi, window_id: u64) bool {
        return self.vtable.isWindowMaximized(self.ctx, window_id);
    }

    pub fn getWindowWorkspace(self: HostApi, window_id: u64) u32 {
        return self.vtable.getWindowWorkspace(self.ctx, window_id);
    }

    pub fn closeWindow(self: HostApi, window_id: u64) void {
        self.vtable.closeWindow(self.ctx, window_id);
    }

    pub fn setWindowOpacity(self: HostApi, window_id: u64, alpha: f32) void {
        self.vtable.setWindowOpacity(self.ctx, window_id, alpha);
    }

    pub fn setWindowFloating(self: HostApi, window_id: u64, floating: bool) void {
        self.vtable.setWindowFloating(self.ctx, window_id, floating);
    }

    pub fn setWindowFullscreen(self: HostApi, window_id: u64, fullscreen: bool) void {
        self.vtable.setWindowFullscreen(self.ctx, window_id, fullscreen);
    }

    pub fn setWindowMaximized(self: HostApi, window_id: u64, maximized: bool) void {
        self.vtable.setWindowMaximized(self.ctx, window_id, maximized);
    }

    pub fn toggleWindowFloating(self: HostApi, window_id: u64) void {
        self.vtable.toggleWindowFloating(self.ctx, window_id);
    }

    pub fn toggleWindowFullscreen(self: HostApi, window_id: u64) void {
        self.vtable.toggleWindowFullscreen(self.ctx, window_id);
    }

    pub fn toggleWindowMaximized(self: HostApi, window_id: u64) void {
        self.vtable.toggleWindowMaximized(self.ctx, window_id);
    }

    pub fn toggleFullscreen(self: HostApi) void {
        self.vtable.toggleFullscreen(self.ctx);
    }

    pub fn toggleMaximized(self: HostApi) void {
        self.vtable.toggleMaximized(self.ctx);
    }

    pub fn log(self: HostApi, level: LogLevel, msg: []const u8) void {
        self.vtable.log(self.ctx, level, msg);
    }

    pub fn setLayout(self: HostApi, name: []const u8) void {
        self.vtable.setLayout(self.ctx, name);
    }

    pub fn cycleLayout(self: HostApi) void {
        self.vtable.cycleLayout(self.ctx);
    }

    pub fn switchWorkspace(self: HostApi, workspace: u32) void {
        self.vtable.switchWorkspace(self.ctx, workspace);
    }

    pub fn moveToWorkspace(self: HostApi, workspace: u32) void {
        self.vtable.moveToWorkspace(self.ctx, workspace);
    }

    pub fn adjustMasterRatio(self: HostApi, delta: f32) void {
        self.vtable.adjustMasterRatio(self.ctx, delta);
    }

    pub fn adjustMasterCount(self: HostApi, delta: i32) void {
        self.vtable.adjustMasterCount(self.ctx, delta);
    }

    pub fn swapNext(self: HostApi) void {
        self.vtable.swapNext(self.ctx);
    }

    pub fn swapPrev(self: HostApi) void {
        self.vtable.swapPrev(self.ctx);
    }

    pub fn swapMaster(self: HostApi) void {
        self.vtable.swapMaster(self.ctx);
    }

    pub fn toggleFloating(self: HostApi) void {
        self.vtable.toggleFloating(self.ctx);
    }

    pub fn getLayout(self: HostApi) []const u8 {
        return self.vtable.getLayout(self.ctx);
    }

    pub fn getWorkspace(self: HostApi) u32 {
        return self.vtable.getWorkspace(self.ctx);
    }
};

/// Abstract interface implemented by scripting backends (e.g. `LuaJitEngine`).
pub const ScriptEngine = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        deinit: *const fn (ptr: *anyopaque) void,
        loadFile: *const fn (
            ptr: *anyopaque,
            path: []const u8,
            config: *Config,
            error_buf: []u8,
        ) LoadResult,
        loadString: *const fn (
            ptr: *anyopaque,
            source: []const u8,
            chunk_name: []const u8,
            config: *Config,
            error_buf: []u8,
        ) LoadResult,
        callKeybind: *const fn (ptr: *anyopaque, ref: CallbackRef) ScriptError!void,
        callHook: *const fn (ptr: *anyopaque, ref: CallbackRef, window_id: ?u64) ScriptError!void,
        callEasing: *const fn (ptr: *anyopaque, ref: CallbackRef, t: f32) ScriptError!f32,
        callFocusPolicy: *const fn (
            ptr: *anyopaque,
            ref: CallbackRef,
            layout_name: []const u8,
            workspace_id: u32,
            win_info: FocusWindowInfo,
        ) ScriptError!bool,
        callLayout: *const fn (
            ptr: *anyopaque,
            ref: CallbackRef,
            area: Rect,
            windows: []const WindowInfo,
            opts: LayoutOptions,
            out: []Rect,
        ) ScriptError!usize,
        eval: *const fn (
            ptr: *anyopaque,
            gpa: std.mem.Allocator,
            source: []const u8,
        ) ScriptError!EvalResult,
        unrefCallback: *const fn (ptr: *anyopaque, ref: CallbackRef) void,
        callDecorationInsets: *const fn (
            ptr: *anyopaque,
            ref: CallbackRef,
            window_id: u64,
        ) ScriptError!Insets,
        callDecorationDraw: *const fn (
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
        ) ScriptError!void,
    };

    pub const Factory = *const fn (gpa: std.mem.Allocator, host: HostApi) anyerror!ScriptEngine;

    pub fn deinit(self: ScriptEngine) void {
        self.vtable.deinit(self.ptr);
    }

    pub fn loadFile(
        self: ScriptEngine,
        path: []const u8,
        config: *Config,
        error_buf: []u8,
    ) LoadResult {
        return self.vtable.loadFile(self.ptr, path, config, error_buf);
    }

    pub fn loadString(
        self: ScriptEngine,
        source: []const u8,
        chunk_name: []const u8,
        config: *Config,
        error_buf: []u8,
    ) LoadResult {
        return self.vtable.loadString(self.ptr, source, chunk_name, config, error_buf);
    }

    pub fn callKeybind(self: ScriptEngine, ref: CallbackRef) ScriptError!void {
        return self.vtable.callKeybind(self.ptr, ref);
    }

    pub fn callHook(self: ScriptEngine, ref: CallbackRef, window_id: ?u64) ScriptError!void {
        return self.vtable.callHook(self.ptr, ref, window_id);
    }

    pub fn callEasing(self: ScriptEngine, ref: CallbackRef, t: f32) ScriptError!f32 {
        return self.vtable.callEasing(self.ptr, ref, t);
    }

    /// Evaluates a Lua `focus_follows_mouse` predicate callback.
    pub fn callFocusPolicy(
        self: ScriptEngine,
        ref: CallbackRef,
        layout_name: []const u8,
        workspace_id: u32,
        win_info: FocusWindowInfo,
    ) ScriptError!bool {
        return self.vtable.callFocusPolicy(self.ptr, ref, layout_name, workspace_id, win_info);
    }

    /// Invokes a Lua layout function and fills `out` with the returned
    /// rectangles. Returns the number of rectangles written; implementations
    /// must validate the script result and return `InvalidReturnValue` rather
    /// than trusting it.
    pub fn callLayout(
        self: ScriptEngine,
        ref: CallbackRef,
        area: Rect,
        windows: []const WindowInfo,
        opts: LayoutOptions,
        out: []Rect,
    ) ScriptError!usize {
        return self.vtable.callLayout(self.ptr, ref, area, windows, opts, out);
    }

    /// Evaluates arbitrary code in the live VM (used by `sandctl eval`).
    pub fn eval(
        self: ScriptEngine,
        gpa: std.mem.Allocator,
        source: []const u8,
    ) ScriptError!EvalResult {
        return self.vtable.eval(self.ptr, gpa, source);
    }

    pub fn unrefCallback(self: ScriptEngine, ref: CallbackRef) void {
        self.vtable.unrefCallback(self.ptr, ref);
    }

    pub fn callDecorationInsets(
        self: ScriptEngine,
        ref: CallbackRef,
        window_id: u64,
    ) ScriptError!Insets {
        return self.vtable.callDecorationInsets(self.ptr, ref, window_id);
    }

    pub fn callDecorationDraw(
        self: ScriptEngine,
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
        return self.vtable.callDecorationDraw(
            self.ptr,
            ref,
            window_id,
            w,
            h,
            insets,
            hovered,
            pressed,
            cmds,
            hits,
        );
    }
};
