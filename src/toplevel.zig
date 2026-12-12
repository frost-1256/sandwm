//! xdg-shell toplevel and popup lifecycle, focus, and hit testing.

const std = @import("std");
const c = @import("c.zig").c;
const animation = @import("animation.zig");
const decoration_mod = @import("decoration.zig");
const layer_mod = @import("layer.zig");
const layout_types = @import("layout/types.zig");
const protocols_mod = @import("protocols.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const log = server_mod.log;

pub const Toplevel = struct {
    id: u64,
    server: *Server,
    xdg_toplevel: *c.wlr_xdg_toplevel,
    xdg_surface: *c.wlr_xdg_surface,
    wlr_surface: *c.wlr_surface,
    scene_tree: *c.wlr_scene_tree,
    opacity: f32 = 1.0,
    has_custom_opacity: bool = false,
    mapped: bool = false,
    /// Workspace this window belongs to (1..9).
    workspace: u32 = 1,
    /// Floating windows are excluded from tiling.
    floating: bool = false,
    /// Free geometry used by the `floating` layout and individually floated
    /// windows. Preserved across layout switches so the position/size can be
    /// restored when the workspace returns to `floating`.
    floating_geo: ?layout_types.Rect = null,
    /// Fullscreen windows cover the whole output and draw above TOP layers.
    fullscreen: bool = false,
    /// State captured when entering fullscreen, restored when leaving it.
    fullscreen_restore: ?FullscreenRestore = null,
    /// Maximized windows fill the output's usable area while keeping decorations.
    maximized: bool = false,
    /// Geometry and floating flag captured when entering maximize.
    pre_max_geo: ?layout_types.Rect = null,
    pre_max_floating: bool = false,
    /// Target rectangle produced by the layout engine.
    target_geo: layout_types.Rect = .{},
    /// Per-window geometry & opacity animation state.
    anim: animation.WindowAnim = .{},
    /// Per-window programmable decoration cache (insets, draw cmds, hit regions).
    decoration: decoration_mod.DecorationState = .{},
    mapped_once: bool = false,
    foreign: protocols_mod.ForeignToplevel = .{},

    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
    request_move: c.wl_listener = undefined,
    request_resize: c.wl_listener = undefined,
    request_maximize: c.wl_listener = undefined,
    request_fullscreen: c.wl_listener = undefined,
    set_title: c.wl_listener = undefined,
    set_app_id: c.wl_listener = undefined,

    pub fn desiredOpacity(self: *const Toplevel) f32 {
        const style = self.server.runtime.config.style;
        const is_focused = self.server.focused == self;
        if (self.has_custom_opacity) {
            return if (is_focused)
                self.opacity
            else
                std.math.clamp(self.opacity * style.opacity_inactive, 0.0, 1.0);
        }
        return if (is_focused) style.opacity_active else style.opacity_inactive;
    }
};

pub const FullscreenRestore = struct {
    floating: bool,
    target_geo: layout_types.Rect,
    scene_x: i32,
    scene_y: i32,
};

/// Decides whether a newly mapped toplevel should float automatically.
///
/// X11 dialogs report a parent toplevel; Steam/settings dialogs and similar
/// fixed-size utility windows advertise identical non-zero min/max sizes.
pub fn shouldAutoFloat(
    has_parent: bool,
    min_width: i32,
    max_width: i32,
    min_height: i32,
    max_height: i32,
) bool {
    if (has_parent) return true;
    if (min_width <= 0 or min_height <= 0) return false;
    return min_width == max_width and min_height == max_height;
}

/// Centers a `width` x `height` window inside `area`, clamping it to fit.
pub fn centeredRect(area: layout_types.Rect, width: i32, height: i32) layout_types.Rect {
    const w = std.math.clamp(width, 1, @max(area.width, 1));
    const h = std.math.clamp(height, 1, @max(area.height, 1));
    return .{
        .x = area.x + @divTrunc(@max(area.width - w, 0), 2),
        .y = area.y + @divTrunc(@max(area.height - h, 0), 2),
        .width = w,
        .height = h,
    };
}

pub const Popup = struct {
    server: *Server,
    xdg_popup: *c.wlr_xdg_popup,
    xdg_surface: *c.wlr_xdg_surface,

    commit: c.wl_listener = undefined,
    reposition: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

pub const Hit = struct {
    toplevel: *Toplevel,
    surface: *c.wlr_surface,
    sx: f64,
    sy: f64,
};

pub fn handleNewToplevel(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_xdg_toplevel", listener.?);
    const xdg_toplevel: *c.wlr_xdg_toplevel = @ptrCast(@alignCast(data.?));
    const xdg_surface: *c.wlr_xdg_surface = @ptrCast(xdg_toplevel.base);

    const toplevel = server.gpa.create(Toplevel) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while creating toplevel", .{});
        return;
    };
    toplevel.* = .{
        .id = server.allocToplevelId(),
        .server = server,
        .xdg_toplevel = xdg_toplevel,
        .xdg_surface = xdg_surface,
        .wlr_surface = @ptrCast(xdg_surface.surface),
        .scene_tree = undefined,
        .opacity = 1.0,
        .has_custom_opacity = false,
    };

    const scene_tree = c.wlr_scene_xdg_surface_create(server.windows_tree, xdg_surface);
    if (scene_tree == null) {
        log(c.WLR_ERROR, "sandwm: failed to add toplevel to the scene graph", .{});
        server.gpa.destroy(toplevel);
        return;
    }
    toplevel.scene_tree = scene_tree;

    server.toplevels.append(server.gpa, toplevel) catch {
        log(c.WLR_ERROR, "sandwm: out of memory tracking toplevel", .{});
        c.wlr_scene_node_destroy(&scene_tree.*.node);
        server.gpa.destroy(toplevel);
        return;
    };

    // The scene-tree node is our reverse lookup key during hit testing.
    toplevel.scene_tree.node.data = toplevel;
    // Popups look up their parent's scene tree through xdg_surface.data.
    xdg_surface.data = toplevel.scene_tree;

    toplevel.map.notify = handleMap;
    c.wl_signal_add(&toplevel.wlr_surface.events.map, &toplevel.map);
    toplevel.unmap.notify = handleUnmap;
    c.wl_signal_add(&toplevel.wlr_surface.events.unmap, &toplevel.unmap);
    toplevel.commit.notify = handleCommit;
    c.wl_signal_add(&toplevel.wlr_surface.events.commit, &toplevel.commit);

    toplevel.destroy.notify = handleDestroy;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.destroy, &toplevel.destroy);
    toplevel.request_move.notify = handleRequestMove;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.request_move, &toplevel.request_move);
    toplevel.request_resize.notify = handleRequestResize;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.request_resize, &toplevel.request_resize);
    toplevel.request_maximize.notify = handleRequestMaximize;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.request_maximize, &toplevel.request_maximize);
    toplevel.request_fullscreen.notify = handleRequestFullscreen;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.request_fullscreen, &toplevel.request_fullscreen);
    toplevel.set_title.notify = handleSetTitle;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.set_title, &toplevel.set_title);
    toplevel.set_app_id.notify = handleSetAppId;
    c.wl_signal_add(&toplevel.xdg_toplevel.events.set_app_id, &toplevel.set_app_id);

    log(c.WLR_INFO, "sandwm: new toplevel", .{});
}

fn cString(ptr: [*c]const u8) []const u8 {
    if (ptr == null) return "(null)";
    return std.mem.span(@as([*:0]const u8, @ptrCast(ptr)));
}

pub fn handleNewPopup(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_xdg_popup", listener.?);
    const xdg_popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data.?));
    const xdg_surface: *c.wlr_xdg_surface = @ptrCast(xdg_popup.base);

    const popup = server.gpa.create(Popup) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while creating popup", .{});
        return;
    };
    popup.* = .{
        .server = server,
        .xdg_popup = xdg_popup,
        .xdg_surface = xdg_surface,
    };

    // A popup is rendered inside its parent's scene tree. xdg_surface.data
    // points at that tree for every toplevel we create.
    if (xdg_popup.parent == null) {
        server.gpa.destroy(popup);
        return;
    }
    const parent_surface = c.wlr_xdg_surface_try_from_wlr_surface(xdg_popup.parent);
    if (parent_surface == null) {
        server.gpa.destroy(popup);
        return;
    }
    const parent: *c.wlr_xdg_surface = @ptrCast(parent_surface);
    if (parent.data == null) {
        server.gpa.destroy(popup);
        return;
    }
    const parent_tree: *c.wlr_scene_tree = @ptrCast(@alignCast(parent.data.?));

    const popup_tree = c.wlr_scene_xdg_surface_create(parent_tree, xdg_surface);
    if (popup_tree == null) {
        server.gpa.destroy(popup);
        return;
    }
    xdg_surface.data = popup_tree;

    popup.commit.notify = handlePopupCommit;
    const popup_surface: *c.wlr_surface = @ptrCast(popup.xdg_surface.surface);
    c.wl_signal_add(&popup_surface.events.commit, &popup.commit);
    popup.reposition.notify = handlePopupReposition;
    c.wl_signal_add(&popup.xdg_popup.events.reposition, &popup.reposition);
    popup.destroy.notify = handlePopupDestroy;
    c.wl_signal_add(&popup.xdg_popup.events.destroy, &popup.destroy);
}

/// Unconstrains an xdg_popup against the output containing its root parent
/// (either an xdg_toplevel or a wlr_layer_surface_v1).
pub fn unconstrainPopup(server: *Server, xdg_popup: *c.wlr_xdg_popup) void {
    var parent_surface = xdg_popup.parent orelse return;
    while (c.wlr_xdg_popup_try_from_wlr_surface(parent_surface)) |parent_popup| {
        parent_surface = parent_popup.*.parent orelse return;
    }

    var root_x: i32 = 0;
    var root_y: i32 = 0;
    var wlr_out: ?*c.wlr_output = null;

    if (c.wlr_xdg_toplevel_try_from_wlr_surface(parent_surface)) |xdg_toplevel| {
        for (server.toplevels.items) |t| {
            if (t.xdg_toplevel == xdg_toplevel) {
                root_x = t.scene_tree.node.x;
                root_y = t.scene_tree.node.y;
                const cx: f64 = @floatFromInt(root_x + @divTrunc(@max(t.target_geo.width, 1), 2));
                const cy: f64 = @floatFromInt(root_y + @divTrunc(@max(t.target_geo.height, 1), 2));
                wlr_out = c.wlr_output_layout_output_at(server.output_layout, cx, cy);
                break;
            }
        }
    } else if (c.wlr_layer_surface_v1_try_from_wlr_surface(parent_surface)) |layer_surface| {
        for (server.layer_surfaces.items) |ls| {
            if (ls.wlr_layer_surface == layer_surface) {
                root_x = ls.scene_layer.tree.*.node.x;
                root_y = ls.scene_layer.tree.*.node.y;
                wlr_out = ls.output.wlr_output;
                break;
            }
        }
    }

    if (wlr_out == null and server.outputs.items.len > 0) {
        wlr_out = server.outputs.items[0].wlr_output;
    }
    const output = wlr_out orelse return;

    var out_box: c.wlr_box = undefined;
    c.wlr_output_layout_get_box(server.output_layout, output, &out_box);
    if (c.wlr_box_empty(&out_box)) return;

    out_box.x -= root_x;
    out_box.y -= root_y;
    c.wlr_xdg_popup_unconstrain_from_box(xdg_popup, &out_box);
}

/// Return the toplevel under the given layout coordinates together with the
/// actual surface and surface-local coordinates (popups included).
pub fn hitTest(server: *Server, lx: f64, ly: f64) ?Hit {
    var sx: f64 = 0;
    var sy: f64 = 0;

    const node_c = c.wlr_scene_node_at(&server.scene.tree.node, lx, ly, &sx, &sy);
    if (node_c == null) return null;
    return hitTestFromNode(server, @ptrCast(node_c), sx, sy);
}

/// Classifies an already-resolved scene node without another scene-graph
/// lookup; see `layer.hitTestFromNode` for the shared-pointer-path rationale.
pub fn hitTestFromNode(server: *Server, node: *c.wlr_scene_node, sx: f64, sy: f64) ?Hit {
    if (node.type != @as(c_uint, @intCast(c.WLR_SCENE_NODE_BUFFER))) return null;

    const scene_buffer_c = c.wlr_scene_buffer_from_node(node);
    if (scene_buffer_c == null) return null;
    const scene_buffer: *c.wlr_scene_buffer = @ptrCast(scene_buffer_c);

    const scene_surface_c = c.wlr_scene_surface_try_from_buffer(scene_buffer);
    if (scene_surface_c == null) return null;
    const scene_surface: *c.wlr_scene_surface = @ptrCast(scene_surface_c);

    // Walk up the scene tree until we reach the direct child of `windows_tree`
    // whose data field points at one of our Toplevel structs.
    var tree_ptr = node.parent;
    while (tree_ptr != null) {
        const tree: *c.wlr_scene_tree = @ptrCast(tree_ptr);
        if (tree.node.parent == server.windows_tree) {
            if (tree.node.data) |data| {
                return .{
                    .toplevel = @ptrCast(@alignCast(data)),
                    .surface = @ptrCast(scene_surface.surface),
                    .sx = sx,
                    .sy = sy,
                };
            }
            return null;
        }
        tree_ptr = tree.node.parent;
    }
    return null;
}

fn handleMap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("map", listener.?);
    log(c.WLR_INFO, "sandwm: map toplevel app_id={s} title={s}", .{
        cString(toplevel.xdg_toplevel.app_id),
        cString(toplevel.xdg_toplevel.title),
    });
    toplevel.mapped = true;
    toplevel.opacity = 1.0;
    toplevel.has_custom_opacity = false;

    const server = toplevel.server;
    const first_map = !toplevel.mapped_once;
    if (first_map) {
        toplevel.workspace = server.workspaces.active;
        toplevel.mapped_once = true;
    }

    c.wlr_scene_node_set_enabled(
        &toplevel.scene_tree.node,
        toplevel.workspace == server.workspaces.active,
    );

    var already_tracked = false;
    for (server.mapped.items) |item| {
        if (item == toplevel) {
            already_tracked = true;
            break;
        }
    }
    if (!already_tracked) {
        server.mapped.append(server.gpa, toplevel) catch |err| {
            log(c.WLR_ERROR, "sandwm: failed to track mapped toplevel: {s}", .{@errorName(err)});
        };
    }

    server.workspaces.get(toplevel.workspace).addWindow(server.gpa, toplevel.id) catch |err| {
        log(c.WLR_ERROR, "sandwm: failed to add window to workspace: {s}", .{@errorName(err)});
    };

    if (first_map) server.maybeAutoFloat(toplevel);
    if (toplevel.xdg_toplevel.requested.fullscreen and !toplevel.fullscreen) {
        // Some clients request fullscreen before their first commit/map.
        server.setToplevelFullscreen(toplevel, true);
    } else if (toplevel.xdg_toplevel.requested.maximized and !toplevel.maximized) {
        server.setToplevelMaximized(toplevel, true);
    }

    server.runtime.fireHook(.window_open, toplevel.id);
    server.arrange();
    server.protocols.onToplevelMap(toplevel);
    server.focusToplevel(toplevel);
}

fn handleUnmap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("unmap", listener.?);
    if (toplevel.mapped) {
        toplevel.mapped = false;
        toplevel.server.runtime.fireHook(.window_close, toplevel.id);
    }
    toplevel.anim.initialized = false;
    toplevel.anim.active = false;
    toplevel.decoration.invalidate();
    toplevel.server.protocols.onToplevelUnmapOrDestroy(toplevel);
    toplevel.server.forgetToplevel(toplevel);
    toplevel.server.arrange();
    toplevel.server.ensureFocus();
    toplevel.server.scheduleAllOutputFrames();
}

fn handleCommit(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("commit", listener.?);
    if (toplevel.xdg_surface.initial_commit) {
        // The window is not mapped yet and therefore not part of the layout;
        // let the client pick an initial size. arrange() runs on map and
        // configures the tile geometry from then on.
        toplevel.server.protocols.applyInitialDecoration(toplevel.xdg_toplevel);
        _ = c.wlr_xdg_toplevel_set_size(toplevel.xdg_toplevel, 0, 0);
    }
}

fn handleDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("destroy", listener.?);
    const server = toplevel.server;

    if (toplevel.mapped) {
        toplevel.mapped = false;
        server.runtime.fireHook(.window_close, toplevel.id);
    }

    c.wl_list_remove(&toplevel.map.link);
    c.wl_list_remove(&toplevel.unmap.link);
    c.wl_list_remove(&toplevel.commit.link);
    c.wl_list_remove(&toplevel.destroy.link);
    c.wl_list_remove(&toplevel.request_move.link);
    c.wl_list_remove(&toplevel.request_resize.link);
    c.wl_list_remove(&toplevel.request_maximize.link);
    c.wl_list_remove(&toplevel.request_fullscreen.link);
    c.wl_list_remove(&toplevel.set_title.link);
    c.wl_list_remove(&toplevel.set_app_id.link);

    server.protocols.onToplevelUnmapOrDestroy(toplevel);
    server.forgetToplevel(toplevel);
    toplevel.decoration.deinit(server.gpa, server.runtime.engine, server.runtime.config_gen);
    server.removeToplevelRecord(toplevel);
    server.gpa.destroy(toplevel);

    server.arrange();
    server.ensureFocus();
    server.scheduleAllOutputFrames();
}

fn handleRequestMove(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("request_move", listener.?);
    toplevel.server.beginInteractive(toplevel, .move, 0);
}

fn handleRequestResize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_xdg_toplevel_resize_event = @ptrCast(@alignCast(data.?));
    const toplevel: *Toplevel = @fieldParentPtr("request_resize", listener.?);
    toplevel.server.beginInteractive(toplevel, .resize, event.edges);
}

fn handleRequestMaximize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("request_maximize", listener.?);
    if (toplevel.xdg_surface.initialized) {
        toplevel.server.setToplevelMaximized(
            toplevel,
            toplevel.xdg_toplevel.requested.maximized,
        );
    } else {
        _ = c.wlr_xdg_surface_schedule_configure(toplevel.xdg_surface);
    }
}

fn handleRequestFullscreen(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("request_fullscreen", listener.?);
    if (toplevel.xdg_surface.initialized) {
        toplevel.server.setToplevelFullscreen(
            toplevel,
            toplevel.xdg_toplevel.requested.fullscreen,
        );
    } else {
        _ = c.wlr_xdg_surface_schedule_configure(toplevel.xdg_surface);
    }
}

fn handleSetTitle(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("set_title", listener.?);
    toplevel.server.protocols.onToplevelMetaChanged(toplevel);
    toplevel.decoration.invalidate();
    toplevel.server.scheduleAllOutputFrames();
}

fn handleSetAppId(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const toplevel: *Toplevel = @fieldParentPtr("set_app_id", listener.?);
    toplevel.server.protocols.onToplevelMetaChanged(toplevel);
    toplevel.decoration.invalidate();
    toplevel.server.scheduleAllOutputFrames();
}

fn handlePopupCommit(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *Popup = @fieldParentPtr("commit", listener.?);
    if (popup.xdg_surface.initial_commit) {
        unconstrainPopup(popup.server, popup.xdg_popup);
        _ = c.wlr_xdg_surface_schedule_configure(popup.xdg_surface);
    }
}

fn handlePopupReposition(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *Popup = @fieldParentPtr("reposition", listener.?);
    unconstrainPopup(popup.server, popup.xdg_popup);
    if (popup.xdg_surface.initialized) {
        _ = c.wlr_xdg_surface_schedule_configure(popup.xdg_surface);
    }
}

fn handlePopupDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *Popup = @fieldParentPtr("destroy", listener.?);
    const server = popup.server;

    c.wl_list_remove(&popup.commit.link);
    c.wl_list_remove(&popup.reposition.link);
    c.wl_list_remove(&popup.destroy.link);
    server.gpa.destroy(popup);
}
