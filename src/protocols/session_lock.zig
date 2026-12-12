//! ext-session-lock-v1 support (swaylock, hyprlock, Noctalia lock screen).
//!
//! While locked:
//! - A dedicated topmost `lock_tree` (with a solid black backdrop rect) covers
//!   the scene graph in pixman mode, and the GLES2 renderer hides all windows
//!   and normal layer surfaces and renders only mapped lock surfaces.
//! - Keyboard and pointer input are restricted exclusively to lock surfaces.
//! - On unlock, focus is safely restored to the previously focused window.

const std = @import("std");
const c = @import("../c.zig").c;
const server_mod = @import("../server.zig");

const Server = server_mod.Server;
const log = server_mod.log;

pub const LockSurface = struct {
    session_lock: *SessionLock,
    wlr_lock_surface: *c.wlr_session_lock_surface_v1,
    scene_tree: *c.wlr_scene_tree,
    scene_alive: bool = true,
    mapped: bool = false,

    map: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
    scene_destroy: c.wl_listener = undefined,
};

pub const Hit = struct {
    lock_surface: *LockSurface,
    surface: *c.wlr_surface,
    sx: f64,
    sy: f64,
};

pub const SessionLock = struct {
    server: *Server,
    manager: ?*c.wlr_session_lock_manager_v1 = null,
    lock_tree: *c.wlr_scene_tree = undefined,
    lock_bg: ?*c.wlr_scene_rect = null,

    active_lock: ?*c.wlr_session_lock_v1 = null,
    locked: bool = false,
    prev_focused_id: ?u64 = null,

    surfaces: std.ArrayListUnmanaged(*LockSurface) = .{},

    new_lock: c.wl_listener = undefined,
    lock_new_surface: c.wl_listener = undefined,
    lock_unlock: c.wl_listener = undefined,
    lock_destroy: c.wl_listener = undefined,

    pub fn init(self: *SessionLock, server: *Server) !void {
        const lock_tree = c.wlr_scene_tree_create(&server.scene.tree) orelse
            return error.SceneTreeCreateFailed;
        c.wlr_scene_node_set_enabled(&lock_tree.*.node, false);

        self.* = .{
            .server = server,
            .lock_tree = lock_tree,
        };

        self.manager = c.wlr_session_lock_manager_v1_create(server.display);
        if (self.manager) |mgr| {
            self.new_lock.notify = handleNewLock;
            c.wl_signal_add(&mgr.events.new_lock, &self.new_lock);
        }
    }

    pub fn deinit(self: *SessionLock) void {
        while (self.surfaces.items.len > 0) {
            const ls = self.surfaces.items[self.surfaces.items.len - 1];
            self.destroyLockSurfaceRecord(ls);
        }
        self.surfaces.deinit(self.server.gpa);

        if (self.active_lock != null) {
            c.wl_list_remove(&self.lock_new_surface.link);
            c.wl_list_remove(&self.lock_unlock.link);
            c.wl_list_remove(&self.lock_destroy.link);
            self.active_lock = null;
        }
        if (self.manager != null) {
            c.wl_list_remove(&self.new_lock.link);
        }
    }

    pub fn isLocked(self: *const SessionLock) bool {
        return self.locked;
    }

    pub fn hitTest(self: *const SessionLock, lx: f64, ly: f64) ?Hit {
        if (!self.locked) return null;

        var sx: f64 = 0;
        var sy: f64 = 0;
        const node_c = c.wlr_scene_node_at(&self.lock_tree.node, lx, ly, &sx, &sy);
        if (node_c == null) return null;
        const node: *c.wlr_scene_node = @ptrCast(node_c);
        if (node.type != @as(c_uint, @intCast(c.WLR_SCENE_NODE_BUFFER))) return null;

        const scene_buffer_c = c.wlr_scene_buffer_from_node(node);
        if (scene_buffer_c == null) return null;
        const scene_surface_c = c.wlr_scene_surface_try_from_buffer(@ptrCast(scene_buffer_c));
        if (scene_surface_c == null) return null;
        const scene_surface: *c.wlr_scene_surface = @ptrCast(scene_surface_c);

        var tree_ptr = node.parent;
        while (tree_ptr != null) {
            const tree: *c.wlr_scene_tree = @ptrCast(tree_ptr);
            if (tree.node.parent == self.lock_tree) {
                const raw = tree.node.data orelse return null;
                return .{
                    .lock_surface = @ptrCast(@alignCast(raw)),
                    .surface = @ptrCast(scene_surface.surface),
                    .sx = sx,
                    .sy = sy,
                };
            }
            tree_ptr = tree.node.parent;
        }
        return null;
    }

    pub fn onOutputLayoutChanged(self: *SessionLock) void {
        if (!self.locked) return;
        self.updateLockBackground();

        for (self.surfaces.items) |ls| {
            const wlr_out = ls.wlr_lock_surface.output orelse continue;
            var box: c.wlr_box = undefined;
            c.wlr_output_layout_get_box(self.server.output_layout, wlr_out, &box);
            if (c.wlr_box_empty(&box)) continue;

            if (ls.scene_alive) {
                c.wlr_scene_node_set_position(&ls.scene_tree.node, box.x, box.y);
            }
            _ = c.wlr_session_lock_surface_v1_configure(
                ls.wlr_lock_surface,
                @intCast(box.width),
                @intCast(box.height),
            );
        }
        self.server.scheduleAllOutputFrames();
    }

    fn updateLockBackground(self: *SessionLock) void {
        var layout_box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.server.output_layout, null, &layout_box);
        const w: c_int = @max(layout_box.width, 1);
        const h: c_int = @max(layout_box.height, 1);
        const black = [4]f32{ 0.0, 0.0, 0.0, 1.0 };

        if (self.lock_bg) |bg| {
            c.wlr_scene_node_set_position(&bg.*.node, layout_box.x, layout_box.y);
            c.wlr_scene_rect_set_size(bg, w, h);
        } else {
            if (c.wlr_scene_rect_create(self.lock_tree, w, h, &black)) |bg| {
                c.wlr_scene_node_set_position(&bg.*.node, layout_box.x, layout_box.y);
                c.wlr_scene_node_lower_to_bottom(&bg.*.node);
                self.lock_bg = bg;
            }
        }
    }

    fn destroyLockSurfaceRecord(self: *SessionLock, ls: *LockSurface) void {
        c.wl_list_remove(&ls.map.link);
        c.wl_list_remove(&ls.destroy.link);
        if (ls.scene_alive) {
            c.wl_list_remove(&ls.scene_destroy.link);
            ls.scene_tree.node.data = null;
            c.wlr_scene_node_destroy(&ls.scene_tree.node);
            ls.scene_alive = false;
        }
        for (self.surfaces.items, 0..) |item, i| {
            if (item == ls) {
                _ = self.surfaces.orderedRemove(i);
                break;
            }
        }
        self.server.gpa.destroy(ls);
    }

    fn focusFirstMappedSurface(self: *SessionLock) void {
        for (self.surfaces.items) |ls| {
            if (ls.mapped) {
                self.server.notifyKeyboardEnter(ls.wlr_lock_surface.surface);
                return;
            }
        }
        c.wlr_seat_keyboard_clear_focus(self.server.seat);
    }
};

fn handleNewLock(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *SessionLock = @fieldParentPtr("new_lock", listener.?);
    const lock: *c.wlr_session_lock_v1 = @ptrCast(@alignCast(data.?));
    const server = self.server;

    if (self.active_lock != null) {
        log(c.WLR_INFO, "sandwm: rejecting duplicate session lock", .{});
        c.wlr_session_lock_v1_destroy(lock);
        return;
    }

    if (!self.locked) {
        self.prev_focused_id = if (server.focused) |t| t.id else null;
    }

    server.resetCursorMode();
    server.clearFocus();
    c.wlr_seat_pointer_clear_focus(server.seat);

    self.active_lock = lock;
    self.locked = true;

    c.wlr_scene_node_set_enabled(&self.lock_tree.node, true);
    self.updateLockBackground();

    self.lock_new_surface.notify = handleLockNewSurface;
    c.wl_signal_add(&lock.events.new_surface, &self.lock_new_surface);
    self.lock_unlock.notify = handleLockUnlock;
    c.wl_signal_add(&lock.events.unlock, &self.lock_unlock);
    self.lock_destroy.notify = handleLockDestroy;
    c.wl_signal_add(&lock.events.destroy, &self.lock_destroy);

    c.wlr_session_lock_v1_send_locked(lock);
    server.scheduleAllOutputFrames();
    log(c.WLR_INFO, "sandwm: session locked", .{});
}

fn handleLockNewSurface(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *SessionLock = @fieldParentPtr("lock_new_surface", listener.?);
    const lock_surface: *c.wlr_session_lock_surface_v1 = @ptrCast(@alignCast(data.?));
    const wlr_out = lock_surface.output orelse return;

    const scene_tree_c = c.wlr_scene_subsurface_tree_create(self.lock_tree, lock_surface.surface);
    if (scene_tree_c == null) return;
    const scene_tree: *c.wlr_scene_tree = @ptrCast(scene_tree_c);

    const ls = self.server.gpa.create(LockSurface) catch {
        c.wlr_scene_node_destroy(&scene_tree.node);
        return;
    };
    ls.* = .{
        .session_lock = self,
        .wlr_lock_surface = lock_surface,
        .scene_tree = scene_tree,
    };
    scene_tree.node.data = ls;

    self.surfaces.append(self.server.gpa, ls) catch {
        c.wlr_scene_node_destroy(&scene_tree.node);
        self.server.gpa.destroy(ls);
        return;
    };

    var box: c.wlr_box = undefined;
    c.wlr_output_layout_get_box(self.server.output_layout, wlr_out, &box);
    c.wlr_scene_node_set_position(&scene_tree.node, box.x, box.y);
    _ = c.wlr_session_lock_surface_v1_configure(
        lock_surface,
        @intCast(@max(box.width, 1)),
        @intCast(@max(box.height, 1)),
    );

    ls.map.notify = handleLockSurfaceMap;
    c.wl_signal_add(&lock_surface.surface.*.events.map, &ls.map);
    ls.destroy.notify = handleLockSurfaceDestroy;
    c.wl_signal_add(&lock_surface.events.destroy, &ls.destroy);
    ls.scene_destroy.notify = handleLockSceneDestroy;
    c.wl_signal_add(&scene_tree.node.events.destroy, &ls.scene_destroy);
}

fn handleLockSurfaceMap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LockSurface = @fieldParentPtr("map", listener.?);
    const self = ls.session_lock;
    ls.mapped = true;

    if (self.server.seat.keyboard_state.focused_surface == null) {
        self.server.notifyKeyboardEnter(ls.wlr_lock_surface.surface);
    }
    self.server.scheduleAllOutputFrames();
}

fn handleLockSurfaceDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LockSurface = @fieldParentPtr("destroy", listener.?);
    const self = ls.session_lock;
    const was_focused = self.server.seat.keyboard_state.focused_surface == ls.wlr_lock_surface.surface;

    self.destroyLockSurfaceRecord(ls);
    if (self.locked and was_focused and !self.server.shutting_down) {
        self.focusFirstMappedSurface();
    }
    self.server.scheduleAllOutputFrames();
}

fn handleLockSceneDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LockSurface = @fieldParentPtr("scene_destroy", listener.?);
    ls.scene_alive = false;
}

fn handleLockUnlock(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const self: *SessionLock = @fieldParentPtr("lock_unlock", listener.?);
    const server = self.server;

    c.wl_list_remove(&self.lock_new_surface.link);
    c.wl_list_remove(&self.lock_unlock.link);
    c.wl_list_remove(&self.lock_destroy.link);
    self.active_lock = null;
    self.locked = false;

    if (self.lock_bg) |bg| {
        c.wlr_scene_node_destroy(&bg.*.node);
        self.lock_bg = null;
    }
    c.wlr_scene_node_set_enabled(&self.lock_tree.node, false);

    c.wlr_seat_keyboard_clear_focus(server.seat);
    c.wlr_seat_pointer_clear_focus(server.seat);

    if (!server.shutting_down) {
        if (self.prev_focused_id) |id| {
            self.prev_focused_id = null;
            if (server.findToplevelById(id)) |t| {
                if (t.mapped and t.workspace == server.workspaces.active) {
                    server.focusToplevel(t);
                }
            }
        }
        server.ensureFocus();
        server.scheduleAllOutputFrames();
    }
    log(c.WLR_INFO, "sandwm: session unlocked", .{});
}

fn handleLockDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const self: *SessionLock = @fieldParentPtr("lock_destroy", listener.?);

    c.wl_list_remove(&self.lock_new_surface.link);
    c.wl_list_remove(&self.lock_unlock.link);
    c.wl_list_remove(&self.lock_destroy.link);
    self.active_lock = null;

    if (self.locked) {
        log(c.WLR_INFO, "sandwm: lock client destroyed without unlock; remaining locked", .{});
    }
}
