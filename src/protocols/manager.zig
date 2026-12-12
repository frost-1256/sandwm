//! Unified Wayland protocol coordinator.
//!
//! Splits protocol ownership cleanly into display/output, shell/capture,
//! session-lock, and input-extension submodules while keeping `Server` focused
//! on compositor policy and tiling.

const c = @import("../c.zig").c;
const display_mod = @import("display.zig");
const input_ext_mod = @import("input_ext.zig");
const server_mod = @import("../server.zig");
const session_lock_mod = @import("session_lock.zig");
const shell_mod = @import("shell.zig");
const toplevel_mod = @import("../toplevel.zig");

const Server = server_mod.Server;
const Toplevel = toplevel_mod.Toplevel;

pub const ForeignToplevel = shell_mod.ForeignToplevel;
pub const LockSurface = session_lock_mod.LockSurface;
pub const LockHit = session_lock_mod.Hit;

pub const ProtocolManager = struct {
    display: display_mod.DisplayProtocols = undefined,
    shell: shell_mod.ShellProtocols = undefined,
    session_lock: session_lock_mod.SessionLock = undefined,
    input_ext: input_ext_mod.InputExtProtocols = undefined,
    initialized: bool = false,

    /// Initializes all protocol managers in-place on `self` so wl_listener
    /// pointers remain pinned to their fields inside `Server`.
    pub fn init(self: *ProtocolManager, server: *Server) !void {
        self.display.init(server);
        errdefer self.display.deinit();

        self.shell.init(server);
        errdefer self.shell.deinit();

        try self.session_lock.init(server);
        errdefer self.session_lock.deinit();

        self.input_ext.init(server);
        self.initialized = true;
    }

    pub fn deinit(self: *ProtocolManager) void {
        if (!self.initialized) return;
        self.input_ext.deinit();
        self.session_lock.deinit();
        self.shell.deinit();
        self.display.deinit();
        self.initialized = false;
    }

    pub fn onOutputAdded(self: *ProtocolManager, wlr_output: *c.wlr_output) void {
        if (!self.initialized) return;
        self.shell.onOutputAdded(wlr_output);
        self.display.updateOutputConfig();
        self.session_lock.onOutputLayoutChanged();
    }

    pub fn onOutputRemoved(self: *ProtocolManager, wlr_output: *c.wlr_output) void {
        if (!self.initialized) return;
        self.shell.onOutputRemoved(wlr_output);
        self.display.updateOutputConfig();
        self.session_lock.onOutputLayoutChanged();
    }

    pub fn onOutputLayoutChanged(self: *ProtocolManager) void {
        if (!self.initialized) return;
        self.display.updateOutputConfig();
        self.session_lock.onOutputLayoutChanged();
    }

    pub fn onToplevelMap(self: *ProtocolManager, t: *Toplevel) void {
        if (!self.initialized) return;
        self.shell.onToplevelMap(t);
        self.input_ext.refreshIdleInhibited();
    }

    pub fn onToplevelUnmapOrDestroy(self: *ProtocolManager, t: *Toplevel) void {
        if (!self.initialized) return;
        self.shell.onToplevelUnmapOrDestroy(t);
        self.input_ext.refreshIdleInhibited();
    }

    pub fn onToplevelMetaChanged(self: *ProtocolManager, t: *Toplevel) void {
        if (!self.initialized) return;
        self.shell.onToplevelMetaChanged(t);
    }

    pub fn onToplevelFocusChanged(self: *ProtocolManager, prev: ?*Toplevel, next: ?*Toplevel) void {
        if (!self.initialized) return;
        self.shell.onToplevelFocusChanged(prev, next);
    }

    pub fn syncToplevelOutput(self: *ProtocolManager, t: *Toplevel) void {
        if (!self.initialized) return;
        self.shell.syncToplevelOutput(t);
    }

    pub fn onWorkspaceSwitched(self: *ProtocolManager, active_ws: u32) void {
        if (!self.initialized) return;
        self.shell.syncWorkspaces(active_ws);
        self.input_ext.refreshIdleInhibited();
    }

    pub fn applyInitialDecoration(self: *ProtocolManager, xdg_toplevel: *c.wlr_xdg_toplevel) void {
        if (!self.initialized) return;
        self.display.applyInitialDecoration(xdg_toplevel);
    }

    pub fn isLocked(self: *const ProtocolManager) bool {
        if (!self.initialized) return false;
        return self.session_lock.isLocked();
    }

    pub fn lockHitTest(self: *const ProtocolManager, lx: f64, ly: f64) ?LockHit {
        if (!self.initialized) return null;
        return self.session_lock.hitTest(lx, ly);
    }

    pub fn lockSurfaces(self: *const ProtocolManager) []const *LockSurface {
        if (!self.initialized) return &.{};
        return self.session_lock.surfaces.items;
    }

    pub fn notifyIdleActivity(self: *ProtocolManager) void {
        if (!self.initialized) return;
        self.input_ext.notifyActivity();
    }

    pub fn refreshIdleInhibited(self: *ProtocolManager) void {
        if (!self.initialized) return;
        self.input_ext.refreshIdleInhibited();
    }

    pub fn sendRelativeMotion(
        self: *ProtocolManager,
        time_msec: u32,
        dx: f64,
        dy: f64,
        unaccel_dx: f64,
        unaccel_dy: f64,
    ) void {
        if (!self.initialized) return;
        self.input_ext.sendRelativeMotion(time_msec, dx, dy, unaccel_dx, unaccel_dy);
    }

    pub fn filterPointerMotion(self: *ProtocolManager, dx: *f64, dy: *f64) bool {
        if (!self.initialized) return true;
        return self.input_ext.filterPointerMotion(dx, dy);
    }

    pub fn isPointerLocked(self: *const ProtocolManager) bool {
        if (!self.initialized) return false;
        return self.input_ext.isPointerLocked();
    }

    pub fn onPointerFocusChanged(self: *ProtocolManager, surface: ?*c.wlr_surface, sx: f64, sy: f64) void {
        if (!self.initialized) return;
        self.input_ext.onPointerFocusChanged(surface, sx, sy);
    }

    pub fn onKeyboardFocusChanged(self: *ProtocolManager, surface: ?*c.wlr_surface) void {
        if (!self.initialized) return;
        self.input_ext.onKeyboardFocusChanged(surface);
    }

    pub fn isShortcutsInhibited(self: *const ProtocolManager) bool {
        if (!self.initialized) return false;
        return self.input_ext.isShortcutsInhibited();
    }
};
