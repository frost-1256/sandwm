//! Input: keyboards, pointer/cursor aggregation, focus-follows-click and
//! dynamic compositor keybindings from the active configuration.

const std = @import("std");
const c = @import("c.zig").c;
const config_mod = @import("config.zig");
const decoration_mod = @import("decoration.zig");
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

const BTN_LEFT: u32 = 0x110;
const DRAG_THRESHOLD_PX: f64 = 3.0;
const DOUBLE_CLICK_MS: u32 = 400;

const OuterRect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
};

fn toplevelOuterRect(t: *const toplevel.Toplevel) OuterRect {
    if (t.anim.initialized) {
        return .{
            .x = @floatCast(t.anim.current_geo.x),
            .y = @floatCast(t.anim.current_geo.y),
            .w = @floatCast(t.anim.current_geo.width),
            .h = @floatCast(t.anim.current_geo.height),
        };
    }
    if (t.target_geo.width > 0 and t.target_geo.height > 0) {
        return .{
            .x = @floatFromInt(t.target_geo.x),
            .y = @floatFromInt(t.target_geo.y),
            .w = @floatFromInt(t.target_geo.width),
            .h = @floatFromInt(t.target_geo.height),
        };
    }
    return .{
        .x = @floatFromInt(t.scene_tree.node.x),
        .y = @floatFromInt(t.scene_tree.node.y),
        .w = 0.0,
        .h = 0.0,
    };
}

const DecorationHit = struct {
    toplevel: *toplevel.Toplevel,
    local_x: f32,
    local_y: f32,
    /// Resize edge under the pointer when the window keeps free geometry.
    edge: decoration_mod.ResizeEdge = .none,
};

fn classifyPointerTarget(
    server: *Server,
    lx: f64,
    ly: f64,
    hit_node: ?*c.wlr_scene_node,
    hit_sx: f64,
    hit_sy: f64,
) union(enum) {
    layer: layer_mod.Hit,
    decoration: DecorationHit,
    client: toplevel.Hit,
    none,
} {
    const layer_hit: ?layer_mod.Hit = if (hit_node != null and hasMappedLayerSurface(server))
        layer_mod.hitTestFromNode(server, hit_node.?, hit_sx, hit_sy)
    else
        null;

    if (layer_hit) |lh| {
        if (lh.layer_surface.layerIndex() >= layer_mod.LAYER_TOP) {
            return .{ .layer = lh };
        }
    }

    const client_hit: ?toplevel.Hit = if (hit_node) |node|
        toplevel.hitTestFromNode(server, node, hit_sx, hit_sy)
    else
        null;

    const deco_enabled = server.runtime.config.decoration.enabled;
    const active_ws = server.workspaces.active;
    const head = &server.windows_tree.children;
    var link = head.prev;
    while (link != null and link != head) : (link = link.*.prev) {
        const link_ptr: *c.wl_list = @ptrCast(link.?);
        const node: *c.wlr_scene_node = @fieldParentPtr("link", link_ptr);
        const ptr = node.data orelse continue;
        const t: *toplevel.Toplevel = @ptrCast(@alignCast(ptr));
        if (!t.mapped or t.workspace != active_ws) continue;

        if (client_hit) |ch| {
            if (ch.toplevel == t and (t.fullscreen or ch.surface != t.wlr_surface)) {
                return .{ .client = ch };
            }
        }

        const free_geometry = server.windowKeepsFreeGeometry(t);
        if (!t.fullscreen and (deco_enabled or free_geometry)) {
            const outer = toplevelOuterRect(t);
            if (outer.w > 0.0 and outer.h > 0.0 and
                lx >= outer.x and lx < outer.x + outer.w and
                ly >= outer.y and ly < outer.y + outer.h)
            {
                const ins = t.decoration.insets;
                const left: f64 = @floatFromInt(@max(ins.left, 0));
                const top: f64 = @floatFromInt(@max(ins.top, 0));
                const right: f64 = @floatFromInt(@max(ins.right, 0));
                const bottom: f64 = @floatFromInt(@max(ins.bottom, 0));
                const cx0 = outer.x + left;
                const cy0 = outer.y + top;
                const cx1 = outer.x + outer.w - right;
                const cy1 = outer.y + outer.h - bottom;
                const in_client = lx >= cx0 and lx < cx1 and ly >= cy0 and ly < cy1;

                const local_x = lx - outer.x;
                const local_y = ly - outer.y;
                var edge: decoration_mod.ResizeEdge = .none;
                var blocked = false;
                if (deco_enabled) {
                    const local_hit = t.decoration.hitTest(
                        @floatCast(local_x),
                        @floatCast(local_y),
                    );
                    // Caption buttons win over edge resizing; drag-only
                    // titlebars do not (the top band stays a resize edge).
                    blocked = if (local_hit) |h| decoration_mod.regionBlocksResize(h) else false;
                }
                if (free_geometry and !blocked) {
                    const outer_w: i32 = @intFromFloat(@round(outer.w));
                    const outer_h: i32 = @intFromFloat(@round(outer.h));
                    edge = decoration_mod.hitTestResizeEdge(
                        local_x,
                        local_y,
                        outer_w,
                        outer_h,
                        ins,
                        decoration_mod.RESIZE_BORDER_PX,
                    );
                }
                // Decoration frames (titlebar, borders) and floating resize
                // bands are compositor-owned areas; everything else belongs to
                // the client surface.
                if (!in_client or edge != .none) {
                    return .{ .decoration = .{
                        .toplevel = t,
                        .local_x = @floatCast(local_x),
                        .local_y = @floatCast(local_y),
                        .edge = edge,
                    } };
                }
            }
        }

        if (client_hit) |ch| {
            if (ch.toplevel == t) return .{ .client = ch };
        }
    }

    if (client_hit) |ch| return .{ .client = ch };
    if (layer_hit) |lh| return .{ .layer = lh };
    return .none;
}

fn updateDecorationHover(server: *Server, active_t: ?*toplevel.Toplevel, hovered_id: ?[]const u8) void {
    var changed = false;
    for (server.mapped.items) |t| {
        const target_id: ?[]const u8 = if (active_t != null and t == active_t.?) hovered_id else null;
        if (t.decoration.setHovered(server.gpa, target_id)) {
            changed = true;
        }
    }
    if (changed) server.scheduleAllOutputFrames();
}

pub fn handleCursorButton(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_button", listener.?);
    const event: *c.wlr_pointer_button_event = @ptrCast(@alignCast(data.?));
    server.protocols.notifyIdleActivity();

    if (server.isLocked()) {
        _ = c.wlr_seat_pointer_notify_button(
            server.seat,
            event.time_msec,
            event.button,
            event.state,
        );
        if (event.state == @as(c_uint, @intCast(c.WL_POINTER_BUTTON_STATE_PRESSED))) {
            if (server.protocols.lockHitTest(server.cursor.x, server.cursor.y)) |hit| {
                server.notifyKeyboardEnter(hit.lock_surface.wlr_lock_surface.surface);
            }
        }
        return;
    }

    if (event.state == @as(c_uint, @intCast(c.WL_POINTER_BUTTON_STATE_PRESSED))) {
        server.prepareVisibleDecorations();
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

        switch (classifyPointerTarget(server, server.cursor.x, server.cursor.y, hit_node, hit_sx, hit_sy)) {
            .decoration => |dh| {
                const t = dh.toplevel;
                server.focusToplevel(t);
                if (event.button == BTN_LEFT and dh.edge != .none) {
                    // Edge/corner drag resize takes precedence over decoration
                    // drag regions (caption buttons were already excluded).
                    server.clearDecPress();
                    server.dec_resize = true;
                    server.beginInteractive(t, .resize, decoration_mod.toWlrEdges(dh.edge));
                    return;
                }
                const hit_opt = t.decoration.hitTest(dh.local_x, dh.local_y);
                if (event.button == BTN_LEFT) {
                    server.clearDecPress();
                    if (t.decoration.setPressed(server.gpa, if (hit_opt) |h| h.id else null)) {
                        server.scheduleAllOutputFrames();
                    }
                    if (hit_opt) |hit| {
                        if (server.gpa.dupe(u8, hit.id)) |duped_id| {
                            server.dec_press = .{
                                .toplevel_id = t.id,
                                .hit_id = duped_id,
                                .press_x = server.cursor.x,
                                .press_y = server.cursor.y,
                                .press_time_ms = event.time_msec,
                                .button = event.button,
                                .drag = hit.drag,
                                .dragging = false,
                            };
                            if (hit.drag and hit.on_click == null and hit.on_double_click == null) {
                                server.dec_press.?.dragging = true;
                                server.beginInteractive(t, .move, 0);
                            }
                        } else |_| {}
                    }
                }
                return;
            },
            .layer => |hit| {
                _ = c.wlr_seat_pointer_notify_button(
                    server.seat,
                    event.time_msec,
                    event.button,
                    event.state,
                );
                const is_popup = c.wlr_xdg_popup_try_from_wlr_surface(hit.surface) != null;
                if (hit.layer_surface.acceptsKeyboard()) {
                    server.focusLayerSurface(hit.layer_surface, if (is_popup) hit.surface else null);
                } else if (is_popup) {
                    server.focusLayerPopup(hit.layer_surface, hit.surface);
                }
            },
            .client => |hit| {
                _ = c.wlr_seat_pointer_notify_button(
                    server.seat,
                    event.time_msec,
                    event.button,
                    event.state,
                );
                server.focusToplevel(hit.toplevel);
            },
            .none => {
                _ = c.wlr_seat_pointer_notify_button(
                    server.seat,
                    event.time_msec,
                    event.button,
                    event.state,
                );
            },
        }
    } else {
        if (server.dec_resize) {
            // The press was consumed by an edge/corner resize grab, so the
            // release must not be forwarded to the client.
            server.dec_resize = false;
            if (server.cursor_mode != .passthrough) server.resetCursorMode();
            server.scheduleAllOutputFrames();
            return;
        }
        if (server.dec_press) |press| {
            server.dec_press = null;
            defer server.gpa.free(press.hit_id);

            const maybe_t = server.findToplevelById(press.toplevel_id);
            if (maybe_t) |t| {
                if (t.decoration.setPressed(server.gpa, null)) {
                    server.scheduleAllOutputFrames();
                }
            }
            if (server.cursor_mode != .passthrough) {
                server.resetCursorMode();
            }

            if (!press.dragging and press.button == BTN_LEFT) {
                if (maybe_t) |t| {
                    if (!t.fullscreen) {
                        const outer = toplevelOuterRect(t);
                        const lx: f32 = @floatCast(server.cursor.x - outer.x);
                        const ly: f32 = @floatCast(server.cursor.y - outer.y);
                        if (t.decoration.hitTest(lx, ly)) |hit| {
                            if (std.mem.eql(u8, hit.id, press.hit_id)) {
                                const on_click = hit.on_click;
                                const on_double_click = hit.on_double_click;
                                const is_double = if (server.dec_last_click) |last|
                                    last.toplevel_id == press.toplevel_id and
                                        std.mem.eql(u8, last.hit_id, press.hit_id) and
                                        (event.time_msec -% last.time_ms) <= DOUBLE_CLICK_MS
                                else
                                    false;

                                if (on_click) |cb| {
                                    server.runtime.callDecorationCallback(cb);
                                }
                                if (is_double) {
                                    server.clearDecLastClick();
                                    if (on_double_click) |dcb| {
                                        if (server.findToplevelById(press.toplevel_id) != null) {
                                            server.runtime.callDecorationCallback(dcb);
                                        }
                                    }
                                } else if (server.findToplevelById(press.toplevel_id) != null) {
                                    server.clearDecLastClick();
                                    if (server.gpa.dupe(u8, press.hit_id)) |duped| {
                                        server.dec_last_click = .{
                                            .toplevel_id = press.toplevel_id,
                                            .hit_id = duped,
                                            .time_ms = event.time_msec,
                                        };
                                    } else |_| {}
                                }
                            }
                        }
                    }
                }
            }
            return;
        }

        _ = c.wlr_seat_pointer_notify_button(
            server.seat,
            event.time_msec,
            event.button,
            event.state,
        );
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
    if (server.cursor_mode == .passthrough) {
        if (server.dec_press) |*press| {
            if (press.drag and !press.dragging) {
                const dx = server.cursor.x - press.press_x;
                const dy = server.cursor.y - press.press_y;
                if (dx * dx + dy * dy >= DRAG_THRESHOLD_PX * DRAG_THRESHOLD_PX) {
                    if (server.findToplevelById(press.toplevel_id)) |t| {
                        press.dragging = true;
                        if (t.decoration.setPressed(server.gpa, null)) {
                            server.scheduleAllOutputFrames();
                        }
                        const outer = toplevelOuterRect(t);
                        server.grabbed = t;
                        server.cursor_mode = .move;
                        server.grab_x = press.press_x - outer.x;
                        server.grab_y = press.press_y - outer.y;
                    }
                }
            }
        }
    }

    switch (server.cursor_mode) {
        .move => {
            if (server.grabbed) |t| {
                const x: i32 = @intFromFloat(@round(server.cursor.x - server.grab_x));
                const y: i32 = @intFromFloat(@round(server.cursor.y - server.grab_y));
                const insets = server.effectiveDecorationInsets(t);
                c.wlr_scene_node_set_position(&t.scene_tree.node, x + insets.left, y + insets.top);
                const geo = t.xdg_surface.geometry;
                const w: f32 = if (t.target_geo.width > 0)
                    @floatFromInt(t.target_geo.width)
                else if (t.anim.current_geo.width > 0.5)
                    t.anim.current_geo.width
                else if (geo.width > 0)
                    @floatFromInt(geo.width + insets.left + insets.right)
                else
                    640.0;
                const h: f32 = if (t.target_geo.height > 0)
                    @floatFromInt(t.target_geo.height)
                else if (t.anim.current_geo.height > 0.5)
                    t.anim.current_geo.height
                else if (geo.height > 0)
                    @floatFromInt(geo.height + insets.top + insets.bottom)
                else
                    480.0;
                t.target_geo = .{ .x = x, .y = y, .width = @intFromFloat(@round(w)), .height = @intFromFloat(@round(h)) };
                if (server.windowKeepsFreeGeometry(t)) t.floating_geo = t.target_geo;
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

    if (server.runtime.config.decoration.enabled) {
        server.prepareVisibleDecorations();
    }

    // Resolve the topmost scene node once, then classify it across layer
    // surfaces, decoration hit regions, and toplevel client surfaces.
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

    switch (classifyPointerTarget(server, server.cursor.x, server.cursor.y, hit_node, hit_sx, hit_sy)) {
        .layer => |hit| {
            updateDecorationHover(server, null, null);
            if (server.edge_cursor_active) {
                c.wlr_cursor_set_xcursor(server.cursor, server.cursor_manager, "default");
                server.edge_cursor_active = false;
            }
            c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
            c.wlr_seat_pointer_notify_motion(server.seat, time_msec, hit.sx, hit.sy);
            server.protocols.onPointerFocusChanged(hit.surface, hit.sx, hit.sy);
            server.last_hover_toplevel_id = null;
            return;
        },
        .decoration => |dh| {
            const hit_opt = dh.toplevel.decoration.hitTest(dh.local_x, dh.local_y);
            updateDecorationHover(server, dh.toplevel, if (hit_opt) |h| h.id else null);
            c.wlr_cursor_set_xcursor(
                server.cursor,
                server.cursor_manager,
                decoration_mod.cursorNameForEdge(dh.edge).ptr,
            );
            server.edge_cursor_active = dh.edge != .none;
            c.wlr_seat_pointer_clear_focus(server.seat);
            server.protocols.onPointerFocusChanged(null, 0, 0);

            const exclusive_layer_focused = if (server.focused_layer) |ls| ls.wantsKeyboardOnMap() else false;
            if (!exclusive_layer_focused) {
                server.maybeFocusFollowMouse(dh.toplevel);
            }
            return;
        },
        .client => |hit| {
            updateDecorationHover(server, null, null);
            // Leaving a resize edge: hand the cursor back to the client (which
            // may immediately replace it with a text/resize cursor of its own).
            if (server.edge_cursor_active) {
                c.wlr_cursor_set_xcursor(server.cursor, server.cursor_manager, "default");
                server.edge_cursor_active = false;
            }
            c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
            c.wlr_seat_pointer_notify_motion(server.seat, time_msec, hit.sx, hit.sy);
            server.protocols.onPointerFocusChanged(hit.surface, hit.sx, hit.sy);

            const exclusive_layer_focused = if (server.focused_layer) |ls| ls.wantsKeyboardOnMap() else false;
            if (!exclusive_layer_focused) {
                server.maybeFocusFollowMouse(hit.toplevel);
            }
            return;
        },
        .none => {},
    }

    updateDecorationHover(server, null, null);
    server.last_hover_toplevel_id = null;
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_manager, "default");
    server.edge_cursor_active = false;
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
    const insets = server.effectiveDecorationInsets(t);
    const min_w = @max(insets.left + insets.right + 1, decoration_mod.min_resize_width);
    const min_h = @max(insets.top + insets.bottom + 1, decoration_mod.min_resize_height);
    const border_x = server.cursor.x - server.grab_x;
    const border_y = server.cursor.y - server.grab_y;

    var new_left = server.grab_geobox.x;
    var new_right = server.grab_geobox.x + server.grab_geobox.width;
    var new_top = server.grab_geobox.y;
    var new_bottom = server.grab_geobox.y + server.grab_geobox.height;

    if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_TOP))) != 0) {
        new_top = @intFromFloat(border_y);
        if (new_top > new_bottom - min_h) new_top = new_bottom - min_h;
    } else if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_BOTTOM))) != 0) {
        new_bottom = @intFromFloat(border_y);
        if (new_bottom < new_top + min_h) new_bottom = new_top + min_h;
    }

    if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_LEFT))) != 0) {
        new_left = @intFromFloat(border_x);
        if (new_left > new_right - min_w) new_left = new_right - min_w;
    } else if ((server.resize_edges & @as(u32, @intCast(c.WLR_EDGE_RIGHT))) != 0) {
        new_right = @intFromFloat(border_x);
        if (new_right < new_left + min_w) new_right = new_left + min_w;
    }

    const rx = new_left;
    const ry = new_top;
    const rw = new_right - new_left;
    const rh = new_bottom - new_top;
    const client_w = @max(1, rw - insets.left - insets.right);
    const client_h = @max(1, rh - insets.top - insets.bottom);
    c.wlr_scene_node_set_position(
        &t.scene_tree.node,
        rx + insets.left,
        ry + insets.top,
    );
    _ = c.wlr_xdg_toplevel_set_size(
        t.xdg_toplevel,
        client_w,
        client_h,
    );
    t.target_geo = .{ .x = rx, .y = ry, .width = rw, .height = rh };
    if (server.windowKeepsFreeGeometry(t)) t.floating_geo = t.target_geo;
    t.anim.snap(.{
        .x = @floatFromInt(rx),
        .y = @floatFromInt(ry),
        .width = @floatFromInt(@max(rw, 0)),
        .height = @floatFromInt(@max(rh, 0)),
    }, t.desiredOpacity());
    server.scheduleAllOutputFrames();
}
