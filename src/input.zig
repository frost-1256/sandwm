//! Input: keyboards, pointer/cursor aggregation, focus-follows-click and
//! dynamic compositor keybindings from the active configuration.

const std = @import("std");
const c = @import("c.zig").c;
const config_mod = @import("config.zig");
const layer_mod = @import("layer.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const log = server_mod.log;
const toplevel = @import("toplevel.zig");

pub const Keyboard = struct {
    server: *Server,
    wlr_keyboard: *c.wlr_keyboard,

    modifiers: c.wl_listener = undefined,
    key: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

pub fn handleNewInput(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_input", listener.?);
    const device: *c.wlr_input_device = @ptrCast(@alignCast(data.?));

    const name = if (device.name == null)
        "(unnamed)"
    else
        std.mem.span(@as([*:0]const u8, @ptrCast(device.name)));

    if (device.type == @as(c_uint, @intCast(c.WLR_INPUT_DEVICE_KEYBOARD))) {
        log(c.WLR_INFO, "sandwm: new keyboard {s}", .{name});
        newKeyboard(server, device);
    } else if (device.type == @as(c_uint, @intCast(c.WLR_INPUT_DEVICE_POINTER))) {
        log(c.WLR_INFO, "sandwm: new pointer {s}", .{name});
        c.wlr_cursor_attach_input_device(server.cursor, device);
    }

    updateCapabilities(server);
}

fn newKeyboard(server: *Server, device: *c.wlr_input_device) void {
    const wlr_keyboard_c = c.wlr_keyboard_from_input_device(device);
    if (wlr_keyboard_c == null) return;
    const wlr_keyboard: *c.wlr_keyboard = @ptrCast(wlr_keyboard_c);

    const keyboard = server.gpa.create(Keyboard) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while adding keyboard", .{});
        return;
    };
    keyboard.* = .{
        .server = server,
        .wlr_keyboard = wlr_keyboard,
    };

    const context = c.xkb_context_new(@as(c_uint, @intCast(c.XKB_CONTEXT_NO_FLAGS))) orelse {
        log(c.WLR_ERROR, "sandwm: failed to create xkb context", .{});
        server.gpa.destroy(keyboard);
        return;
    };
    defer c.xkb_context_unref(context);

    const keymap = c.xkb_keymap_new_from_names(
        context,
        null,
        @as(c_uint, @intCast(c.XKB_KEYMAP_COMPILE_NO_FLAGS)),
    ) orelse {
        log(c.WLR_ERROR, "sandwm: failed to compile xkb keymap", .{});
        server.gpa.destroy(keyboard);
        return;
    };
    defer c.xkb_keymap_unref(keymap);

    if (!c.wlr_keyboard_set_keymap(wlr_keyboard, keymap)) {
        log(c.WLR_ERROR, "sandwm: failed to apply xkb keymap", .{});
        server.gpa.destroy(keyboard);
        return;
    }
    c.wlr_keyboard_set_repeat_info(wlr_keyboard, 25, 600);

    keyboard.modifiers.notify = handleKeyboardModifiers;
    c.wl_signal_add(&wlr_keyboard.events.modifiers, &keyboard.modifiers);
    keyboard.key.notify = handleKeyboardKey;
    c.wl_signal_add(&wlr_keyboard.events.key, &keyboard.key);
    keyboard.destroy.notify = handleKeyboardDestroy;
    c.wl_signal_add(&device.events.destroy, &keyboard.destroy);

    server.keyboards.append(server.gpa, keyboard) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while tracking keyboard", .{});
        c.wl_list_remove(&keyboard.modifiers.link);
        c.wl_list_remove(&keyboard.key.link);
        c.wl_list_remove(&keyboard.destroy.link);
        server.gpa.destroy(keyboard);
        return;
    };

    c.wlr_seat_set_keyboard(server.seat, wlr_keyboard);
}

fn updateCapabilities(server: *Server) void {
    var caps: u32 = @intCast(c.WL_SEAT_CAPABILITY_POINTER);
    if (server.keyboards.items.len > 0) {
        caps |= @as(u32, @intCast(c.WL_SEAT_CAPABILITY_KEYBOARD));
    }
    c.wlr_seat_set_capabilities(server.seat, caps);
}

fn handleKeyboardModifiers(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const keyboard: *Keyboard = @fieldParentPtr("modifiers", listener.?);
    keyboard.server.protocols.notifyIdleActivity();
    c.wlr_seat_set_keyboard(keyboard.server.seat, keyboard.wlr_keyboard);
    c.wlr_seat_keyboard_notify_modifiers(
        keyboard.server.seat,
        &keyboard.wlr_keyboard.modifiers,
    );
}

fn handleKeyboardKey(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const keyboard: *Keyboard = @fieldParentPtr("key", listener.?);
    const event: *c.wlr_keyboard_key_event = @ptrCast(@alignCast(data.?));
    const server = keyboard.server;
    server.protocols.notifyIdleActivity();

    // libinput keycodes are offset by 8 relative to xkbcommon keycodes.
    const keycode: u32 = event.keycode + 8;
    var syms: [*c]const c.xkb_keysym_t = null;
    const sym_count = c.xkb_state_key_get_syms(
        keyboard.wlr_keyboard.xkb_state,
        keycode,
        &syms,
    );

    var handled = false;
    const modifiers = c.wlr_keyboard_get_modifiers(keyboard.wlr_keyboard);
    const active_mods = modifiers & config_mod.MODIFIER_MASK;
    const pressed = event.state == @as(c_uint, @intCast(c.WL_KEYBOARD_KEY_STATE_PRESSED));
    if (pressed and sym_count > 0 and !server.isLocked() and !server.protocols.isShortcutsInhibited()) {
        const count: usize = @intCast(sym_count);
        handled = dispatchKeybinding(
            server,
            keyboard.wlr_keyboard,
            keycode,
            active_mods,
            syms[0..count],
        );
    }

    if (!handled) {
        c.wlr_seat_set_keyboard(server.seat, keyboard.wlr_keyboard);
        c.wlr_seat_keyboard_notify_key(
            server.seat,
            event.time_msec,
            event.keycode,
            event.state,
        );
    }
}

fn dispatchKeybinding(
    server: *Server,
    wlr_keyboard: *c.wlr_keyboard,
    keycode: u32,
    active_mods: u32,
    syms: []const c.xkb_keysym_t,
) bool {
    const keybinds = server.runtime.config.keybinds.items;
    if (keybinds.len == 0) return false;

    for (keybinds) |kb| {
        if (kb.mods != active_mods) continue;
        if (symsMatch(syms, kb.keysym)) {
            executeKeybindAction(server, kb.action);
            return true;
        }
    }

    // If Shift is held, also check level-0 keysyms (e.g. `alt+shift+1` where
    // xkb_state yields `exclam` rather than `1`).
    if ((active_mods & @as(u32, @intCast(c.WLR_MODIFIER_SHIFT))) != 0 and
        wlr_keyboard.keymap != null and
        wlr_keyboard.xkb_state != null)
    {
        const layout = c.xkb_state_key_get_layout(wlr_keyboard.xkb_state, keycode);
        var base_syms: [*c]const c.xkb_keysym_t = null;
        const base_count = c.xkb_keymap_key_get_syms_by_level(
            wlr_keyboard.keymap,
            keycode,
            layout,
            0,
            &base_syms,
        );
        if (base_count > 0) {
            const base_slice = base_syms[0..@intCast(base_count)];
            for (keybinds) |kb| {
                if (kb.mods != active_mods) continue;
                if (symsMatch(base_slice, kb.keysym)) {
                    executeKeybindAction(server, kb.action);
                    return true;
                }
            }
        }
    }

    return false;
}

fn symsMatch(syms: []const c.xkb_keysym_t, target: c.xkb_keysym_t) bool {
    // Exact match first: most keybinds (and every simple letter key) hit this
    // path without paying for any keysym case conversion.
    for (syms) |sym| {
        if (sym == target) return true;
    }
    const target_lower = c.xkb_keysym_to_lower(target);
    for (syms) |sym| {
        if (c.xkb_keysym_to_lower(sym) == target_lower) return true;
    }
    return false;
}

fn executeKeybindAction(server: *Server, action: config_mod.KeybindAction) void {
    switch (action) {
        .builtin => |b| server.execBuiltinAction(b),
        .script_callback => |ref| server.runtime.callKeybind(ref),
    }
}

fn handleKeyboardDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const keyboard: *Keyboard = @fieldParentPtr("destroy", listener.?);
    const server = keyboard.server;

    c.wl_list_remove(&keyboard.modifiers.link);
    c.wl_list_remove(&keyboard.key.link);
    c.wl_list_remove(&keyboard.destroy.link);

    for (server.keyboards.items, 0..) |item, i| {
        if (item == keyboard) {
            _ = server.keyboards.orderedRemove(i);
            break;
        }
    }
    server.gpa.destroy(keyboard);
    updateCapabilities(server);
}

pub fn handleCursorMotion(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_motion", listener.?);
    const event: *c.wlr_pointer_motion_event = @ptrCast(@alignCast(data.?));
    const pointer: *c.wlr_pointer = @ptrCast(event.pointer);
    server.protocols.notifyIdleActivity();
    server.protocols.sendRelativeMotion(
        event.time_msec,
        event.delta_x,
        event.delta_y,
        event.unaccel_dx,
        event.unaccel_dy,
    );

    var dx = event.delta_x;
    var dy = event.delta_y;
    if (!server.isLocked()) {
        if (!server.protocols.filterPointerMotion(&dx, &dy)) return;
    }

    c.wlr_cursor_move(server.cursor, &pointer.base, dx, dy);
    processCursorMotion(server, event.time_msec);
}

pub fn handleCursorMotionAbsolute(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_motion_absolute", listener.?);
    const event: *c.wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data.?));
    const pointer: *c.wlr_pointer = @ptrCast(event.pointer);
    server.protocols.notifyIdleActivity();
    if (!server.isLocked() and server.protocols.isPointerLocked()) return;
    c.wlr_cursor_warp_absolute(server.cursor, &pointer.base, event.x, event.y);
    processCursorMotion(server, event.time_msec);
}

pub fn handleCursorButton(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_button", listener.?);
    const event: *c.wlr_pointer_button_event = @ptrCast(@alignCast(data.?));
    server.protocols.notifyIdleActivity();

    _ = c.wlr_seat_pointer_notify_button(
        server.seat,
        event.time_msec,
        event.button,
        event.state,
    );

    if (server.isLocked()) {
        if (event.state == @as(c_uint, @intCast(c.WL_POINTER_BUTTON_STATE_PRESSED))) {
            if (server.protocols.lockHitTest(server.cursor.x, server.cursor.y)) |hit| {
                server.notifyKeyboardEnter(hit.lock_surface.wlr_lock_surface.surface);
            }
        }
        return;
    }

    if (event.state == @as(c_uint, @intCast(c.WL_POINTER_BUTTON_STATE_PRESSED))) {
        // Layer surfaces are on top of windows; ON_DEMAND/EXCLUSIVE surfaces
        // take keyboard focus when clicked (fuzzel, menus, ...).
        if (layer_mod.hitTest(server, server.cursor.x, server.cursor.y)) |hit| {
            const is_popup = c.wlr_xdg_popup_try_from_wlr_surface(hit.surface) != null;
            if (hit.layer_surface.acceptsKeyboard()) {
                server.focusLayerSurface(hit.layer_surface, if (is_popup) hit.surface else null);
            } else if (is_popup) {
                server.focusLayerPopup(hit.layer_surface, hit.surface);
            }
        } else if (toplevel.hitTest(server, server.cursor.x, server.cursor.y)) |hit| {
            server.focusToplevel(hit.toplevel);
        }
    } else {
        server.resetCursorMode();
    }
}

pub fn handleCursorAxis(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_axis", listener.?);
    const event: *c.wlr_pointer_axis_event = @ptrCast(@alignCast(data.?));
    server.protocols.notifyIdleActivity();
    c.wlr_seat_pointer_notify_axis(
        server.seat,
        event.time_msec,
        event.orientation,
        event.delta,
        event.delta_discrete,
        event.source,
        event.relative_direction,
    );
}

pub fn handleCursorFrame(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const server: *Server = @fieldParentPtr("cursor_frame", listener.?);
    c.wlr_seat_pointer_notify_frame(server.seat);
}

pub fn handleRequestSetCursor(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_set_cursor", listener.?);
    const event: *c.wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data.?));

    // Only honor cursor requests from the client that currently has pointer
    // focus; any other client could otherwise hijack the cursor.
    const focused_client = server.seat.pointer_state.focused_client;
    if (focused_client != null and focused_client == event.seat_client) {
        c.wlr_cursor_set_surface(server.cursor, event.surface, event.hotspot_x, event.hotspot_y);
    }
}

pub fn handleRequestSetSelection(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_set_selection", listener.?);
    const event: *c.wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data.?));
    c.wlr_seat_set_selection(server.seat, event.source, event.serial);
}

fn processCursorMotion(server: *Server, time_msec: u32) void {
    switch (server.cursor_mode) {
        .move => {
            if (server.grabbed) |t| {
                const x: i32 = @intFromFloat(server.cursor.x - server.grab_x);
                const y: i32 = @intFromFloat(server.cursor.y - server.grab_y);
                c.wlr_scene_node_set_position(&t.scene_tree.node, x, y);
                const geo = t.xdg_surface.geometry;
                const w: f32 = if (geo.width > 0) @floatFromInt(geo.width) else t.anim.current_geo.width;
                const h: f32 = if (geo.height > 0) @floatFromInt(geo.height) else t.anim.current_geo.height;
                t.target_geo = .{ .x = x, .y = y, .width = @intFromFloat(w), .height = @intFromFloat(h) };
                t.anim.snap(.{ .x = @floatFromInt(x), .y = @floatFromInt(y), .width = w, .height = h }, t.desiredOpacity());
                server.scheduleAllOutputFrames();
            }
            return;
        },
        .resize => {
            if (server.grabbed) |t| resizeToplevel(server, t);
            return;
        },
        .passthrough => {},
    }

    if (server.isLocked()) {
        if (server.protocols.lockHitTest(server.cursor.x, server.cursor.y)) |hit| {
            c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
            c.wlr_seat_pointer_notify_motion(server.seat, time_msec, hit.sx, hit.sy);
            server.protocols.onPointerFocusChanged(hit.surface, hit.sx, hit.sy);
        } else {
            c.wlr_cursor_set_xcursor(server.cursor, server.cursor_manager, "default");
            c.wlr_seat_pointer_clear_focus(server.seat);
            server.protocols.onPointerFocusChanged(null, 0, 0);
        }
        return;
    }

    // Resolve the topmost scene node once, then classify it for layer surfaces
    // and toplevels. The old code walked the scene graph twice for every
    // pointer event (1000 Hz mice), once per hit test.
    var hit_sx: f64 = 0;
    var hit_sy: f64 = 0;
    const node_c = c.wlr_scene_node_at(
        &server.scene.tree.node,
        server.cursor.x,
        server.cursor.y,
        &hit_sx,
        &hit_sy,
    );
    const hit_node: ?*c.wlr_scene_node = if (node_c) |raw| @ptrCast(raw) else null;

    if (hit_node != null and hasMappedLayerSurface(server)) {
        if (layer_mod.hitTestFromNode(server, hit_node.?, hit_sx, hit_sy)) |hit| {
            c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
            c.wlr_seat_pointer_notify_motion(server.seat, time_msec, hit.sx, hit.sy);
            server.protocols.onPointerFocusChanged(hit.surface, hit.sx, hit.sy);
            server.last_hover_toplevel_id = null;
            return;
        }
    }

    if (hit_node) |node| {
        if (toplevel.hitTestFromNode(server, node, hit_sx, hit_sy)) |hit| {
            c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
            c.wlr_seat_pointer_notify_motion(server.seat, time_msec, hit.sx, hit.sy);
            server.protocols.onPointerFocusChanged(hit.surface, hit.sx, hit.sy);

            const exclusive_layer_focused = if (server.focused_layer) |ls| ls.wantsKeyboardOnMap() else false;
            if (!exclusive_layer_focused) {
                server.maybeFocusFollowMouse(hit.toplevel);
            }
            return;
        }
    }

    server.last_hover_toplevel_id = null;
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_manager, "default");
    c.wlr_seat_pointer_clear_focus(server.seat);
    server.protocols.onPointerFocusChanged(null, 0, 0);
}

fn hasMappedLayerSurface(server: *const Server) bool {
    for (server.layer_surfaces.items) |ls| {
        if (ls.mapped) return true;
    }
    return false;
}

fn resizeToplevel(server: *Server, t: *toplevel.Toplevel) void {
    const geo = t.xdg_surface.geometry;
    const border_x = server.cursor.x - server.grab_x;
    const border_y = server.cursor.y - server.grab_y;

    var new_left = server.grab_geobox.x;
    var new_right = server.grab_geobox.x + server.grab_geobox.width;
    var new_top = server.grab_geobox.y;
    var new_bottom = server.grab_geobox.y + server.grab_geobox.height;

    if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_TOP))) != 0) {
        new_top = @intFromFloat(border_y);
        if (new_top >= new_bottom) new_top = new_bottom - 1;
    } else if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_BOTTOM))) != 0) {
        new_bottom = @intFromFloat(border_y);
        if (new_bottom <= new_top) new_bottom = new_top + 1;
    }

    if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_LEFT))) != 0) {
        new_left = @intFromFloat(border_x);
        if (new_left >= new_right) new_left = new_right - 1;
    } else if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_RIGHT))) != 0) {
        new_right = @intFromFloat(border_x);
        if (new_right <= new_left) new_right = new_left + 1;
    }

    const rx = new_left - geo.x;
    const ry = new_top - geo.y;
    const rw = new_right - new_left;
    const rh = new_bottom - new_top;
    c.wlr_scene_node_set_position(
        &t.scene_tree.node,
        rx,
        ry,
    );
    _ = c.wlr_xdg_toplevel_set_size(
        t.xdg_toplevel,
        rw,
        rh,
    );
    t.target_geo = .{ .x = rx, .y = ry, .width = rw, .height = rh };
    t.anim.snap(.{
        .x = @floatFromInt(rx),
        .y = @floatFromInt(ry),
        .width = @floatFromInt(@max(rw, 0)),
        .height = @floatFromInt(@max(rh, 0)),
    }, t.desiredOpacity());
    server.scheduleAllOutputFrames();
}
