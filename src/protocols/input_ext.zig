//! Clipboard, primary selection, idle notify/inhibit, relative pointer,
//! pointer constraints, pointer gestures, and keyboard shortcuts inhibit.

const std = @import("std");
const c = @import("../c.zig").c;
const server_mod = @import("../server.zig");

const Server = server_mod.Server;
const log = server_mod.log;

const IdleInhibitor = struct {
    input_ext: *InputExtProtocols,
    inhibitor: *c.wlr_idle_inhibitor_v1,
    destroy: c.wl_listener = undefined,
};

const PointerConstraintRecord = struct {
    input_ext: *InputExtProtocols,
    constraint: *c.wlr_pointer_constraint_v1,
    set_region: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

const ShortcutInhibitor = struct {
    input_ext: *InputExtProtocols,
    inhibitor: *c.wlr_keyboard_shortcuts_inhibitor_v1,
    destroy: c.wl_listener = undefined,
};

pub const InputExtProtocols = struct {
    server: *Server,

    primary_selection_manager: ?*c.wlr_primary_selection_v1_device_manager = null,
    request_set_primary_selection: c.wl_listener = undefined,

    data_control_manager: ?*c.wlr_data_control_manager_v1 = null,
    ext_data_control_manager: ?*c.wlr_ext_data_control_manager_v1 = null,

    idle_notifier: ?*c.wlr_idle_notifier_v1 = null,
    idle_inhibit_manager: ?*c.wlr_idle_inhibit_manager_v1 = null,
    new_idle_inhibitor: c.wl_listener = undefined,
    idle_inhibitors: std.ArrayListUnmanaged(*IdleInhibitor) = .{},

    relative_pointer_manager: ?*c.wlr_relative_pointer_manager_v1 = null,
    pointer_constraints_manager: ?*c.wlr_pointer_constraints_v1 = null,
    new_pointer_constraint: c.wl_listener = undefined,
    constraints: std.ArrayListUnmanaged(*PointerConstraintRecord) = .{},
    active_constraint: ?*c.wlr_pointer_constraint_v1 = null,
    active_constraint_surface_ox: f64 = 0,
    active_constraint_surface_oy: f64 = 0,

    pointer_gestures: ?*c.wlr_pointer_gestures_v1 = null,
    swipe_begin: c.wl_listener = undefined,
    swipe_update: c.wl_listener = undefined,
    swipe_end: c.wl_listener = undefined,
    pinch_begin: c.wl_listener = undefined,
    pinch_update: c.wl_listener = undefined,
    pinch_end: c.wl_listener = undefined,
    hold_begin: c.wl_listener = undefined,
    hold_end: c.wl_listener = undefined,

    keyboard_shortcuts_inhibit_manager: ?*c.wlr_keyboard_shortcuts_inhibit_manager_v1 = null,
    new_shortcut_inhibitor: c.wl_listener = undefined,
    shortcut_inhibitors: std.ArrayListUnmanaged(*ShortcutInhibitor) = .{},

    pub fn init(self: *InputExtProtocols, server: *Server) void {
        self.* = .{ .server = server };
        const display = server.display;

        self.primary_selection_manager = c.wlr_primary_selection_v1_device_manager_create(display);
        if (self.primary_selection_manager != null) {
            self.request_set_primary_selection.notify = handleRequestSetPrimarySelection;
            c.wl_signal_add(&server.seat.events.request_set_primary_selection, &self.request_set_primary_selection);
        }

        self.data_control_manager = c.wlr_data_control_manager_v1_create(display);
        self.ext_data_control_manager = c.wlr_ext_data_control_manager_v1_create(display, 1);

        self.idle_notifier = c.wlr_idle_notifier_v1_create(display);
        self.idle_inhibit_manager = c.wlr_idle_inhibit_v1_create(display);
        if (self.idle_inhibit_manager) |mgr| {
            self.new_idle_inhibitor.notify = handleNewIdleInhibitor;
            c.wl_signal_add(&mgr.events.new_inhibitor, &self.new_idle_inhibitor);
        }

        self.relative_pointer_manager = c.wlr_relative_pointer_manager_v1_create(display);
        self.pointer_constraints_manager = c.wlr_pointer_constraints_v1_create(display);
        if (self.pointer_constraints_manager) |mgr| {
            self.new_pointer_constraint.notify = handleNewPointerConstraint;
            c.wl_signal_add(&mgr.events.new_constraint, &self.new_pointer_constraint);
        }

        self.pointer_gestures = c.wlr_pointer_gestures_v1_create(display);
        if (self.pointer_gestures != null) {
            self.swipe_begin.notify = handleSwipeBegin;
            c.wl_signal_add(&server.cursor.events.swipe_begin, &self.swipe_begin);
            self.swipe_update.notify = handleSwipeUpdate;
            c.wl_signal_add(&server.cursor.events.swipe_update, &self.swipe_update);
            self.swipe_end.notify = handleSwipeEnd;
            c.wl_signal_add(&server.cursor.events.swipe_end, &self.swipe_end);

            self.pinch_begin.notify = handlePinchBegin;
            c.wl_signal_add(&server.cursor.events.pinch_begin, &self.pinch_begin);
            self.pinch_update.notify = handlePinchUpdate;
            c.wl_signal_add(&server.cursor.events.pinch_update, &self.pinch_update);
            self.pinch_end.notify = handlePinchEnd;
            c.wl_signal_add(&server.cursor.events.pinch_end, &self.pinch_end);

            self.hold_begin.notify = handleHoldBegin;
            c.wl_signal_add(&server.cursor.events.hold_begin, &self.hold_begin);
            self.hold_end.notify = handleHoldEnd;
            c.wl_signal_add(&server.cursor.events.hold_end, &self.hold_end);
        }

        self.keyboard_shortcuts_inhibit_manager = c.wlr_keyboard_shortcuts_inhibit_v1_create(display);
        if (self.keyboard_shortcuts_inhibit_manager) |mgr| {
            self.new_shortcut_inhibitor.notify = handleNewShortcutInhibitor;
            c.wl_signal_add(&mgr.events.new_inhibitor, &self.new_shortcut_inhibitor);
        }
    }

    pub fn deinit(self: *InputExtProtocols) void {
        for (self.idle_inhibitors.items) |rec| {
            c.wl_list_remove(&rec.destroy.link);
            self.server.gpa.destroy(rec);
        }
        self.idle_inhibitors.deinit(self.server.gpa);

        for (self.constraints.items) |rec| {
            c.wl_list_remove(&rec.set_region.link);
            c.wl_list_remove(&rec.destroy.link);
            self.server.gpa.destroy(rec);
        }
        self.constraints.deinit(self.server.gpa);
        self.active_constraint = null;

        for (self.shortcut_inhibitors.items) |rec| {
            c.wl_list_remove(&rec.destroy.link);
            self.server.gpa.destroy(rec);
        }
        self.shortcut_inhibitors.deinit(self.server.gpa);

        if (self.primary_selection_manager != null) {
            c.wl_list_remove(&self.request_set_primary_selection.link);
        }
        if (self.idle_inhibit_manager != null) {
            c.wl_list_remove(&self.new_idle_inhibitor.link);
        }
        if (self.pointer_constraints_manager != null) {
            c.wl_list_remove(&self.new_pointer_constraint.link);
        }
        if (self.pointer_gestures != null) {
            c.wl_list_remove(&self.swipe_begin.link);
            c.wl_list_remove(&self.swipe_update.link);
            c.wl_list_remove(&self.swipe_end.link);
            c.wl_list_remove(&self.pinch_begin.link);
            c.wl_list_remove(&self.pinch_update.link);
            c.wl_list_remove(&self.pinch_end.link);
            c.wl_list_remove(&self.hold_begin.link);
            c.wl_list_remove(&self.hold_end.link);
        }
        if (self.keyboard_shortcuts_inhibit_manager != null) {
            c.wl_list_remove(&self.new_shortcut_inhibitor.link);
        }
    }

    pub fn notifyActivity(self: *InputExtProtocols) void {
        const notifier = self.idle_notifier orelse return;
        c.wlr_idle_notifier_v1_notify_activity(notifier, self.server.seat);
    }

    pub fn refreshIdleInhibited(self: *InputExtProtocols) void {
        const notifier = self.idle_notifier orelse return;
        var inhibited = false;
        for (self.idle_inhibitors.items) |rec| {
            const surface = rec.inhibitor.surface orelse continue;
            if (!surface.*.mapped) continue;

            const root = c.wlr_surface_get_root_surface(surface) orelse surface;
            if (c.wlr_xdg_surface_try_from_wlr_surface(root)) |xdg_surface| {
                var matched = false;
                for (self.server.toplevels.items) |t| {
                    if (t.xdg_surface == xdg_surface) {
                        matched = true;
                        if (t.mapped and t.workspace == self.server.workspaces.active) {
                            inhibited = true;
                        }
                        break;
                    }
                }
                if (!matched) inhibited = true;
            } else {
                inhibited = true;
            }
            if (inhibited) break;
        }
        c.wlr_idle_notifier_v1_set_inhibited(notifier, inhibited);
    }

    pub fn sendRelativeMotion(
        self: *InputExtProtocols,
        time_msec: u32,
        dx: f64,
        dy: f64,
        unaccel_dx: f64,
        unaccel_dy: f64,
    ) void {
        const mgr = self.relative_pointer_manager orelse return;
        c.wlr_relative_pointer_manager_v1_send_relative_motion(
            mgr,
            self.server.seat,
            @as(u64, time_msec) * 1000,
            dx,
            dy,
            unaccel_dx,
            unaccel_dy,
        );
    }

    pub fn onPointerFocusChanged(
        self: *InputExtProtocols,
        surface: ?*c.wlr_surface,
        sx: f64,
        sy: f64,
    ) void {
        const mgr = self.pointer_constraints_manager orelse return;

        var target_constraint: ?*c.wlr_pointer_constraint_v1 = null;
        if (surface) |s| {
            target_constraint = c.wlr_pointer_constraints_v1_constraint_for_surface(
                mgr,
                s,
                self.server.seat,
            );
            self.active_constraint_surface_ox = self.server.cursor.x - sx;
            self.active_constraint_surface_oy = self.server.cursor.y - sy;
        }

        if (self.active_constraint == target_constraint) return;

        if (self.active_constraint) |old| {
            self.deactivateConstraint(old);
        }
        self.active_constraint = target_constraint;
        if (target_constraint) |new_c| {
            c.wlr_pointer_constraint_v1_send_activated(new_c);
        }
    }

    fn deactivateConstraint(self: *InputExtProtocols, constraint: *c.wlr_pointer_constraint_v1) void {
        if (constraint.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED and
            constraint.current.cursor_hint.enabled)
        {
            const hx = self.active_constraint_surface_ox + constraint.current.cursor_hint.x;
            const hy = self.active_constraint_surface_oy + constraint.current.cursor_hint.y;
            _ = c.wlr_cursor_warp(self.server.cursor, null, hx, hy);
        }
        c.wlr_pointer_constraint_v1_send_deactivated(constraint);
        if (self.active_constraint == constraint) {
            self.active_constraint = null;
        }
    }

    /// Applies an active pointer constraint to relative motion deltas.
    /// Returns false when the cursor should not move (locked pointer).
    pub fn filterPointerMotion(
        self: *InputExtProtocols,
        dx: *f64,
        dy: *f64,
    ) bool {
        const constraint = self.active_constraint orelse return true;
        if (constraint.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED) {
            return false;
        }

        // Confined pointer: keep cursor inside constraint.region (surface-local).
        if (c.pixman_region32_not_empty(&constraint.region) != 0) {
            const sx1 = self.server.cursor.x - self.active_constraint_surface_ox;
            const sy1 = self.server.cursor.y - self.active_constraint_surface_oy;
            const sx2 = sx1 + dx.*;
            const sy2 = sy1 + dy.*;
            var confined_x: f64 = sx2;
            var confined_y: f64 = sy2;
            if (c.wlr_region_confine(&constraint.region, sx1, sy1, sx2, sy2, &confined_x, &confined_y)) {
                dx.* = confined_x - sx1;
                dy.* = confined_y - sy1;
            }
        }
        return true;
    }

    pub fn isPointerLocked(self: *const InputExtProtocols) bool {
        const constraint = self.active_constraint orelse return false;
        return constraint.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED;
    }

    pub fn onKeyboardFocusChanged(self: *InputExtProtocols, surface: ?*c.wlr_surface) void {
        for (self.shortcut_inhibitors.items) |rec| {
            const should_active = surface != null and
                rec.inhibitor.surface == surface.? and
                rec.inhibitor.seat == self.server.seat and
                !self.server.isLocked();
            if (should_active and !rec.inhibitor.active) {
                c.wlr_keyboard_shortcuts_inhibitor_v1_activate(rec.inhibitor);
            } else if (!should_active and rec.inhibitor.active) {
                c.wlr_keyboard_shortcuts_inhibitor_v1_deactivate(rec.inhibitor);
            }
        }
    }

    pub fn isShortcutsInhibited(self: *const InputExtProtocols) bool {
        const focused_surface = self.server.seat.keyboard_state.focused_surface orelse return false;
        for (self.shortcut_inhibitors.items) |rec| {
            if (rec.inhibitor.active and rec.inhibitor.surface == focused_surface) {
                return true;
            }
        }
        return false;
    }
};

fn handleRequestSetPrimarySelection(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("request_set_primary_selection", listener.?);
    const event: *c.wlr_seat_request_set_primary_selection_event = @ptrCast(@alignCast(data.?));
    c.wlr_seat_set_primary_selection(self.server.seat, event.source, event.serial);
}

fn handleNewIdleInhibitor(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("new_idle_inhibitor", listener.?);
    const inhibitor: *c.wlr_idle_inhibitor_v1 = @ptrCast(@alignCast(data.?));

    const rec = self.server.gpa.create(IdleInhibitor) catch return;
    rec.* = .{
        .input_ext = self,
        .inhibitor = inhibitor,
    };
    rec.destroy.notify = handleIdleInhibitorDestroy;
    c.wl_signal_add(&inhibitor.events.destroy, &rec.destroy);

    self.idle_inhibitors.append(self.server.gpa, rec) catch {
        c.wl_list_remove(&rec.destroy.link);
        self.server.gpa.destroy(rec);
        return;
    };
    self.refreshIdleInhibited();
}

fn handleIdleInhibitorDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const rec: *IdleInhibitor = @fieldParentPtr("destroy", listener.?);
    const self = rec.input_ext;
    c.wl_list_remove(&rec.destroy.link);
    for (self.idle_inhibitors.items, 0..) |item, i| {
        if (item == rec) {
            _ = self.idle_inhibitors.orderedRemove(i);
            break;
        }
    }
    self.server.gpa.destroy(rec);
    self.refreshIdleInhibited();
}

fn handleNewPointerConstraint(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("new_pointer_constraint", listener.?);
    const constraint: *c.wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data.?));

    const rec = self.server.gpa.create(PointerConstraintRecord) catch return;
    rec.* = .{
        .input_ext = self,
        .constraint = constraint,
    };
    rec.set_region.notify = handlePointerConstraintSetRegion;
    c.wl_signal_add(&constraint.events.set_region, &rec.set_region);
    rec.destroy.notify = handlePointerConstraintDestroy;
    c.wl_signal_add(&constraint.events.destroy, &rec.destroy);

    self.constraints.append(self.server.gpa, rec) catch {
        c.wl_list_remove(&rec.set_region.link);
        c.wl_list_remove(&rec.destroy.link);
        self.server.gpa.destroy(rec);
        return;
    };

    const focused = self.server.seat.pointer_state.focused_surface;
    if (focused != null and focused == constraint.surface) {
        self.onPointerFocusChanged(
            focused,
            self.server.seat.pointer_state.sx,
            self.server.seat.pointer_state.sy,
        );
    }
}

fn handlePointerConstraintSetRegion(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const rec: *PointerConstraintRecord = @fieldParentPtr("set_region", listener.?);
    _ = rec;
}

fn handlePointerConstraintDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const rec: *PointerConstraintRecord = @fieldParentPtr("destroy", listener.?);
    const self = rec.input_ext;

    c.wl_list_remove(&rec.set_region.link);
    c.wl_list_remove(&rec.destroy.link);

    if (self.active_constraint == rec.constraint) {
        self.active_constraint = null;
    }

    for (self.constraints.items, 0..) |item, i| {
        if (item == rec) {
            _ = self.constraints.orderedRemove(i);
            break;
        }
    }
    self.server.gpa.destroy(rec);
}

fn handleNewShortcutInhibitor(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("new_shortcut_inhibitor", listener.?);
    const inhibitor: *c.wlr_keyboard_shortcuts_inhibitor_v1 = @ptrCast(@alignCast(data.?));

    const rec = self.server.gpa.create(ShortcutInhibitor) catch return;
    rec.* = .{
        .input_ext = self,
        .inhibitor = inhibitor,
    };
    rec.destroy.notify = handleShortcutInhibitorDestroy;
    c.wl_signal_add(&inhibitor.events.destroy, &rec.destroy);

    self.shortcut_inhibitors.append(self.server.gpa, rec) catch {
        c.wl_list_remove(&rec.destroy.link);
        self.server.gpa.destroy(rec);
        return;
    };

    self.onKeyboardFocusChanged(self.server.seat.keyboard_state.focused_surface);
}

fn handleShortcutInhibitorDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const rec: *ShortcutInhibitor = @fieldParentPtr("destroy", listener.?);
    const self = rec.input_ext;
    c.wl_list_remove(&rec.destroy.link);
    for (self.shortcut_inhibitors.items, 0..) |item, i| {
        if (item == rec) {
            _ = self.shortcut_inhibitors.orderedRemove(i);
            break;
        }
    }
    self.server.gpa.destroy(rec);
}

fn handleSwipeBegin(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("swipe_begin", listener.?);
    const event: *c.wlr_pointer_swipe_begin_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_swipe_begin(self.pointer_gestures.?, self.server.seat, event.time_msec, event.fingers);
}

fn handleSwipeUpdate(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("swipe_update", listener.?);
    const event: *c.wlr_pointer_swipe_update_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_swipe_update(self.pointer_gestures.?, self.server.seat, event.time_msec, event.dx, event.dy);
}

fn handleSwipeEnd(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("swipe_end", listener.?);
    const event: *c.wlr_pointer_swipe_end_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_swipe_end(self.pointer_gestures.?, self.server.seat, event.time_msec, event.cancelled);
}

fn handlePinchBegin(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("pinch_begin", listener.?);
    const event: *c.wlr_pointer_pinch_begin_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_pinch_begin(self.pointer_gestures.?, self.server.seat, event.time_msec, event.fingers);
}

fn handlePinchUpdate(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("pinch_update", listener.?);
    const event: *c.wlr_pointer_pinch_update_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_pinch_update(
        self.pointer_gestures.?,
        self.server.seat,
        event.time_msec,
        event.dx,
        event.dy,
        event.scale,
        event.rotation,
    );
}

fn handlePinchEnd(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("pinch_end", listener.?);
    const event: *c.wlr_pointer_pinch_end_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_pinch_end(self.pointer_gestures.?, self.server.seat, event.time_msec, event.cancelled);
}

fn handleHoldBegin(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("hold_begin", listener.?);
    const event: *c.wlr_pointer_hold_begin_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_hold_begin(self.pointer_gestures.?, self.server.seat, event.time_msec, event.fingers);
}

fn handleHoldEnd(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *InputExtProtocols = @fieldParentPtr("hold_end", listener.?);
    const event: *c.wlr_pointer_hold_end_event = @ptrCast(@alignCast(data.?));
    self.notifyActivity();
    if (self.server.isLocked()) return;
    c.wlr_pointer_gestures_v1_send_hold_end(self.pointer_gestures.?, self.server.seat, event.time_msec, event.cancelled);
}
