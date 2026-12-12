//! Shell integration, taskbar/workspace, activation, and screen capture
//! protocols (wlr-foreign-toplevel-management-v1, ext-foreign-toplevel-list-v1,
//! ext-workspace-v1, xdg-activation-v1, wlr-screencopy-v1,
//! ext-image-copy-capture-v1, ext-image-capture-source-v1, wlr-export-dmabuf-v1).

const std = @import("std");
const c = @import("../c.zig").c;
const server_mod = @import("../server.zig");
const toplevel_mod = @import("../toplevel.zig");
const workspace_mod = @import("../workspace.zig");

const Server = server_mod.Server;
const Toplevel = toplevel_mod.Toplevel;
const log = server_mod.log;

pub const ForeignToplevel = struct {
    handle: ?*c.wlr_foreign_toplevel_handle_v1 = null,
    ext_handle: ?*c.wlr_ext_foreign_toplevel_handle_v1 = null,
    entered_output: ?*c.wlr_output = null,
    request_activate: c.wl_listener = undefined,
    request_close: c.wl_listener = undefined,
};

pub const ShellProtocols = struct {
    server: *Server,

    foreign_toplevel_manager: ?*c.wlr_foreign_toplevel_manager_v1 = null,
    ext_foreign_toplevel_list: ?*c.wlr_ext_foreign_toplevel_list_v1 = null,

    ext_workspace_manager: ?*c.wlr_ext_workspace_manager_v1 = null,
    workspace_group: ?*c.wlr_ext_workspace_group_handle_v1 = null,
    workspace_handles: [workspace_mod.MAX_WORKSPACES]?*c.wlr_ext_workspace_handle_v1 = .{null} ** workspace_mod.MAX_WORKSPACES,
    workspace_commit: c.wl_listener = undefined,

    xdg_activation: ?*c.wlr_xdg_activation_v1 = null,
    activation_request: c.wl_listener = undefined,

    screencopy_manager: ?*c.wlr_screencopy_manager_v1 = null,
    ext_image_copy_capture_manager: ?*c.wlr_ext_image_copy_capture_manager_v1 = null,
    ext_output_capture_source_manager: ?*c.wlr_ext_output_image_capture_source_manager_v1 = null,
    ext_toplevel_capture_source_manager: ?*c.wlr_ext_foreign_toplevel_image_capture_source_manager_v1 = null,
    toplevel_capture_request: c.wl_listener = undefined,

    export_dmabuf_manager: ?*c.wlr_export_dmabuf_manager_v1 = null,

    pub fn init(self: *ShellProtocols, server: *Server) void {
        self.* = .{ .server = server };
        const display = server.display;

        self.foreign_toplevel_manager = c.wlr_foreign_toplevel_manager_v1_create(display);
        self.ext_foreign_toplevel_list = c.wlr_ext_foreign_toplevel_list_v1_create(display, 1);

        self.ext_workspace_manager = c.wlr_ext_workspace_manager_v1_create(display, 1);
        if (self.ext_workspace_manager) |mgr| {
            self.workspace_commit.notify = handleWorkspaceCommit;
            c.wl_signal_add(&mgr.events.commit, &self.workspace_commit);

            self.workspace_group = c.wlr_ext_workspace_group_handle_v1_create(mgr, 0);
            const names = [_][*:0]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9" };
            for (0..workspace_mod.MAX_WORKSPACES) |i| {
                const ws_handle = c.wlr_ext_workspace_handle_v1_create(
                    mgr,
                    names[i],
                    c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE,
                ) orelse continue;
                if (self.workspace_group) |group| {
                    c.wlr_ext_workspace_handle_v1_set_group(ws_handle, group);
                }
                c.wlr_ext_workspace_handle_v1_set_name(ws_handle, names[i]);
                var coord = [_]u32{@intCast(i)};
                c.wlr_ext_workspace_handle_v1_set_coordinates(ws_handle, &coord, 1);
                c.wlr_ext_workspace_handle_v1_set_active(ws_handle, (i + 1) == server.workspaces.active);
                ws_handle.*.data = @ptrFromInt(i + 1);
                self.workspace_handles[i] = ws_handle;
            }
        }

        self.xdg_activation = c.wlr_xdg_activation_v1_create(display);
        if (self.xdg_activation) |act| {
            self.activation_request.notify = handleRequestActivate;
            c.wl_signal_add(&act.events.request_activate, &self.activation_request);
        }

        self.screencopy_manager = c.wlr_screencopy_manager_v1_create(display);
        self.ext_image_copy_capture_manager = c.wlr_ext_image_copy_capture_manager_v1_create(display, 1);
        self.ext_output_capture_source_manager = c.wlr_ext_output_image_capture_source_manager_v1_create(display, 1);
        self.ext_toplevel_capture_source_manager = c.wlr_ext_foreign_toplevel_image_capture_source_manager_v1_create(display, 1);
        if (self.ext_toplevel_capture_source_manager) |mgr| {
            self.toplevel_capture_request.notify = handleToplevelCaptureRequest;
            c.wl_signal_add(&mgr.events.new_request, &self.toplevel_capture_request);
        }

        self.export_dmabuf_manager = c.wlr_export_dmabuf_manager_v1_create(display);
    }

    pub fn deinit(self: *ShellProtocols) void {
        if (self.ext_workspace_manager != null) {
            c.wl_list_remove(&self.workspace_commit.link);
        }
        if (self.xdg_activation != null) {
            c.wl_list_remove(&self.activation_request.link);
        }
        if (self.ext_toplevel_capture_source_manager != null) {
            c.wl_list_remove(&self.toplevel_capture_request.link);
        }
    }

    pub fn onOutputAdded(self: *ShellProtocols, wlr_output: *c.wlr_output) void {
        if (self.workspace_group) |group| {
            c.wlr_ext_workspace_group_handle_v1_output_enter(group, wlr_output);
        }
    }

    pub fn onOutputRemoved(self: *ShellProtocols, wlr_output: *c.wlr_output) void {
        if (self.workspace_group) |group| {
            c.wlr_ext_workspace_group_handle_v1_output_leave(group, wlr_output);
        }
        for (self.server.toplevels.items) |t| {
            if (t.foreign.entered_output == wlr_output) {
                t.foreign.entered_output = null;
            }
        }
    }

    pub fn syncWorkspaces(self: *ShellProtocols, active_ws: u32) void {
        for (self.workspace_handles, 0..) |maybe_handle, i| {
            const handle = maybe_handle orelse continue;
            c.wlr_ext_workspace_handle_v1_set_active(handle, (i + 1) == active_ws);
        }
    }

    pub fn onToplevelMap(self: *ShellProtocols, t: *Toplevel) void {
        if (t.foreign.handle == null) {
            if (self.foreign_toplevel_manager) |mgr| {
                if (c.wlr_foreign_toplevel_handle_v1_create(mgr)) |handle| {
                    t.foreign.handle = handle;
                    handle.*.data = t;

                    if (t.xdg_toplevel.title != null) {
                        c.wlr_foreign_toplevel_handle_v1_set_title(handle, t.xdg_toplevel.title);
                    }
                    if (t.xdg_toplevel.app_id != null) {
                        c.wlr_foreign_toplevel_handle_v1_set_app_id(handle, t.xdg_toplevel.app_id);
                    }
                    c.wlr_foreign_toplevel_handle_v1_set_activated(handle, self.server.focused == t);

                    t.foreign.request_activate.notify = handleForeignRequestActivate;
                    c.wl_signal_add(&handle.*.events.request_activate, &t.foreign.request_activate);
                    t.foreign.request_close.notify = handleForeignRequestClose;
                    c.wl_signal_add(&handle.*.events.request_close, &t.foreign.request_close);
                }
            }
        }

        if (t.foreign.ext_handle == null) {
            if (self.ext_foreign_toplevel_list) |list| {
                const state = c.wlr_ext_foreign_toplevel_handle_v1_state{
                    .title = t.xdg_toplevel.title,
                    .app_id = t.xdg_toplevel.app_id,
                };
                if (c.wlr_ext_foreign_toplevel_handle_v1_create(list, &state)) |ext_handle| {
                    t.foreign.ext_handle = ext_handle;
                    ext_handle.*.data = t;
                }
            }
        }

        self.syncToplevelOutput(t);
    }

    pub fn onToplevelUnmapOrDestroy(self: *ShellProtocols, t: *Toplevel) void {
        _ = self;
        if (t.foreign.handle) |handle| {
            c.wl_list_remove(&t.foreign.request_activate.link);
            c.wl_list_remove(&t.foreign.request_close.link);
            c.wlr_foreign_toplevel_handle_v1_destroy(handle);
            t.foreign.handle = null;
        }
        if (t.foreign.ext_handle) |ext_handle| {
            c.wlr_ext_foreign_toplevel_handle_v1_destroy(ext_handle);
            t.foreign.ext_handle = null;
        }
        t.foreign.entered_output = null;
    }

    pub fn onToplevelMetaChanged(self: *ShellProtocols, t: *Toplevel) void {
        _ = self;
        if (t.foreign.handle) |handle| {
            if (t.xdg_toplevel.title != null) {
                c.wlr_foreign_toplevel_handle_v1_set_title(handle, t.xdg_toplevel.title);
            }
            if (t.xdg_toplevel.app_id != null) {
                c.wlr_foreign_toplevel_handle_v1_set_app_id(handle, t.xdg_toplevel.app_id);
            }
        }
        if (t.foreign.ext_handle) |ext_handle| {
            const state = c.wlr_ext_foreign_toplevel_handle_v1_state{
                .title = t.xdg_toplevel.title,
                .app_id = t.xdg_toplevel.app_id,
            };
            c.wlr_ext_foreign_toplevel_handle_v1_update_state(ext_handle, &state);
        }
    }

    pub fn onToplevelFocusChanged(self: *ShellProtocols, prev: ?*Toplevel, next: ?*Toplevel) void {
        _ = self;
        if (prev) |p| {
            if (p.foreign.handle) |h| {
                c.wlr_foreign_toplevel_handle_v1_set_activated(h, false);
            }
        }
        if (next) |n| {
            if (n.foreign.handle) |h| {
                c.wlr_foreign_toplevel_handle_v1_set_activated(h, true);
            }
        }
    }

    pub fn syncToplevelOutput(self: *ShellProtocols, t: *Toplevel) void {
        const handle = t.foreign.handle orelse return;
        const server = self.server;

        var target_out: ?*c.wlr_output = null;
        if (t.target_geo.width > 0 and t.target_geo.height > 0) {
            const cx: f64 = @floatFromInt(t.target_geo.x + @divTrunc(t.target_geo.width, 2));
            const cy: f64 = @floatFromInt(t.target_geo.y + @divTrunc(t.target_geo.height, 2));
            target_out = c.wlr_output_layout_output_at(server.output_layout, cx, cy);
        }
        if (target_out == null and server.outputs.items.len > 0) {
            target_out = server.outputs.items[0].wlr_output;
        }

        if (target_out == t.foreign.entered_output) return;

        if (t.foreign.entered_output) |old_out| {
            for (server.outputs.items) |out| {
                if (out.wlr_output == old_out) {
                    c.wlr_foreign_toplevel_handle_v1_output_leave(handle, old_out);
                    break;
                }
            }
        }
        if (target_out) |new_out| {
            c.wlr_foreign_toplevel_handle_v1_output_enter(handle, new_out);
        }
        t.foreign.entered_output = target_out;
    }
};

fn handleForeignRequestActivate(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ft: *ForeignToplevel = @fieldParentPtr("request_activate", listener.?);
    const t: *Toplevel = @fieldParentPtr("foreign", ft);
    const server = t.server;
    if (server.shutting_down or server.isLocked() or !t.mapped) return;

    if (t.workspace != server.workspaces.active) {
        server.switchWorkspace(t.workspace);
    }
    server.focusToplevel(t);
}

fn handleForeignRequestClose(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ft: *ForeignToplevel = @fieldParentPtr("request_close", listener.?);
    const t: *Toplevel = @fieldParentPtr("foreign", ft);
    if (t.server.shutting_down) return;
    c.wlr_xdg_toplevel_send_close(t.xdg_toplevel);
}

fn handleWorkspaceCommit(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *ShellProtocols = @fieldParentPtr("workspace_commit", listener.?);
    const event: *c.wlr_ext_workspace_v1_commit_event = @ptrCast(@alignCast(data.?));
    const server = self.server;
    if (server.shutting_down or server.isLocked()) return;

    const head = event.requests orelse return;
    var link = head.*.next;
    while (link != null and link != head) : (link = link.*.next) {
        const link_ptr: *c.wl_list = @ptrCast(link.?);
        const req: *c.wlr_ext_workspace_v1_request = @fieldParentPtr("link", link_ptr);
        if (req.type == c.WLR_EXT_WORKSPACE_V1_REQUEST_ACTIVATE) {
            if (req.unnamed_0.activate.workspace) |ws_handle| {
                if (ws_handle.*.data) |ptr| {
                    const id: u32 = @intCast(@intFromPtr(ptr));
                    if (id >= 1 and id <= workspace_mod.MAX_WORKSPACES) {
                        server.switchWorkspace(id);
                    }
                }
            }
        }
    }
}

fn handleRequestActivate(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *ShellProtocols = @fieldParentPtr("activation_request", listener.?);
    const event: *c.wlr_xdg_activation_v1_request_activate_event = @ptrCast(@alignCast(data.?));
    const server = self.server;
    if (server.shutting_down or server.isLocked()) return;
    const surface = event.surface orelse return;

    const root = c.wlr_surface_get_root_surface(surface) orelse surface;
    const xdg_surface = c.wlr_xdg_surface_try_from_wlr_surface(root) orelse return;

    for (server.toplevels.items) |t| {
        if (t.xdg_surface == xdg_surface and t.mapped) {
            if (t.workspace != server.workspaces.active) {
                server.switchWorkspace(t.workspace);
            }
            server.focusToplevel(t);
            return;
        }
    }
}

fn handleToplevelCaptureRequest(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const self: *ShellProtocols = @fieldParentPtr("toplevel_capture_request", listener.?);
    const request: *c.wlr_ext_foreign_toplevel_image_capture_source_manager_v1_request = @ptrCast(@alignCast(data.?));
    const server = self.server;
    if (server.shutting_down) return;

    const ext_handle = request.toplevel_handle orelse return;
    const raw_t = ext_handle.*.data orelse return;
    const t: *Toplevel = @ptrCast(@alignCast(raw_t));
    if (!t.mapped) return;

    const loop = c.wl_display_get_event_loop(server.display) orelse return;
    const source = c.wlr_ext_image_capture_source_v1_create_with_scene_node(
        &t.scene_tree.node,
        loop,
        server.wlr_allocator,
        server.renderer,
    ) orelse return;

    _ = c.wlr_ext_foreign_toplevel_image_capture_source_manager_v1_request_accept(request, source);
}
