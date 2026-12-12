//! wlr-layer-shell-v1 support.
//!
//! Layer surfaces (bars, wallpapers, launchers, notification daemons) are
//! arranged on four stacked layers per output. Positive `exclusive_zone`
//! values shrink the output's `usable_area`; `Server.arrange()` tiles windows
//! inside that area so bars are never covered.
//!
//! Scene order is fixed at startup by `Server.windows_tree` and
//! `Server.layer_trees`:
//!
//!     background -> bottom -> windows -> top -> overlay
//!
//! The GLES2 renderer reproduces the same order explicitly, the wlr_scene
//! fallback gets it from the scene graph.

const std = @import("std");
const c = @import("c.zig").c;
const layout_types = @import("layout/types.zig");
const server_mod = @import("server.zig");
const output_mod = @import("output.zig");
const toplevel_mod = @import("toplevel.zig");

const Output = output_mod.Output;
const Rect = layout_types.Rect;
const Server = server_mod.Server;
const log = server_mod.log;

pub const LAYER_COUNT: usize = 4;
pub const LAYER_BACKGROUND: usize = 0;
pub const LAYER_BOTTOM: usize = 1;
pub const LAYER_TOP: usize = 2;
pub const LAYER_OVERLAY: usize = 3;

/// Edge used when reserving space for a layer surface. Mirrors
/// `wlr_layer_surface_v1_get_exclusive_edge()`.
pub const Edge = enum {
    none,
    top,
    bottom,
    left,
    right,
};

/// Shrinks `usable` by `zone` pixels on `edge`. Values are clamped so the
/// result never has a negative size. This is the pure core of exclusive-zone
/// bookkeeping and is covered by unit tests.
pub fn applyExclusiveZone(usable: Rect, edge: Edge, zone: i32) Rect {
    if (zone <= 0 or edge == .none) return usable;
    var out = usable;
    switch (edge) {
        .top => {
            const inset = @min(zone, out.height);
            out.y += inset;
            out.height -= inset;
        },
        .bottom => {
            out.height -= @min(zone, out.height);
        },
        .left => {
            const inset = @min(zone, out.width);
            out.x += inset;
            out.width -= inset;
        },
        .right => {
            out.width -= @min(zone, out.width);
        },
        .none => {},
    }
    return out;
}

/// Computes the edge a layer surface reserves space on from its anchors.
/// Returns `.none` for ambiguous anchor combinations (for example top+left),
/// matching `wlr_layer_surface_v1_get_exclusive_edge()`.
pub fn exclusiveEdgeFor(anchor: u32, exclusive_zone: i32) Edge {
    if (exclusive_zone <= 0) return .none;
    const anchor_left: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT);
    const anchor_right: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    const anchor_top: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP);
    const anchor_bottom: u32 = @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM);

    // Mirrors wlr_layer_surface_v1_get_exclusive_edge(): a surface may span
    // both opposite edges and still reserve space on a single remaining edge
    // (a top bar anchored left+right+top), but anchoring only two adjacent
    // edges is ambiguous and reserves nothing.
    if (anchor == anchor_top or anchor == (anchor_left | anchor_right | anchor_top)) {
        return .top;
    }
    if (anchor == anchor_bottom or anchor == (anchor_left | anchor_right | anchor_bottom)) {
        return .bottom;
    }
    if (anchor == anchor_left or anchor == (anchor_top | anchor_bottom | anchor_left)) {
        return .left;
    }
    if (anchor == anchor_right or anchor == (anchor_top | anchor_bottom | anchor_right)) {
        return .right;
    }
    return .none;
}

pub const LayerSurface = struct {
    server: *Server,
    wlr_layer_surface: *c.wlr_layer_surface_v1,
    scene_layer: *c.wlr_scene_layer_surface_v1,
    output: *Output,
    mapped: bool = false,

    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
    new_popup: c.wl_listener = undefined,

    pub fn layerIndex(self: *const LayerSurface) usize {
        return layerIndexOf(self.wlr_layer_surface.current.layer);
    }

    pub fn namespace(self: *const LayerSurface) []const u8 {
        const raw = self.wlr_layer_surface.namespace;
        if (raw == null) return "";
        return std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    }

    /// KEYBOARD_INTERACTIVITY_NONE surfaces never receive keyboard focus.
    pub fn acceptsKeyboard(self: *const LayerSurface) bool {
        return self.wlr_layer_surface.current.keyboard_interactive !=
            @as(c.enum_zwlr_layer_surface_v1_keyboard_interactivity, c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
    }

    /// EXCLUSIVE surfaces grab keyboard focus as soon as they map (fuzzel,
    /// rofi-likes, lock screens).
    pub fn wantsKeyboardOnMap(self: *const LayerSurface) bool {
        return self.wlr_layer_surface.current.keyboard_interactive ==
            @as(c.enum_zwlr_layer_surface_v1_keyboard_interactivity, c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE);
    }
};

pub const Hit = struct {
    layer_surface: *LayerSurface,
    surface: *c.wlr_surface,
    sx: f64,
    sy: f64,
};

const LayerPopup = struct {
    server: *Server,
    layer_surface: *LayerSurface,
    xdg_popup: *c.wlr_xdg_popup,
    xdg_surface: *c.wlr_xdg_surface,

    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    reposition: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

fn layerIndexOf(layer: c.enum_zwlr_layer_shell_v1_layer) usize {
    return switch (layer) {
        c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND => LAYER_BACKGROUND,
        c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM => LAYER_BOTTOM,
        c.ZWLR_LAYER_SHELL_V1_LAYER_TOP => LAYER_TOP,
        c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY => LAYER_OVERLAY,
        else => LAYER_TOP,
    };
}

pub fn handleNewLayerSurface(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_layer_surface", listener.?);
    const wlr_layer_surface: *c.wlr_layer_surface_v1 = @ptrCast(@alignCast(data.?));

    const output = resolveOutput(server, wlr_layer_surface) orelse {
        log(c.WLR_ERROR, "sandwm: layer surface created without an output; destroying it", .{});
        c.wlr_layer_surface_v1_destroy(wlr_layer_surface);
        return;
    };
    // The protocol requires the compositor to assign an output before
    // returning from the new_surface handler when the client did not.
    if (wlr_layer_surface.output == null) {
        wlr_layer_surface.output = output.wlr_output;
    }

    const layer_index = layerIndexOf(wlr_layer_surface.current.layer);
    const parent_tree = server.layer_trees[layer_index];

    const scene_layer_c = c.wlr_scene_layer_surface_v1_create(parent_tree, wlr_layer_surface);
    if (scene_layer_c == null) {
        log(c.WLR_ERROR, "sandwm: failed to create scene node for layer surface", .{});
        c.wlr_layer_surface_v1_destroy(wlr_layer_surface);
        return;
    }
    const scene_layer: *c.wlr_scene_layer_surface_v1 = scene_layer_c;

    const ls = server.gpa.create(LayerSurface) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while tracking layer surface", .{});
        c.wlr_layer_surface_v1_destroy(wlr_layer_surface);
        return;
    };
    ls.* = .{
        .server = server,
        .wlr_layer_surface = wlr_layer_surface,
        .scene_layer = scene_layer,
        .output = output,
    };
    scene_layer.tree.*.node.data = ls;

    server.layer_surfaces.append(server.gpa, ls) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while tracking layer surface", .{});
        c.wlr_layer_surface_v1_destroy(wlr_layer_surface);
        server.gpa.destroy(ls);
        return;
    };

    ls.map.notify = handleMap;
    c.wl_signal_add(&wlr_layer_surface.surface.*.events.map, &ls.map);
    ls.unmap.notify = handleUnmap;
    c.wl_signal_add(&wlr_layer_surface.surface.*.events.unmap, &ls.unmap);
    ls.commit.notify = handleCommit;
    c.wl_signal_add(&wlr_layer_surface.surface.*.events.commit, &ls.commit);
    ls.destroy.notify = handleDestroy;
    c.wl_signal_add(&wlr_layer_surface.events.destroy, &ls.destroy);
    ls.new_popup.notify = handleNewPopup;
    c.wl_signal_add(&wlr_layer_surface.events.new_popup, &ls.new_popup);

    log(c.WLR_INFO, "sandwm: new layer surface namespace={s} layer={d}", .{
        ls.namespace(),
        layer_index,
    });

    // The first configure must wait for the client's initial commit; wlroots
    // asserts `initialized` inside wlr_layer_surface_v1_configure(). The commit
    // handler below arranges and configures once the state is available.
}

fn resolveOutput(server: *Server, layer_surface: *c.wlr_layer_surface_v1) ?*Output {
    if (layer_surface.output != null) {
        for (server.outputs.items) |out| {
            if (out.wlr_output == layer_surface.output) return out;
        }
    }
    if (server.outputs.items.len == 0) return null;
    return server.outputs.items[0];
}

/// Arranges every layer surface of `output`, then recomputes `usable_area`.
/// `retile` controls whether `Server.arrange()` is invoked afterwards.
pub fn arrangeOutput(server: *Server, output: *Output, retile: bool) void {
    if (server.shutting_down or output.destroying) return;

    var full_area: c.wlr_box = undefined;
    c.wlr_output_layout_get_box(server.output_layout, output.wlr_output, &full_area);
    if (full_area.width <= 0 or full_area.height <= 0) return;

    var usable_area = full_area;

    var layer_index: usize = 0;
    while (layer_index < LAYER_COUNT) : (layer_index += 1) {
        for (server.layer_surfaces.items) |ls| {
            if (ls.output != output) continue;
            if (ls.layerIndex() != layer_index) continue;
            // Configure only after the initial commit has populated `current`.
            if (!ls.wlr_layer_surface.initialized) continue;

            c.wlr_scene_layer_surface_v1_configure(ls.scene_layer, &full_area, &usable_area);
        }
    }

    const new_usable = Rect{
        .x = usable_area.x,
        .y = usable_area.y,
        .width = usable_area.width,
        .height = usable_area.height,
    };
    const old_usable = output.usable_area;
    output.usable_area = new_usable;
    if (old_usable.x != new_usable.x or old_usable.y != new_usable.y or
        old_usable.width != new_usable.width or old_usable.height != new_usable.height)
    {
        log(c.WLR_INFO, "sandwm: output usable area {d},{d} {d}x{d}", .{
            new_usable.x,
            new_usable.y,
            new_usable.width,
            new_usable.height,
        });
    }

    if (retile) server.arrange();
}

pub fn arrangeAll(server: *Server) void {
    for (server.outputs.items) |out| {
        arrangeOutput(server, out, false);
    }
    server.arrange();
}

pub fn handleOutputDestroyed(server: *Server, output: *Output) void {
    // Layer surfaces are bound to their output. Destroy them before the
    // Output record disappears so their destroy handlers can unlink cleanly.
    var i = server.layer_surfaces.items.len;
    while (i > 0) {
        i -= 1;
        const ls = server.layer_surfaces.items[i];
        if (ls.output == output) {
            c.wlr_layer_surface_v1_destroy(ls.wlr_layer_surface);
        }
    }
}

/// Returns the layer surface under layout coordinates, if the topmost buffer
/// belongs to one. `surface` is the actual (possibly popup) surface under the
/// pointer and `sx`/`sy` are surface-local coordinates.
pub fn hitTest(server: *Server, lx: f64, ly: f64) ?Hit {
    var sx: f64 = 0;
    var sy: f64 = 0;

    const node_c = c.wlr_scene_node_at(&server.scene.tree.node, lx, ly, &sx, &sy);
    if (node_c == null) return null;
    return hitTestFromNode(server, @ptrCast(node_c), sx, sy);
}

/// Classifies an already-resolved scene node. The input hot path resolves the
/// scene node once and feeds it to both layer and toplevel hit tests instead
/// of walking the scene graph twice per pointer motion event.
pub fn hitTestFromNode(server: *Server, node: *c.wlr_scene_node, sx: f64, sy: f64) ?Hit {
    if (node.type != @as(c_uint, @intCast(c.WLR_SCENE_NODE_BUFFER))) return null;

    const scene_buffer_c = c.wlr_scene_buffer_from_node(node);
    if (scene_buffer_c == null) return null;
    const scene_buffer: *c.wlr_scene_buffer = @ptrCast(scene_buffer_c);

    const scene_surface_c = c.wlr_scene_surface_try_from_buffer(scene_buffer);
    if (scene_surface_c == null) return null;
    const scene_surface: *c.wlr_scene_surface = @ptrCast(scene_surface_c);

    // Walk up the tree. The direct child of one of the layer parent trees is
    // the layer surface's scene tree; its node.data is our LayerSurface.
    var tree_ptr = node.parent;
    while (tree_ptr != null) {
        const tree: *c.wlr_scene_tree = @ptrCast(tree_ptr);
        if (tree.node.parent) |parent_ptr| {
            const parent: *c.wlr_scene_tree = @ptrCast(parent_ptr);
            for (server.layer_trees) |layer_tree| {
                if (parent == layer_tree) {
                    const raw = tree.node.data orelse return null;
                    return .{
                        .layer_surface = @ptrCast(@alignCast(raw)),
                        .surface = @ptrCast(scene_surface.surface),
                        .sx = sx,
                        .sy = sy,
                    };
                }
            }
        }
        tree_ptr = tree.node.parent;
    }
    return null;
}

fn handleMap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LayerSurface = @fieldParentPtr("map", listener.?);
    const server = ls.server;
    if (server.shutting_down or ls.output.destroying) return;

    ls.mapped = true;
    c.wlr_scene_node_set_enabled(&ls.scene_layer.tree.*.node, true);

    // The surface only counts towards `exclusive_zone` once it is mapped
    // (wlroots' scene helper checks `surface->mapped`). Re-arrange now so bars
    // reserve their space and windows retile into the remaining area.
    arrangeOutput(server, ls.output, false);
    server.arrange();

    if (ls.wantsKeyboardOnMap()) {
        server.focusLayerSurface(ls, null);
    }
    server.protocols.refreshIdleInhibited();
    server.scheduleAllOutputFrames();
}

fn handleUnmap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LayerSurface = @fieldParentPtr("unmap", listener.?);
    const server = ls.server;
    if (server.shutting_down or ls.output.destroying) return;

    ls.mapped = false;
    c.wlr_scene_node_set_enabled(&ls.scene_layer.tree.*.node, false);
    if (server.focused_layer == ls) {
        server.restoreFocusFromLayer();
    }
    arrangeOutput(server, ls.output, false);
    server.arrange();
    server.protocols.refreshIdleInhibited();
    server.scheduleAllOutputFrames();
}

fn handleCommit(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LayerSurface = @fieldParentPtr("commit", listener.?);
    const server = ls.server;
    if (server.shutting_down or ls.output.destroying) return;
    if (!ls.wlr_layer_surface.initial_commit and ls.wlr_layer_surface.current.committed == 0) {
        return;
    }

    // Geometry, exclusive zone, anchors and keyboard interactivity may all
    // change on commit; recompute the whole output.
    arrangeOutput(server, ls.output, false);
    server.arrange();

    if (server.focused_layer == null and ls.mapped and ls.wantsKeyboardOnMap()) {
        server.focusLayerSurface(ls, null);
    }
}

fn handleDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const ls: *LayerSurface = @fieldParentPtr("destroy", listener.?);
    const server = ls.server;

    c.wl_list_remove(&ls.map.link);
    c.wl_list_remove(&ls.unmap.link);
    c.wl_list_remove(&ls.commit.link);
    c.wl_list_remove(&ls.destroy.link);
    c.wl_list_remove(&ls.new_popup.link);

    for (server.layer_surfaces.items, 0..) |item, i| {
        if (item == ls) {
            _ = server.layer_surfaces.orderedRemove(i);
            break;
        }
    }

    if (server.focused_layer == ls) {
        server.restoreFocusFromLayer();
    }

    const output = ls.output;
    server.gpa.destroy(ls);
    server.protocols.refreshIdleInhibited();

    if (!server.shutting_down and !output.destroying) {
        arrangeOutput(server, output, false);
        server.arrange();
        server.scheduleAllOutputFrames();
    }
}

fn handleNewPopup(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("new_popup", listener.?);
    const server = ls.server;
    const xdg_popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data.?));
    const xdg_surface: *c.wlr_xdg_surface = @ptrCast(xdg_popup.base);

    const tree_c = c.wlr_scene_xdg_surface_create(ls.scene_layer.tree, xdg_surface);
    if (tree_c == null) return;
    const tree: *c.wlr_scene_tree = tree_c;
    xdg_surface.data = tree;

    const popup = server.gpa.create(LayerPopup) catch return;
    popup.* = .{
        .server = server,
        .layer_surface = ls,
        .xdg_popup = xdg_popup,
        .xdg_surface = xdg_surface,
    };

    popup.map.notify = handlePopupMap;
    c.wl_signal_add(&xdg_surface.surface.*.events.map, &popup.map);
    popup.unmap.notify = handlePopupUnmap;
    c.wl_signal_add(&xdg_surface.surface.*.events.unmap, &popup.unmap);
    popup.commit.notify = handlePopupCommit;
    c.wl_signal_add(&xdg_surface.surface.*.events.commit, &popup.commit);
    popup.reposition.notify = handlePopupReposition;
    c.wl_signal_add(&xdg_popup.events.reposition, &popup.reposition);
    popup.destroy.notify = handlePopupDestroy;
    c.wl_signal_add(&xdg_popup.events.destroy, &popup.destroy);
}

fn handlePopupMap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *LayerPopup = @fieldParentPtr("map", listener.?);
    const server = popup.server;
    if (server.shutting_down or server.isLocked()) return;

    if (popup.xdg_popup.seat != null or popup.layer_surface.acceptsKeyboard()) {
        server.focusLayerPopup(popup.layer_surface, popup.xdg_surface.surface);
    }
    server.scheduleAllOutputFrames();
}

fn handlePopupUnmap(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *LayerPopup = @fieldParentPtr("unmap", listener.?);
    const server = popup.server;
    if (server.shutting_down or server.isLocked()) return;

    if (server.seat.keyboard_state.focused_surface == popup.xdg_surface.surface) {
        if (popup.layer_surface.mapped and popup.layer_surface.acceptsKeyboard()) {
            server.focusLayerSurface(popup.layer_surface, null);
        } else {
            server.restoreFocusFromLayer();
        }
    }
    server.scheduleAllOutputFrames();
}

fn handlePopupCommit(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *LayerPopup = @fieldParentPtr("commit", listener.?);
    if (popup.xdg_surface.initial_commit) {
        toplevel_mod.unconstrainPopup(popup.server, popup.xdg_popup);
        _ = c.wlr_xdg_surface_schedule_configure(popup.xdg_surface);
    }
}

fn handlePopupReposition(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *LayerPopup = @fieldParentPtr("reposition", listener.?);
    toplevel_mod.unconstrainPopup(popup.server, popup.xdg_popup);
    if (popup.xdg_surface.initialized) {
        _ = c.wlr_xdg_surface_schedule_configure(popup.xdg_surface);
    }
}

fn handlePopupDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const popup: *LayerPopup = @fieldParentPtr("destroy", listener.?);
    const server = popup.server;

    c.wl_list_remove(&popup.map.link);
    c.wl_list_remove(&popup.unmap.link);
    c.wl_list_remove(&popup.commit.link);
    c.wl_list_remove(&popup.reposition.link);
    c.wl_list_remove(&popup.destroy.link);
    server.gpa.destroy(popup);
}
