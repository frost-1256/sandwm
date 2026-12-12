//! Display, scaling, decoration, cursor-shape, output-management, gamma,
//! presentation and modern xdg-shell extension protocols.

const std = @import("std");
const c = @import("../c.zig").c;
const server_mod = @import("../server.zig");

const Server = server_mod.Server;
const log = server_mod.log;

const XdgDecoration = struct {
    display_protos: *DisplayProtocols,
    decoration: *c.wlr_xdg_toplevel_decoration_v1,
    request_mode: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

pub const DisplayProtocols = struct {
    server: *Server,

    xdg_output_manager: ?*c.wlr_xdg_output_manager_v1 = null,
    viewporter: ?*c.wlr_viewporter = null,
    fractional_scale_manager: ?*c.wlr_fractional_scale_manager_v1 = null,
    single_pixel_buffer_manager: ?*c.wlr_single_pixel_buffer_manager_v1 = null,
    alpha_modifier: ?*c.wlr_alpha_modifier_v1 = null,
    fixes: ?*c.wlr_fixes = null,
    presentation: ?*c.wlr_presentation = null,
    content_type_manager: ?*c.wlr_content_type_manager_v1 = null,
    xdg_wm_dialog: ?*c.wlr_xdg_wm_dialog_v1 = null,
    xdg_system_bell: ?*c.wlr_xdg_system_bell_v1 = null,
    xdg_toplevel_icon_manager: ?*c.wlr_xdg_toplevel_icon_manager_v1 = null,
    xdg_toplevel_tag_manager: ?*c.wlr_xdg_toplevel_tag_manager_v1 = null,
    xdg_foreign_registry: ?*c.wlr_xdg_foreign_registry = null,
    xdg_foreign_v1: ?*c.wlr_xdg_foreign_v1 = null,
    xdg_foreign_v2: ?*c.wlr_xdg_foreign_v2 = null,
    linux_drm_syncobj_manager: ?*c.wlr_linux_drm_syncobj_manager_v1 = null,

    xdg_decoration_manager: ?*c.wlr_xdg_decoration_manager_v1 = null,
    new_toplevel_decoration: c.wl_listener = undefined,
    decorations: std.ArrayListUnmanaged(*XdgDecoration) = .{},

    cursor_shape_manager: ?*c.wlr_cursor_shape_manager_v1 = null,
    request_set_shape: c.wl_listener = undefined,

    output_manager: ?*c.wlr_output_manager_v1 = null,
    output_manager_apply: c.wl_listener = undefined,
    output_manager_test: c.wl_listener = undefined,

    output_power_manager: ?*c.wlr_output_power_manager_v1 = null,
    output_power_set_mode: c.wl_listener = undefined,

    gamma_control_manager: ?*c.wlr_gamma_control_manager_v1 = null,
    gamma_set: c.wl_listener = undefined,

    pub fn init(self: *DisplayProtocols, server: *Server) void {
        self.* = .{ .server = server };
        const display = server.display;

        self.xdg_output_manager = c.wlr_xdg_output_manager_v1_create(display, server.output_layout);
        self.viewporter = c.wlr_viewporter_create(display);
        self.fractional_scale_manager = c.wlr_fractional_scale_manager_v1_create(display, 1);
        self.single_pixel_buffer_manager = c.wlr_single_pixel_buffer_manager_v1_create(display);
        self.alpha_modifier = c.wlr_alpha_modifier_v1_create(display);
        self.fixes = c.wlr_fixes_create(display, 1);
        self.presentation = c.wlr_presentation_create(display, server.backend, 2);
        self.content_type_manager = c.wlr_content_type_manager_v1_create(display, 1);
        self.xdg_wm_dialog = c.wlr_xdg_wm_dialog_v1_create(display, 1);
        self.xdg_system_bell = c.wlr_xdg_system_bell_v1_create(display, 1);
        self.xdg_toplevel_icon_manager = c.wlr_xdg_toplevel_icon_manager_v1_create(display, 1);
        self.xdg_toplevel_tag_manager = c.wlr_xdg_toplevel_tag_manager_v1_create(display, 1);

        self.xdg_foreign_registry = c.wlr_xdg_foreign_registry_create(display);
        if (self.xdg_foreign_registry) |reg| {
            self.xdg_foreign_v1 = c.wlr_xdg_foreign_v1_create(display, reg);
            self.xdg_foreign_v2 = c.wlr_xdg_foreign_v2_create(display, reg);
        }

        if (server.renderer.features.timeline and server.backend.features.timeline) {
            const drm_fd = c.wlr_renderer_get_drm_fd(server.renderer);
            if (drm_fd >= 0) {
                self.linux_drm_syncobj_manager = c.wlr_linux_drm_syncobj_manager_v1_create(display, 1, drm_fd);
            }
        }

        self.xdg_decoration_manager = c.wlr_xdg_decoration_manager_v1_create(display);
        if (self.xdg_decoration_manager) |mgr| {
            self.new_toplevel_decoration.notify = handleNewToplevelDecoration;
            c.wl_signal_add(&mgr.events.new_toplevel_decoration, &self.new_toplevel_decoration);
        }

        self.cursor_shape_manager = c.wlr_cursor_shape_manager_v1_create(display, 2);
        if (self.cursor_shape_manager) |mgr| {
            self.request_set_shape.notify = handleRequestSetShape;
            c.wl_signal_add(&mgr.events.request_set_shape, &self.request_set_shape);
        }

        self.output_manager = c.wlr_output_manager_v1_create(display);
        if (self.output_manager) |mgr| {
            self.output_manager_apply.notify = handleOutputManagerApply;
            c.wl_signal_add(&mgr.events.apply, &self.output_manager_apply);
            self.output_manager_test.notify = handleOutputManagerTest;
            c.wl_signal_add(&mgr.events.@"test", &self.output_manager_test);
        }

        self.output_power_manager = c.wlr_output_power_manager_v1_create(display);
        if (self.output_power_manager) |mgr| {
            self.output_power_set_mode.notify = handleOutputPowerSetMode;
            c.wl_signal_add(&mgr.events.set_mode, &self.output_power_set_mode);
        }

        self.gamma_control_manager = c.wlr_gamma_control_manager_v1_create(display);
        if (self.gamma_control_manager) |mgr| {
            self.gamma_set.notify = handleSetGamma;
            c.wl_signal_add(&mgr.events.set_gamma, &self.gamma_set);
        }
    }

    pub fn deinit(self: *DisplayProtocols) void {
        for (self.decorations.items) |dec| {
            c.wl_list_remove(&dec.request_mode.link);
            c.wl_list_remove(&dec.destroy.link);
            self.server.gpa.destroy(dec);
        }
        self.decorations.deinit(self.server.gpa);

        if (self.xdg_decoration_manager != null) {
            c.wl_list_remove(&self.new_toplevel_decoration.link);
        }
        if (self.cursor_shape_manager != null) {
            c.wl_list_remove(&self.request_set_shape.link);
        }
        if (self.output_manager != null) {
            c.wl_list_remove(&self.output_manager_apply.link);
            c.wl_list_remove(&self.output_manager_test.link);
        }
        if (self.output_power_manager != null) {
            c.wl_list_remove(&self.output_power_set_mode.link);
        }
        if (self.gamma_control_manager != null) {
            c.wl_list_remove(&self.gamma_set.link);
        }
    }

    pub fn applyInitialDecoration(self: *DisplayProtocols, xdg_toplevel: *c.wlr_xdg_toplevel) void {
        for (self.decorations.items) |dec| {
            if (dec.decoration.toplevel == xdg_toplevel) {
                if (xdg_toplevel.base.*.initialized) {
                    _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(
                        dec.decoration,
                        c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE,
                    );
                }
            }
        }
    }

    pub fn updateOutputConfig(self: *DisplayProtocols) void {
        const mgr = self.output_manager orelse return;
        const config = c.wlr_output_configuration_v1_create() orelse return;

        for (self.server.outputs.items) |out| {
            const head = c.wlr_output_configuration_head_v1_create(config, out.wlr_output) orelse continue;
            var box: c.wlr_box = undefined;
            c.wlr_output_layout_get_box(self.server.output_layout, out.wlr_output, &box);
            if (c.wlr_box_empty(&box)) {
                head.*.state.enabled = false;
            } else {
                head.*.state.x = box.x;
                head.*.state.y = box.y;
            }
        }

        c.wlr_output_manager_v1_set_configuration(mgr, config);
    }
};

fn handleNewToplevelDecoration(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *DisplayProtocols = @fieldParentPtr("new_toplevel_decoration", listener.?);
    const decoration: *c.wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data.?));

    const record = self.server.gpa.create(XdgDecoration) catch {
        log(c.WLR_ERROR, "sandwm: out of memory tracking xdg_decoration", .{});
        return;
    };
    record.* = .{
        .display_protos = self,
        .decoration = decoration,
    };

    record.request_mode.notify = handleDecorationRequestMode;
    c.wl_signal_add(&decoration.events.request_mode, &record.request_mode);
    record.destroy.notify = handleDecorationDestroy;
    c.wl_signal_add(&decoration.events.destroy, &record.destroy);

    self.decorations.append(self.server.gpa, record) catch {
        c.wl_list_remove(&record.request_mode.link);
        c.wl_list_remove(&record.destroy.link);
        self.server.gpa.destroy(record);
        return;
    };

    if (decoration.toplevel.*.base.*.initialized) {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(
            decoration,
            c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE,
        );
    }
}

fn handleDecorationRequestMode(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const record: *XdgDecoration = @fieldParentPtr("request_mode", listener.?);
    if (record.decoration.toplevel.*.base.*.initialized) {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(
            record.decoration,
            c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE,
        );
    }
}

fn handleDecorationDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const record: *XdgDecoration = @fieldParentPtr("destroy", listener.?);
    const self = record.display_protos;

    c.wl_list_remove(&record.request_mode.link);
    c.wl_list_remove(&record.destroy.link);

    for (self.decorations.items, 0..) |item, i| {
        if (item == record) {
            _ = self.decorations.orderedRemove(i);
            break;
        }
    }
    self.server.gpa.destroy(record);
}

fn handleRequestSetShape(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *DisplayProtocols = @fieldParentPtr("request_set_shape", listener.?);
    const event: *c.wlr_cursor_shape_manager_v1_request_set_shape_event = @ptrCast(@alignCast(data.?));
    const server = self.server;

    if (event.device_type != c.WLR_CURSOR_SHAPE_MANAGER_V1_DEVICE_TYPE_POINTER) return;
    const focused_client = server.seat.pointer_state.focused_client;
    if (focused_client == null or focused_client != event.seat_client) return;

    if (c.wlr_cursor_shape_v1_name(event.shape)) |name| {
        c.wlr_cursor_set_xcursor(server.cursor, server.cursor_manager, name);
    }
}

fn handleOutputManagerApply(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *DisplayProtocols = @fieldParentPtr("output_manager_apply", listener.?);
    const config: *c.wlr_output_configuration_v1 = @ptrCast(@alignCast(data.?));
    applyOrTestOutputConfig(self, config, false);
}

fn handleOutputManagerTest(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *DisplayProtocols = @fieldParentPtr("output_manager_test", listener.?);
    const config: *c.wlr_output_configuration_v1 = @ptrCast(@alignCast(data.?));
    applyOrTestOutputConfig(self, config, true);
}

fn applyOrTestOutputConfig(
    self: *DisplayProtocols,
    config: *c.wlr_output_configuration_v1,
    is_test: bool,
) void {
    defer c.wlr_output_configuration_v1_destroy(config);

    // First validate every head before mutating any output state.
    const head_list = &config.heads;
    var link = head_list.next;
    while (link != null and link != head_list) : (link = link.*.next) {
        const link_ptr: *c.wl_list = @ptrCast(link.?);
        const cfg_head: *c.wlr_output_configuration_head_v1 = @fieldParentPtr("link", link_ptr);
        const wlr_out = cfg_head.state.output orelse {
            c.wlr_output_configuration_v1_send_failed(config);
            return;
        };

        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);

        c.wlr_output_head_v1_state_apply(&cfg_head.state, &state);
        if (!c.wlr_output_test_state(wlr_out, &state)) {
            c.wlr_output_configuration_v1_send_failed(config);
            return;
        }
    }

    if (is_test) {
        c.wlr_output_configuration_v1_send_succeeded(config);
        return;
    }

    var all_ok = true;
    link = head_list.next;
    while (link != null and link != head_list) : (link = link.*.next) {
        const link_ptr: *c.wl_list = @ptrCast(link.?);
        const cfg_head: *c.wlr_output_configuration_head_v1 = @fieldParentPtr("link", link_ptr);
        const wlr_out = cfg_head.state.output orelse continue;

        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);

        c.wlr_output_head_v1_state_apply(&cfg_head.state, &state);
        if (!c.wlr_output_commit_state(wlr_out, &state)) {
            all_ok = false;
            continue;
        }

        if (cfg_head.state.enabled) {
            const layout_out = c.wlr_output_layout_add(
                self.server.output_layout,
                wlr_out,
                cfg_head.state.x,
                cfg_head.state.y,
            );
            if (layout_out != null) {
                if (c.wlr_scene_get_scene_output(self.server.scene, wlr_out)) |scene_out| {
                    c.wlr_scene_output_layout_add_output(self.server.scene_layout, layout_out, scene_out);
                }
            }
        } else {
            c.wlr_output_layout_remove(self.server.output_layout, wlr_out);
        }
    }

    if (all_ok) {
        c.wlr_output_configuration_v1_send_succeeded(config);
    } else {
        c.wlr_output_configuration_v1_send_failed(config);
    }

    self.server.arrangeLayers();
    self.server.protocols.onOutputLayoutChanged();
    self.updateOutputConfig();
    self.server.scheduleAllOutputFrames();
}

fn handleOutputPowerSetMode(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *DisplayProtocols = @fieldParentPtr("output_power_set_mode", listener.?);
    const event: *c.wlr_output_power_v1_set_mode_event = @ptrCast(@alignCast(data.?));
    const wlr_out = event.output orelse return;

    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);

    const enabled = event.mode == @as(c_uint, @intCast(c.ZWLR_OUTPUT_POWER_V1_MODE_ON));
    c.wlr_output_state_set_enabled(&state, enabled);
    if (c.wlr_output_commit_state(wlr_out, &state)) {
        self.updateOutputConfig();
        if (enabled) self.server.scheduleAllOutputFrames();
    }
}

fn handleSetGamma(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *DisplayProtocols = @fieldParentPtr("gamma_set", listener.?);
    const event: *c.wlr_gamma_control_manager_v1_set_gamma_event = @ptrCast(@alignCast(data.?));
    const wlr_out = event.output orelse return;

    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);

    if (event.control) |ctrl| {
        if (!c.wlr_gamma_control_v1_apply(ctrl, &state)) {
            return;
        }
    } else {
        c.wlr_output_state_set_color_transform(&state, null);
    }

    if (!c.wlr_output_commit_state(wlr_out, &state)) {
        if (event.control) |ctrl| {
            c.wlr_gamma_control_v1_send_failed_and_destroy(ctrl);
        }
        return;
    }

    self.server.scheduleAllOutputFrames();
}
